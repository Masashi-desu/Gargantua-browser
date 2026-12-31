//! A client of the installed Codex app-server. Threads, identities, models,
//! tools, sandbox policy and durable transcripts belong to Codex.
use super::{
    Adapter, Lease, Preferences, Result,
    models::{self, Model},
    rpc::Pipe,
    setup::Account,
};
use crate::harness::{Action, Issue, Provider, Reply, Role, Session, identifier};
use serde_json::{Value, json};
use std::{
    collections::BTreeMap,
    path::{Path, PathBuf},
    time::{Duration, Instant},
};
use uuid::Uuid;

mod confirmation;
mod transcript;
use super::{
    catalog::{Catalog, issue, short},
    chat::Chat,
};

#[derive(Default)]
pub(super) struct Codex {
    pipe: Option<Pipe>,
    models: Option<Vec<Model>>,
    thread_models: BTreeMap<String, String>,
    next: u64,
    catalog: Catalog,
    executable: Option<PathBuf>,
    chats: BTreeMap<String, Chat>,
    deadline: Option<Instant>,
    last_used: Option<Instant>,
}

/// Probe the same App Server transport used for chat, including when a CLI
/// is present but is too old to support the required protocol.
pub(super) fn account(selected: Option<&Path>) -> Result<Account> {
    let mut client = Codex::new(selected.map(Path::to_owned));
    client.deadline = Some(Instant::now() + Duration::from_secs(7));
    client.pipe = Some(Pipe::open(Provider::Codex, selected)?);
    client.initialize()?;
    let result = client.call("account/read", json!({"refreshToken":false}))?;
    let requires = result["requiresOpenaiAuth"].as_bool();
    let account = result.get("account").ok_or(Issue::Unsupported)?;
    let models = client.discover().ok();
    if account.is_null() {
        return Ok(Account {
            models,
            signed_in: requires.filter(|&v| v).map(|_| false),
            account_label: (requires == Some(false)).then_some("ログイン不要"),
        });
    }
    let label = match account["type"].as_str().ok_or(Issue::Unsupported)? {
        "chatgpt" => match account["planType"].as_str() {
            Some("free") => "ChatGPT Free",
            Some("go") => "ChatGPT Go",
            Some("plus") => "ChatGPT Plus",
            Some("pro") => "ChatGPT Pro",
            Some("business") => "ChatGPT Business",
            Some("team") => "ChatGPT Team",
            Some("enterprise") => "ChatGPT Enterprise",
            Some("edu") => "ChatGPT Edu",
            _ => "ChatGPT",
        },
        "apiKey" => "OpenAI API",
        "amazonBedrock" => "Amazon Bedrock",
        _ => "Codex",
    };
    Ok(Account {
        models,
        signed_in: Some(true),
        account_label: Some(label),
    })
}

impl Adapter for Codex {
    fn request(
        &mut self,
        action: Action,
        lease: &Lease,
        pinned: &[PathBuf],
        settings: &Preferences,
    ) -> Result<Reply> {
        self.last_used = Some(Instant::now());
        self.deadline = Some(Instant::now() + Duration::from_secs(6));
        if self.pipe.is_none() {
            self.pipe = Some(Pipe::open(Provider::Codex, self.executable.as_deref())?);
            if let Err(problem) = self.initialize() {
                self.disconnect();
                return Err(problem);
            }
        }
        lease.check()?;
        match action {
            Action::List { cursor } => {
                let mut page = self.list(pinned, cursor)?;
                if cursor.is_none() {
                    self.models = self.discover().ok();
                    settings.menu(self.models.as_deref().unwrap_or_default(), &mut page);
                }
                Ok(page)
            }
            Action::Read { session, before } => {
                self.catalog.known(&session)?;
                if before.is_none()
                    && let Some(chat) = self.chats.get(&session)
                    && (chat.turn.is_some() || chat.finished.is_some())
                {
                    return Ok(chat.snapshot(&session, lease));
                }
                // A turn reported only in Codex history was not started by
                // our adapter. It is safe to observe, never to control.
                let chat = self.history(&session, before)?;
                let mut reply = chat.snapshot(&session, lease);
                reply.observing = reply.turn.is_some();
                Ok(reply)
            }
            Action::Send {
                project,
                session,
                text,
                model,
            } => self.send(lease, project, session, text, model, settings),
            Action::Interrupt { session, turn } => {
                let chat = self.chats.get(&session).ok_or(Issue::Stale)?;
                if chat.turn.as_ref() != Some(&turn) || !lease.controls(&chat.owner) {
                    return Err(Issue::Denied);
                }
                self.call("turn/interrupt", json!({"threadId":session,"turnId":turn}))?;
                self.snapshot(&session, lease)
            }
            Action::Decide {
                session,
                approval,
                accept,
            } => {
                let chat = self.chats.get_mut(&session).ok_or(Issue::Stale)?;
                if !lease.controls(&chat.owner) || !chat.owner.live() || chat.turn.is_none() {
                    return Err(Issue::Denied);
                }
                let pending = chat.pending.remove(&approval).ok_or(Issue::Stale)?;
                self.post(json!({"id":pending.id,"result":{"decision":if accept {"accept"} else {"decline"}}}))?;
                self.snapshot(&session, lease)
            }
        }
    }

