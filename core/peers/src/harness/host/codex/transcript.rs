use super::super::chat::Pending;
use super::*;

impl Chat {
    pub fn history(&mut self, turn: &Value) {
        for item in turn["items"].as_array().into_iter().flatten() {
            self.item(item, true);
        }
        self.status(turn);
    }

    fn status(&mut self, turn: &Value) {
        match turn["status"].as_str() {
            Some("failed") => {
                let problem = issue(&turn["error"]);
                let text = if problem == Issue::SignIn {
                    "PC で Codex にログインしてください。"
                } else {
                    "Codex が応答を完了できませんでした。PC の Codex で詳細を確認してください。"
                };
                self.push(String::new(), Role::Error, text);
            }
            Some("interrupted") => self.push(String::new(), Role::Activity, "停止しました"),
            _ => (),
        }
    }

    pub fn started(&mut self, turn: &Value) -> Result<()> {
        let id = turn["id"]
            .as_str()
            .filter(|s| identifier(s))
            .ok_or(Issue::Unsupported)?;
        if self.finished.as_deref() == Some(id) {
            return Ok(());
        }
        if matches!(
            turn["status"].as_str(),
            Some("completed" | "failed" | "interrupted")
        ) {
            self.status(turn);
            self.turn = None;
            self.finished = Some(id.to_owned());
            self.pending.clear();
            self.changes.clear();
        } else {
            self.turn = Some(id.to_owned());
        }
        Ok(())
    }

    fn item(&mut self, item: &Value, history: bool) {
        // Item IDs only identify events inside one turn. A historical
        // item must never absorb deltas from the next turn.
        let id = if history {
            String::new()
        } else {
            item["id"].as_str().unwrap_or_default().to_owned()
        };
        match item["type"].as_str() {
            Some("userMessage") if history => {
                let text = item["content"]
                    .as_array()
                    .into_iter()
                    .flatten()
                    .filter_map(|part| match part["type"].as_str() {
                        Some("text") => part["text"].as_str(),
                        Some("image" | "localImage") => Some("［画像］"),
                        _ => None,
                    })
                    .collect::<Vec<_>>()
                    .join("\n");
                self.push(id, Role::User, &text);
            }
            Some("agentMessage" | "plan") => self.push(
                id,
                Role::Assistant,
                item["text"].as_str().unwrap_or_default(),
            ),
            Some(kind @ ("fileChange" | "commandExecution" | "webSearch" | "mcpToolCall")) => {
                let name = match kind {
                    "fileChange" => "ファイル変更",
                    "commandExecution" => "コマンド実行",
                    "webSearch" => "Web 検索",
                    _ => "ツール呼び出し",
                };
                let label = match item["status"].as_str() {
                    Some("failed") => "失敗",
                    Some("inProgress") => "実行中",
                    Some("declined") => "拒否",
                    _ => "完了",
                };
                self.push(id, Role::Activity, &format!("{name} · {label}"));
            }
            // Do not expose reasoning, raw tool output, secrets or data URLs.
            _ => (),
        }
    }

    fn event(&mut self, method: &str, p: &Value) -> Result<()> {
        self.updated = Instant::now();
        if let Some(id) = p["turnId"].as_str()
            && self.turn.as_deref() != Some(id)
        {
            return Ok(());
        }
        match method {
            "turn/started" => self.started(&p["turn"])?,
            "item/started" | "item/completed" => {
                let item = &p["item"];
                if item["type"] == "fileChange"
                    && let Some(key) = item["id"].as_str()
                {
                    self.changes.remove(key);
                    if method == "item/started"
                        && self.changes.len() < 8
                        && let Some(patch) = confirmation::patch(item)
                    {
                        self.changes.insert(key.to_owned(), patch);
                    }
                }
                self.item(item, false);
            }
            "item/agentMessage/delta" => {
                let (Some(id), Some(text)) = (p["itemId"].as_str(), p["delta"].as_str()) else {
                    return Ok(());
                };
                self.delta(id, Role::Assistant, text);
            }
            "turn/completed" if p["turn"]["id"].as_str() == self.turn.as_deref() => {
                self.status(&p["turn"]);
                self.finished = self.turn.take();
                self.pending.clear();
                self.changes.clear();
            }
            "serverRequest/resolved" => self.pending.retain(|_, r| r.id != p["requestId"]),
            _ => (),
        }
        Ok(())
    }
}

