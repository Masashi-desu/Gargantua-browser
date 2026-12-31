//! Grok Build and OpenCode both speak ACP. The stdio connection, leases,
//! prompts and history replay are shared. Provider extensions are not.
use super::{
    Action, Adapter, Issue, Lease, Preferences, Provider, Reply, Result, Session, Uuid,
    catalog::{Catalog, issue, short},
    chat::Chat,
    identifier,
    models::{Model, Selection, grok_models},
    rpc::Pipe,
    setup::{self, Account},
};
use crate::harness::Role;
use serde_json::{Value, json};
use std::{
    collections::BTreeMap,
    path::{Path, PathBuf},
    time::{Duration, Instant},
};

mod events;

#[derive(Default)]
pub(super) struct Acp {
    provider: Provider,
    executable: Option<PathBuf>,
    pipe: Option<Pipe>,
    models: Option<Vec<Model>>,
    catalog: Catalog,
    chats: BTreeMap<String, Chat>,
    // ACP acknowledges session/prompt *after* streaming the complete turn.
    prompts: BTreeMap<u64, String>,
    // A cancel is a notification. The original prompt reply is the only
    // point at which ACP allows another turn on the same session.
    cancelling: BTreeMap<String, Instant>,
    next: u64,
    deadline: Option<Instant>,
    last_used: Option<Instant>,
    can_close: bool,
}

fn initialize() -> Value {
    json!({"jsonrpc":"2.0","id":0,"method":"initialize","params":{
        "protocolVersion":1, "clientCapabilities":{},
        "clientInfo":{"name":"gargantua","version":env!("CARGO_PKG_VERSION")}
    }})
}

pub(super) fn grok_account(selected: Option<&Path>) -> Result<Account> {
    let mut client = Acp::new(Provider::Grok, selected.map(Path::to_owned));
    client.deadline = Some(Instant::now() + Duration::from_secs(6));
    let details = client.connect()?;
    let method = details["_meta"].get("defaultAuthMethodId");
    client.discover();
    Ok(Account {
        models: client.models,
        signed_in: method.map(|v| v.as_str().is_some_and(|s| !s.is_empty())),
        account_label: match method.and_then(Value::as_str) {
            Some("cached_token") => Some("Grok アカウント"),
            Some("xai.api_key") => Some("xAI API"),
            _ => None,
        },
    })
}