    fn active(&self) -> bool {
        self.chats.values().any(|c| c.turn.is_some())
    }

    fn idle(&mut self) {
        if self.pipe.is_none() {
            return;
        }
        for _ in 0..128 {
            match self.handle_next(Duration::ZERO) {
                Ok(false) => break,
                Ok(true) => (),
                Err(_) => {
                    self.disconnect();
                    return;
                }
            }
        }
        self.reject_expired();
        self.chats
            .retain(|_, c| c.turn.is_some() || c.updated.elapsed() < Duration::from_secs(20));
        if self.chats.is_empty()
            && self
                .last_used
                .is_some_and(|t| t.elapsed() > Duration::from_secs(300))
        {
            self.disconnect();
        }
    }
}

impl Codex {
    pub(super) fn new(executable: Option<PathBuf>) -> Self {
        Self {
            executable,
            ..Default::default()
        }
    }

    fn initialize(&mut self) -> Result<()> {
        self.call("initialize",json!({"clientInfo":{"name":"gargantua","title":"Gargantua","version":env!("CARGO_PKG_VERSION")}}))?;
        self.post(json!({"method":"initialized"}))
    }

    fn discover(&mut self) -> Result<Vec<Model>> {
        let mut rows = vec![];
        let mut params = json!({"limit":100,"includeHidden":true});
        let mut seen = std::collections::BTreeSet::new();
        for _ in 0..12 {
            let page = self.call("model/list", params.clone())?;
            for model in page["data"]
                .as_array()
                .ok_or(Issue::Unsupported)?
                .iter()
                .filter_map(models::codex_model)
            {
                if seen.insert(model.id.clone()) {
                    rows.push(model);
                }
                if rows.len() == models::LIMIT {
                    return Ok(rows);
                }
            }
            let Some(next) = page["nextCursor"].as_str().filter(|v| !v.is_empty()) else {
                break;
            };
            if params["cursor"] == next || next.len() > 4096 {
                break;
            }
            params["cursor"] = json!(next);
        }
        Ok(rows)
    }

    fn disconnect(&mut self) {
        self.pipe = None;
        self.models = None;
        self.chats.clear();
    }

    fn post(&self, frame: Value) -> Result<()> {
        self.pipe.as_ref().ok_or(Issue::Unavailable)?.send(frame)
    }