impl Codex {
    pub(super) fn event(&mut self, frame: &Value) -> Result<()> {
        let Some(method) = frame["method"].as_str() else {
            return Ok(());
        };
        let p = &frame["params"];
        let id = p["threadId"].as_str().unwrap_or_default();
        if let Some(request) = frame.get("id") {
            if matches!(
                method,
                "item/commandExecution/requestApproval" | "item/fileChange/requestApproval"
            ) {
                if let Some(chat) = self.chats.get_mut(id)
                    && chat.turn.is_some()
                    && p["turnId"].as_str() == chat.turn.as_deref()
                    && chat.owner.live()
                    && chat.pending.len() < 8
                {
                    let command = method == "item/commandExecution/requestApproval";
                    let patch = p["itemId"].as_str().and_then(|id| chat.changes.get(id));
                    if let Some(detail) =
                        confirmation::describe(command, p, patch.map(String::as_str))
                    {
                        chat.pending.insert(
                            Uuid::new_v4(),
                            Pending {
                                id: request.clone(),
                                description: detail,
                                choices: None,
                            },
                        );
                        return Ok(());
                    }
                    chat.push(
                        String::new(),
                        Role::Activity,
                        "一回の許可に必要な内容を表示できないため、要求を拒否しました。",
                    );
                }
                return self.post(json!({"id":request,"result":{"decision":"decline"}}));
            }
            if let Some(chat) = self.chats.get_mut(id) {
                chat.push(
                    String::new(),
                    Role::Activity,
                    "この確認操作は Codex で行ってください。",
                );
            }
            return self.post(json!({"id":request,"error":{"code":-32601,"message":"Unsupported client request"}}));
        }
        if method == "thread/settings/updated" && self.catalog.threads.contains_key(id) {
            self.remember_model(id, &p["threadSettings"]["model"]);
        }
        if let Some(chat) = self.chats.get_mut(id) {
            chat.event(method, p)?;
        }
        Ok(())
    }

    pub(super) fn reject_expired(&mut self) {
        let mut frames = Vec::new();
        for (id, chat) in &mut self.chats {
            if !chat.owner.live()
                && let Some(turn) = chat.turn.take()
            {
                for p in std::mem::take(&mut chat.pending).into_values() {
                    frames.push(json!({"id":p.id,"result":{"decision":"decline"}}));
                }
                frames.push(json!({"id":self.next,"method":"turn/interrupt","params":{"threadId":id,"turnId":turn}}));
                self.next += 1;
                chat.finished = Some(turn);
                chat.changes.clear();
                chat.push(
                    String::new(),
                    Role::Activity,
                    "外部操作の許可が取り消されました。",
                );
            }
        }
        for frame in frames {
            if self.post(frame).is_err() {
                self.disconnect();
                break;
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    };

    #[test]
    fn turns_have_separate_item_ids_and_only_publish_supported_messages() {
        let mut c = Chat::default();
        c.history(&json!({"items":[{"type":"agentMessage","id":"item","text":"first"},
          {"type":"reasoning","id":"secret","text":"secret"},{"type":"agentMessage","id":"item","text":"second"}]}));
        c.started(&json!({"id":"turn"})).unwrap();
        for (turn, text) in [("turn", "ab"), ("wrong", "never"), ("turn", "cd")] {
            c.event(
                "item/agentMessage/delta",
                &json!({"turnId":turn,"itemId":"item","delta":text}),
            )
            .unwrap();
        }
        assert_eq!(c.items.len(), 3);
        assert_eq!(c.items[2].1.text, "abcd");
        c.event(
            "item/completed",
            &json!({"turnId":"turn","item":{"type":"agentMessage","id":"item","text":"final"}}),
        )
        .unwrap();
        c.event(
            "turn/completed",
            &json!({"turn":{"id":"turn","status":"completed"}}),
        )
        .unwrap();
        c.started(&json!({"id":"turn"})).unwrap();
        assert!(c.turn.is_none());
        assert_eq!(c.items[0].1.text, "first");
        assert_eq!(c.items[1].1.text, "second");
        assert_eq!(c.items[2].1.text, "final");
    }

    #[test]
    fn an_already_failed_turn_does_not_wait_forever_for_completion() {
        let mut chat = Chat::default();
        let failure = json!({"id":"t","status":"failed","error":{"message":"401 unauthenticated"}});
        chat.started(&failure).unwrap();
        chat.started(&failure).unwrap();
        assert!(chat.turn.is_none());
        assert_eq!(chat.items.len(), 1);
        assert_eq!(chat.items[0].1.role, Role::Error);
        assert!(chat.items[0].1.text.contains("ログイン"));
    }

    #[test]
    fn approval_is_only_for_the_originating_device_or_local_pc_and_expires_on_revoke() {
        let valid = Arc::new(AtomicBool::new(true));
        let live = valid.clone();
        let owner = Lease::remote(Uuid::new_v4(), move || live.load(Ordering::Acquire));
        let other = Lease::remote(Uuid::new_v4(), || true);
        let mut adapter = Codex::default();
        adapter.chats.insert(
            "id".into(),
            Chat {
                turn: Some("t".into()),
                owner: owner.clone(),
                ..Default::default()
            },
        );
        adapter
            .event(
                &json!({"method":"item/commandExecution/requestApproval","id":42,
            "params":{"threadId":"id","turnId":"t","command":"pwd","cwd":"/test"}}),
            )
            .unwrap();
        let observer = adapter.snapshot("id", &other).unwrap();
        assert!(observer.observing && observer.approval.is_none());
        assert!(!adapter.snapshot("id", &owner).unwrap().observing);
        let approval = adapter.snapshot("id", &owner).unwrap().approval.unwrap();
        assert!(approval.description.contains("pwd"));
        assert_eq!(
            adapter
                .snapshot("id", &Lease::default())
                .unwrap()
                .approval
                .unwrap()
                .id,
            approval.id
        );
        valid.store(false, Ordering::Release);
        assert!(!owner.live());
        assert!(adapter.snapshot("id", &owner).unwrap().approval.is_none());
        adapter.reject_expired();
        assert!(
            adapter
                .chats
                .values()
                .all(|c| c.pending.is_empty() && c.turn.is_none())
        );
    }
}