impl Adapter for Acp {
    fn request(
        &mut self,
        action: Action,
        lease: &Lease,
        pinned: &[PathBuf],
        settings: &Preferences,
    ) -> Result<Reply> {
        self.last_used = Some(Instant::now());
        // A user can add or remove connections in the CLI while this tab is
        // open. Refresh only on the first catalog page, never mid-turn.
        if self.provider.uses_opencode()
            && (self.pipe.is_none()
                || (!self.active() && matches!(action, Action::List { cursor: None })))
        {
            let models =
                setup::opencode_models(self.executable.as_deref(), lease).inspect_err(|_| {
                    self.disconnect();
                })?;
            lease.check()?;
            if let Some(old) = &self.models
                && (old.len() != models.len()
                    || old.iter().zip(&models).any(|(before, after)| {
                        before.id != after.id
                            || before
                                .efforts
                                .iter()
                                .map(|v| &v.id)
                                .ne(after.efforts.iter().map(|v| &v.id))
                    }))
            {
                self.disconnect();
            }
            self.models = Some(models);
        }
        self.deadline = Some(Instant::now() + Duration::from_secs(6));
        if self.pipe.is_none() {
            let details = self.connect()?;
            if self.provider == Provider::Grok
                && details["_meta"].get("defaultAuthMethodId") == Some(&Value::Null)
                && details["authMethods"]
                    .as_array()
                    .is_some_and(|a| !a.is_empty())
            {
                self.disconnect();
                return Err(Issue::SignIn);
            }
        }
        lease.check()?;
        match action {
            Action::List { cursor } => {
                let mut page = self.list(pinned, cursor)?;
                if cursor.is_none() {
                    self.discover();
                    let models = self.models.as_deref().unwrap_or_default();
                    settings.menu(models, &mut page);
                }
                Ok(page)
            }
            Action::Read { session, before } => {
                if before.is_some() {
                    return Err(Issue::Stale);
                }
                self.load(&session, lease)?;
                self.snapshot(&session, lease)
            }
            Action::Send {
                session,
                project,
                text,
                model,
            } => self.send(lease, project, session, text, model, settings),
            Action::Decide {
                session,
                approval,
                accept,
            } => {
                let chat = self.control(&session, lease)?;
                let pending = chat.pending.remove(&approval).ok_or(Issue::Stale)?;
                self.post(events::decision(pending, accept))?;
                self.snapshot(&session, lease)
            }
            Action::Interrupt { session, turn } => {
                let chat = self.control(&session, lease)?;
                if chat.turn.as_ref() != Some(&turn) {
                    return Err(Issue::Stale);
                }
                self.cancel(&session)?;
                self.snapshot(&session, lease)
            }
        }
    }
    fn active(&self) -> bool {
        !self.prompts.is_empty()
    }
    fn idle(&mut self) {
        if self.pipe.is_none() {
            return;
        }
        for _ in 0..128 {
            match self.receive(Duration::ZERO) {
                Ok(None) => break,
                Ok(Some(v)) if self.event(&v).is_ok() => (),
                _ => {
                    self.disconnect();
                    return;
                }
            }
        }
        if self.reject_expired().is_err()
            || (!self.cancelling.is_empty()
                && self.cancelling.len() == self.prompts.len()
                && self
                    .cancelling
                    .values()
                    .all(|since| since.elapsed() > Duration::from_secs(15)))
        {
            self.disconnect();
            return;
        }
        if !self.active()
            && self
                .last_used
                .is_some_and(|t| t.elapsed() > Duration::from_secs(300))
        {
            self.disconnect();
        }
    }
}

impl Acp {
    pub(super) fn new(provider: Provider, executable: Option<PathBuf>) -> Self {
        Self {
            provider,
            executable,
            ..Default::default()
        }
    }
    fn connect(&mut self) -> Result<Value> {
        self.pipe = Some(Pipe::open(self.provider, self.executable.as_deref())?);
        let response = (|| {
            self.post(initialize())?;
            let info = self.wait(0)?;
            let caps = &info["agentCapabilities"];
            if info["protocolVersion"] != 1
                || caps["loadSession"] != true
                || caps["sessionCapabilities"]["list"].is_null()
            {
                return Err(Issue::Unsupported);
            }
            if self.provider == Provider::Grok {
                self.models = grok_models(&info["_meta"]["modelState"]);
            }
            self.can_close = caps["sessionCapabilities"]["close"].is_object();
            Ok(info)
        })();
        if response.is_err() {
            self.disconnect();
        }
        response
    }

    fn discover(&mut self) {
        if self.provider.uses_opencode() {
            return;
        }
        // No session/new just to populate the picker. Older releases
        // provide only initialize._meta.modelState.
        if let Ok(result) = self.call("_x.ai/models/list", json!({}))
            && let Some(models) = grok_models(result.get("result").unwrap_or(&result))
        {
            self.models = Some(models);
        }
    }

    fn disconnect(&mut self) {
        self.pipe = None;
        self.models = None;
        self.prompts.clear();
        self.cancelling.clear();
        self.chats.clear();
    }

    fn receive(&self, wait: Duration) -> Result<Option<Value>> {
        self.pipe.as_ref().ok_or(Issue::Unavailable)?.receive(wait)
    }

    fn post(&self, value: Value) -> Result<()> {
        self.pipe.as_ref().ok_or(Issue::Unavailable)?.send(value)
    }