    fn call(&mut self, method: &str, params: Value) -> Result<Value> {
        let id = self.next;
        self.next += 1;
        self.post(json!({"id":id,"method":method,"params":params}))?;
        // Once queued, a turn may have reached Codex even if the child or
        // the pipe dies before its acknowledgement. Never imply it is safe
        // to send the same prompt again. Explicit RPC errors remain errors.
        let lost_reply = if method == "turn/start" {
            Issue::Unconfirmed
        } else {
            Issue::Unavailable
        };
        let deadline = self.deadline.ok_or(lost_reply)?;
        loop {
            let wait = deadline.saturating_duration_since(Instant::now());
            if wait.is_zero() {
                if self.chats.values().all(|c| c.turn.is_none()) {
                    self.disconnect();
                }
                return Err(lost_reply);
            }
            let input = self
                .pipe
                .as_ref()
                .ok_or(lost_reply)?
                .receive(wait.min(Duration::from_millis(100)));
            let frame = match input {
                Ok(Some(msg)) => msg,
                Ok(None) => {
                    self.reject_expired();
                    continue;
                }
                Err(_) => {
                    self.disconnect();
                    return Err(lost_reply);
                }
            };
            if frame["method"].is_null() && frame["id"] == id {
                if let Some(result) = frame.get("result") {
                    return Ok(result.clone());
                }
                return Err(frame.get("error").map(issue).unwrap_or(lost_reply));
            }
            if self.event(&frame).is_err() {
                self.disconnect();
                return Err(lost_reply);
            }
            self.reject_expired();
        }
    }

    fn handle_next(&mut self, wait: Duration) -> Result<bool> {
        let pipe = self.pipe.as_ref().ok_or(Issue::Unavailable)?;
        let Some(frame) = pipe.receive(wait)? else {
            return Ok(false);
        };
        self.event(&frame)?;
        Ok(true)
    }

    // A turns page has no model. Remember only the configured model ID from
    // thread/list and settings notifications, never the rest of the settings.
    fn remember_model(&mut self, id: &str, value: &Value) {
        if let Some(model) = value.as_str().filter(|id| crate::harness::model_id(id)) {
            self.thread_models.insert(id.to_owned(), model.to_owned());
            if let Some(chat) = self.chats.get_mut(id) {
                chat.model = Some(model.to_owned());
            }
        }
    }

    fn list(&mut self, pinned: &[PathBuf], cursor: Option<Uuid>) -> Result<Reply> {
        let mut params = json!({"limit":80,"sortKey":"updated_at","modelProviders":[]});
        if let Some(token) = self.catalog.cursor("", cursor)? {
            params["cursor"] = json!(token);
        }
        let response = self.call("thread/list", params)?;
        let mut sessions = Vec::new();
        for thread in response["data"].as_array().ok_or(Issue::Unsupported)? {
            let Some(id) = thread["id"].as_str().filter(|s| identifier(s)) else {
                continue;
            };
            let Some(cwd) = thread["cwd"].as_str() else {
                continue;
            };
            if thread["ephemeral"] == true || !thread["parentThreadId"].is_null() {
                continue;
            }
            self.remember_model(id, &thread["model"]);
            let title = [thread["name"].as_str(), thread["preview"].as_str()]
                .into_iter()
                .flatten()
                .find(|v| !v.trim().is_empty())
                .unwrap_or("新しいセッション");
            let running = self.chats.get(id).is_some_and(|chat| chat.turn.is_some())
                || thread["status"]["type"] == "active";
            sessions.push((
                PathBuf::from(cwd),
                Session {
                    id: id.into(),
                    title: short(title, 100),
                    updated_at: thread["updatedAt"].as_i64().unwrap_or(0),
                    running,
                },
            ));
        }
        Ok(Reply {
            projects: self
                .catalog
                .projects(if cursor.is_none() { pinned } else { &[] }, sessions),
            cursor: self.catalog.remember("", &response["nextCursor"]),
            ..Default::default()
        })
    }

    fn history(&mut self, id: &str, before: Option<Uuid>) -> Result<Chat> {
        let mut params =
            json!({"threadId":id, "limit":12,"itemsView":"full","sortDirection":"desc"});
        if let Some(token) = self.catalog.cursor(id, before)? {
            params["cursor"] = json!(token);
        }
        let result = self.call("thread/turns/list", params)?;
        let mut chat = Chat {
            before: self.catalog.remember(id, &result["nextCursor"]),
            model: self.thread_models.get(id).cloned(),
            ..Default::default()
        };
        let turns = result["data"].as_array().ok_or(Issue::Unsupported)?;
        for turn in turns.iter().rev() {
            chat.history(turn);
        }
        if before.is_none()
            && let Some(latest) = turns.first()
            && latest["status"] == "inProgress"
        {
            chat.started(latest)?;
        }
        Ok(chat)
    }