    fn start(&mut self, method: &str, params: Value) -> Result<u64> {
        self.next += 1;
        self.post(json!({"jsonrpc":"2.0","id":self.next,"method":method,"params":params}))?;
        Ok(self.next)
    }

    fn call(&mut self, method: &str, params: Value) -> Result<Value> {
        let id = self.start(method, params)?;
        self.wait(id)
    }

    fn wait(&mut self, id: u64) -> Result<Value> {
        let deadline = self.deadline.ok_or(Issue::Unavailable)?;
        loop {
            self.reject_expired()?;
            let wait = deadline.saturating_duration_since(Instant::now());
            if wait.is_zero() {
                if !self.active() {
                    self.disconnect();
                }
                return Err(Issue::Unavailable);
            }
            let mut frame = match self.receive(wait.min(Duration::from_millis(80))) {
                Ok(Some(v)) => v,
                Ok(None) => continue,
                Err(problem) => {
                    self.disconnect();
                    return Err(problem);
                }
            };
            if frame["method"].is_null() && frame["id"] == id {
                if !frame["error"].is_null() {
                    return Err(issue(&frame["error"]));
                }
                return frame
                    .get_mut("result")
                    .map(Value::take)
                    .ok_or(Issue::Unsupported);
            }
            self.event(&frame)?;
        }
    }

    fn list(&mut self, pinned: &[PathBuf], cursor: Option<Uuid>) -> Result<Reply> {
        let mut params = if self.provider.uses_opencode() {
            json!({})
        } else {
            json!({"_meta":{"x.ai/limit":80,"x.ai/facetFilters":{"kind":["build"]}}})
        };
        if let Some(token) = self.catalog.cursor("", cursor)? {
            params["cursor"] = json!(token);
        }
        let page = self.call("session/list", params)?;
        let mut sessions = vec![];
        for s in page["sessions"].as_array().ok_or(Issue::Unsupported)? {
            let Some(id) = s["sessionId"].as_str().filter(|id| identifier(id)) else {
                continue;
            };
            let Some(cwd) = s["cwd"].as_str() else {
                continue;
            };
            if s["_meta"]["x.ai/session"]["kind"] == "chat"
                || !s["_meta"]["opencode/child-session"].is_null()
            {
                continue;
            }
            let title = s["title"]
                .as_str()
                .filter(|t| !t.trim().is_empty())
                .unwrap_or("新しいセッション");
            sessions.push((
                PathBuf::from(cwd),
                Session {
                    id: id.to_owned(),
                    title: short(title, 100),
                    updated_at: s["updatedAt"]
                        .as_str()
                        .and_then(|s| s.parse::<jiff::Timestamp>().ok())
                        .map_or(0, |v| v.as_second()),
                    running: self.chats.get(id).is_some_and(|c| c.turn.is_some()),
                },
            ));
        }
        Ok(Reply {
            projects: self
                .catalog
                .projects(if cursor.is_none() { pinned } else { &[] }, sessions),
            cursor: self.catalog.remember("", &page["nextCursor"]),
            ..Default::default()
        })
    }

    fn params(&self, project: &str) -> Result<Value> {
        let cwd = self
            .catalog
            .directories
            .get(project)
            .filter(|p| p.is_dir())
            .ok_or(Issue::InvalidProject)?;
        if self.provider.uses_opencode() {
            return Ok(json!({"cwd":cwd,"mcpServers":[]}));
        }
        // Never restore a checkout or opt an external session into broader privileges.
        Ok(
            json!({"cwd":cwd,"mcpServers":[],"_meta":{"yoloMode":false,"autoMode":false,"x.ai/restore_code":false}}),
        )
    }

    fn make_room(&mut self) -> Result<()> {
        if self.chats.len() >= 12 {
            let id = self
                .chats
                .iter()
                .filter(|(_, c)| c.turn.is_none())
                .min_by_key(|(_, c)| c.updated)
                .map(|(id, _)| id.clone())
                .ok_or(Issue::Busy)?;
            self.chats.remove(&id);
            if self.can_close {
                self.start("session/close", json!({"sessionId":id}))?;
            }
        }
        Ok(())
    }