    fn snapshot(&self, session: &str, lease: &Lease) -> Result<Reply> {
        self.chats
            .get(session)
            .map(|chat| chat.snapshot(session, lease))
            .ok_or(Issue::Unavailable)
    }

    fn send(
        &mut self,
        lease: &Lease,
        project: String,
        session: Option<String>,
        text: String,
        model: Option<String>,
        settings: &Preferences,
    ) -> Result<Reply> {
        let cwd = self
            .catalog
            .directories
            .get(&project)
            .filter(|p| p.is_dir())
            .ok_or(Issue::InvalidProject)?
            .clone();
        if self.chats.values().filter(|c| c.turn.is_some()).count() >= 8 {
            return Err(Issue::Busy);
        }
        // Only the PC selects launch options, paths and tool policy.
        let new = session.is_none();
        if self.models.is_none() && (model.is_some() || (new && settings.model.is_some())) {
            self.models = self.discover().ok();
        }
        let choice = settings.select(
            self.models.as_deref().unwrap_or_default(),
            model.as_deref(),
            new,
        )?;
        let mut params = json!({"cwd":cwd});
        if let Some(selected) = &choice {
            params["model"] = json!(selected.model);
        }
        if new && let Some(search) = &settings.web_search {
            params["config"] = json!({"web_search":search});
        }
        let (method, mut chat) = if let Some(id) = session.as_ref() {
            if self.catalog.known(id)? != &project {
                return Err(Issue::Denied);
            }
            if let Some(chat) = self.chats.get(id) {
                if chat.turn.is_some() {
                    return Err(Issue::Busy);
                }
                if chat.finished.is_none() {
                    return Err(Issue::Unconfirmed);
                }
            }
            let stored = self.call("thread/read", json!({"threadId":id}))?;
            let summary = &stored["thread"];
            if summary["id"] != *id
                || summary["cwd"] != params["cwd"]
                || summary["ephemeral"] == true
            {
                return Err(Issue::Stale);
            }
            if summary["status"]["type"] == "active" {
                return Err(Issue::Busy);
            }
            params["threadId"] = json!(id);
            params["excludeTurns"] = json!(true);
            let history = self.history(id, None)?;
            if history.turn.is_some() {
                return Err(Issue::Busy);
            }
            ("thread/resume", history)
        } else {
            ("thread/start", Chat::default())
        };
        lease.check()?;
        let opened = self.call(method, params)?;
        let id = opened["thread"]["id"]
            .as_str()
            .filter(|s| identifier(s))
            .ok_or(Issue::Unsupported)?
            .to_owned();
        if session.as_ref().is_some_and(|s| s != &id)
            || opened["thread"]["cwd"]
                .as_str()
                .is_some_and(|s| Path::new(s) != cwd)
        {
            return Err(Issue::Stale);
        }
        lease.check()?;
        chat.owner = lease.clone();
        self.remember_model(&id, &opened["model"]);
        chat.model = self.thread_models.get(&id).cloned();
        self.catalog.threads.insert(id.clone(), project);
        chat.push(String::new(), Role::User, &text);
        self.chats.insert(id.clone(), chat);
        let mut input = json!({"threadId":id,"input":[{"type":"text","text":text}]});
        if let Some(selected) = choice {
            input["model"] = json!(selected.model);
            if let Some(effort) = selected.effort {
                input["effort"] = json!(effort);
            }
            if let Some(tier) = selected.tier {
                input["serviceTier"] = json!(tier);
            }
        }
        if new && let Some(summary) = &settings.summary {
            input["summary"] = json!(summary);
        }
        let response = self.call("turn/start", input);
        match response {
            Ok(value) => {
                let turn = &value["turn"];
                if let Some(chat) = self.chats.get_mut(&id) {
                    chat.started(turn).map_err(|_| Issue::Unconfirmed)?;
                }
                self.snapshot(&id, lease)
            }
            Err(problem) => {
                if problem != Issue::Unconfirmed {
                    self.chats.remove(&id);
                }
                Err(problem)
            }
        }
    }
}