    fn load(&mut self, id: &str, lease: &Lease) -> Result<()> {
        let project = self.catalog.known(id)?;
        if self
            .chats
            .get(id)
            .is_some_and(|c| c.turn.is_some() || c.updated.elapsed() < Duration::from_secs(20))
        {
            return Ok(());
        }
        let mut params = self.params(project)?;
        params["sessionId"] = json!(id);
        self.make_room()?;
        lease.check()?;
        // session/load replays the transcript with session/update notifications
        // before its reply. Retain only the same bounded display window as Codex.
        self.chats.insert(id.into(), Chat::default());
        match self.call("session/load", params) {
            Ok(details) => {
                let chat = self.chats.get_mut(id).ok_or(Issue::Stale)?;
                chat.model = model(&details);
                Ok(())
            }
            Err(error) => {
                self.chats.remove(id);
                Err(error)
            }
        }
    }

    fn send(
        &mut self,
        lease: &Lease,
        project: String,
        session: Option<String>,
        text: String,
        requested: Option<String>,
        settings: &Preferences,
    ) -> Result<Reply> {
        if self.prompts.len() >= 8 {
            return Err(Issue::Busy);
        }
        let mut params = self.params(&project)?;
        if self.models.is_none()
            && (requested.is_some() || (session.is_none() && settings.model.is_some()))
        {
            self.discover();
        }
        let open = self.provider.uses_opencode();
        let new = session.is_none();
        let current = if let Some(id) = session.as_deref() {
            if self.catalog.known(id)? != &project {
                return Err(Issue::Denied);
            }
            self.load(id, lease)?;
            let chat = self.chats.get(id).ok_or(Issue::Stale)?;
            if chat.turn.is_some() {
                return Err(Issue::Busy);
            }
            chat.model.as_deref()
        } else {
            None
        };
        // OpenCode clients pin the route they showed, including the current one.
        // Continuing a chat must not reapply defaults or unhide its model.
        let change = requested
            .as_deref()
            .filter(|id| !open || current != Some(*id));
        let models = self.models.as_deref().unwrap_or_default();
        let choice = settings.select(models, change, new)?;
        // The CLI also lists metered models. Don't pick one on the user's behalf.
        if open && new && choice.is_none() {
            return Err(Issue::InvalidModel);
        }
        let id = if let Some(id) = session {
            id
        } else {
            self.make_room()?;
            lease.check()?;
            if let Some(rules) = settings.rules.as_ref().filter(|r| !r.trim().is_empty()) {
                params["_meta"]["rules"] = json!(rules);
            }
            if !open && let Some(selected) = &choice {
                params["_meta"]["modelId"] = json!(selected.model);
            }
            let details = self.call("session/new", params)?;
            let id = details["sessionId"]
                .as_str()
                .filter(|s| identifier(s))
                .ok_or(Issue::Unsupported)?
                .to_owned();
            if self.chats.contains_key(&id) || self.catalog.threads.contains_key(&id) {
                return Err(Issue::Stale);
            }
            self.catalog.threads.insert(id.clone(), project);
            self.chats.insert(
                id.clone(),
                Chat {
                    model: model(&details),
                    ..Default::default()
                },
            );
            id
        };
        if let Some(selection) = choice {
            self.configure_session(&id, selection, lease)?;
        }
        if open {
            if new {
                // The CLI can remember a previous Plan session.
                lease.check()?;
                self.set_option(&id, "mode", settings.mode.as_deref().unwrap_or("build"))?;
            }
            // Only prompt after the CLI reports a model still in its catalog.
            let actual = self
                .chats
                .get(&id)
                .and_then(|c| c.model.as_ref())
                .ok_or(Issue::InvalidModel)?;
            if requested.as_ref().is_some_and(|id| id != actual)
                || !self
                    .models
                    .as_ref()
                    .is_some_and(|models| models.iter().any(|m| &m.id == actual))
            {
                return Err(Issue::InvalidModel);
            }
        }
        lease.check()?;
        let request = self.start(
            "session/prompt",
            json!({"sessionId":id,"prompt":[{"type":"text","text":text}]}),
        )?;
        self.prompts.insert(request, id.clone());
        let chat = self.chats.get_mut(&id).ok_or(Issue::Unconfirmed)?;
        chat.owner = lease.clone();
        chat.updated = Instant::now();
        chat.turn = Some(Uuid::new_v4().to_string());
        chat.push(String::new(), Role::User, &text);
        self.snapshot(&id, lease)
    }

    fn configure_session(&mut self, id: &str, choice: Selection, lease: &Lease) -> Result<()> {
        lease.check()?;
        // Context size is a Grok extension on set_model. The standard
        // config option for a model takes an ID only.
        if let Some(window) = choice.window {
            self.call(
                "session/set_model",
                json!({
                    "sessionId":id,"modelId":choice.model,"_meta":{"contextWindow":window}
                }),
            )
            .map_err(model_issue)?;
        } else if self.provider.uses_opencode()
            || self.chats.get(id).and_then(|chat| chat.model.as_ref()) != Some(&choice.model)
        {
            self.set_option(id, "model", &choice.model)?;
        }
        self.chats.get_mut(id).ok_or(Issue::Stale)?.model = Some(choice.model);
        if let Some(effort) = choice.effort {
            lease.check()?;
            let key = if self.provider.uses_opencode() {
                "effort"
            } else {
                "reasoning_effort"
            };
            self.set_option(id, key, &effort)?;
        }
        Ok(())
    }

    fn set_option(&mut self, id: &str, key: &str, value: &str) -> Result<()> {
        // session/update events can modify the cached model during the call.
        // Compare against what was selected before changing mode or effort.
        let open = self.provider.uses_opencode();
        let pinned = if open && key != "model" {
            Some(
                self.chats
                    .get(id)
                    .and_then(|c| c.model.clone())
                    .ok_or(Issue::InvalidModel)?,
            )
        } else {
            None
        };
        let result = self
            .call(
                "session/set_config_option",
                json!({"sessionId":id,"configId":key,"value":value}),
            )
            .map_err(model_issue)
            .and_then(|response| {
                if selected_value(&response, key) != Some(value)
                    || (pinned.is_some() && model(&response) != pinned)
                {
                    return Err(Issue::InvalidModel);
                }
                Ok(())
            });
        // An unconfirmed change may already have affected the CLI.
        if open
            && result.is_err()
            && let Some(chat) = self.chats.get_mut(id)
        {
            chat.model = None;
        }
        result
    }

    fn control(&mut self, id: &str, lease: &Lease) -> Result<&mut Chat> {
        let chat = self.chats.get_mut(id).ok_or(Issue::Stale)?;
        if self.cancelling.contains_key(id)
            || chat.turn.is_none()
            || !chat.owner.live()
            || !lease.controls(&chat.owner)
        {
            return Err(Issue::Denied);
        }
        Ok(chat)
    }

    fn snapshot(&self, id: &str, lease: &Lease) -> Result<Reply> {
        self.chats
            .get(id)
            .map(|c| c.snapshot(id, lease))
            .ok_or(Issue::Unavailable)
    }
}

fn model_issue(error: Issue) -> Issue {
    if error == Issue::Unsupported {
        Issue::InvalidModel
    } else {
        error
    }
}

fn selected_value<'a>(details: &'a Value, key: &str) -> Option<&'a str> {
    details["configOptions"]
        .as_array()?
        .iter()
        .find(|option| option["id"] == key)?["currentValue"]
        .as_str()
}

fn model(details: &Value) -> Option<String> {
    selected_value(details, "model")
        .or(details["models"]["currentModelId"].as_str())
        .map(|s| short(s, 192))
}
