use super::*;
use crate::harness::{Role, host::chat::Pending};

/// The provider also offers persistent decisions and may mark a mode
/// switch as allow_once. Only offer the two explicit, single-use choices.
fn permission(provider: Provider, id: &Value, params: &Value) -> Option<Pending> {
    let options = params["options"].as_array()?;
    let select = |kind: &str, ids: &[&str]| {
        let choice = options
            .iter()
            .find(|o| o["kind"] == kind && ids.contains(&o["optionId"].as_str().unwrap_or("")))?;
        let key = choice["optionId"].as_str()?;
        (options.iter().filter(|o| o["optionId"] == key).count() == 1).then(|| key.to_owned())
    };
    let (allow, deny) = if provider.uses_opencode() {
        (
            select("allow_once", &["once"])?,
            select("reject_once", &["reject"])?,
        )
    } else {
        (
            select("allow_once", &["allow-once", "allow_once"])?,
            select("reject_once", &["reject-once", "reject_once"])?,
        )
    };
    let call = &params["toolCall"];
    let title = call["title"].as_str().filter(|t| !t.trim().is_empty())?;
    let args = call["rawInput"].as_object().filter(|obj| !obj.is_empty())?;
    let raw = serde_json::to_string_pretty(args).ok()?;
    let description = format!("{title}\n{raw}");
    if description.len() > 16 * 1024
        || description.chars().any(|c| {
            c.is_control() && !matches!(c, '\n' | '\t')
                || matches!(c,'\u{202a}'..='\u{202e}'|'\u{2066}'..='\u{2069}')
        })
    {
        return None;
    }
    Some(Pending {
        id: id.clone(),
        description,
        choices: Some((allow, deny)),
    })
}

pub(super) fn decision(pending: Pending, accept: bool) -> Value {
    let outcome = match pending.choices {
        Some((allow, deny)) => json!({"outcome":"selected","optionId":if accept{allow}else{deny}}),
        None => json!({"outcome":"cancelled"}),
    };
    json!({"jsonrpc":"2.0","id":pending.id,"result":{"outcome":outcome}})
}

impl Acp {
    pub(super) fn event(&mut self, frame: &Value) -> Result<()> {
        let p = &frame["params"];
        let session = p["sessionId"].as_str().unwrap_or_default();
        let method = frame["method"].as_str();
        if method.is_none() {
            if let Some(session) = frame["id"].as_u64().and_then(|id| self.prompts.remove(&id))
                && let Some(chat) = self.chats.get_mut(&session)
            {
                self.cancelling.remove(&session);
                chat.updated = Instant::now();
                chat.pending.clear();
                chat.finished = chat.turn.take();
                if !frame["error"].is_null() {
                    let label = if self.provider.uses_opencode() {
                        match frame["error"]["data"]["status"].as_i64() {
                            Some(401 | 403) => {
                                "PC 上の API キーとモデルの利用条件を確認してください。"
                            }
                            Some(429 | 413) => {
                                "利用上限または入力の上限に達しました。時間をおくか、入力を短くしてください。"
                            }
                            Some(402) => {
                                "選択したモデルの料金とアカウントの残高や請求設定を確認してください。"
                            }
                            _ if issue(&frame["error"]) == Issue::SignIn => {
                                "PC で API キーを再登録してください。"
                            }
                            _ => {
                                "OpenCode が応答を完了できませんでした。モデルの提供状況と接続を確認してください。"
                            }
                        }
                    } else if issue(&frame["error"]) == Issue::SignIn {
                        "PC のプロバイダー設定で Grok Build にログインしてください。"
                    } else {
                        "Grok Build が応答を完了できませんでした。PC 側で詳細を確認してください。"
                    };
                    chat.push(String::new(), Role::Error, label);
                } else if frame["result"]["stopReason"] == "cancelled" {
                    chat.push(String::new(), Role::Activity, "停止しました。");
                }
            }
            return Ok(());
        }
        if let Some(id) = frame.get("id").filter(|id| !id.is_null()) {
            if method == Some("session/request_permission") {
                if let Some(chat) = self.chats.get_mut(session)
                    && chat.turn.is_some()
                    && !self.cancelling.contains_key(session)
                    && chat.owner.live()
                {
                    if chat.pending.len() < 8
                        && let Some(approval) = permission(self.provider, id, p)
                    {
                        chat.pending.insert(Uuid::new_v4(), approval);
                        return Ok(());
                    }
                    chat.push(
                        String::new(),
                        Role::Activity,
                        "今回だけ許可するための情報が足りないため、要求を拒否しました。",
                    );
                }
                return self.post(
                    json!({"jsonrpc":"2.0","id":id,"result":{"outcome":{"outcome":"cancelled"}}}),
                );
            }
            return self.post(json!({"jsonrpc":"2.0","id":id,"error":{"code":-32601,"message":"Unsupported client request"}}));
        }
        if self.provider == Provider::Grok
            && method == Some("_x.ai/models/update")
            && let Some(models) = super::grok_models(p)
        {
            self.models = Some(models);
        }
        if method == Some("session/update")
            && let Some(chat) = self.chats.get_mut(session)
        {
            if p["update"]["sessionUpdate"] == "config_option_update"
                && let Some(id) = super::model(&p["update"])
            {
                chat.model = Some(id);
            }
            update(chat, &p["update"]);
        }
        Ok(())
    }

    pub(super) fn cancel(&mut self, session: &str) -> Result<()> {
        let chat = self.chats.get_mut(session).ok_or(Issue::Stale)?;
        for pending in std::mem::take(&mut chat.pending).into_values() {
            self.post(decision(pending, false))?;
        }
        self.post(
            json!({"jsonrpc":"2.0","method":"session/cancel","params":{"sessionId":session}}),
        )?;
        self.cancelling.insert(session.to_owned(), Instant::now());
        Ok(())
    }

    pub(super) fn reject_expired(&mut self) -> Result<()> {
        let revoked = self
            .chats
            .iter()
            .filter(|(id, chat)| {
                chat.turn.is_some() && !chat.owner.live() && !self.cancelling.contains_key(*id)
            })
            .map(|(id, _)| id.clone())
            .collect::<Vec<_>>();
        for id in revoked {
            self.cancel(&id)?;
            if let Some(chat) = self.chats.get_mut(&id) {
                chat.push(
                    String::new(),
                    Role::Activity,
                    "外部操作の許可が取り消されました。",
                );
            }
        }
        Ok(())
    }
}

fn update(chat: &mut Chat, entry: &Value) {
    chat.updated = Instant::now();
    match entry["sessionUpdate"].as_str() {
        Some("user_message_chunk") if chat.turn.is_none() => {
            if entry["content"]["type"] == "text"
                && let Some(text) = entry["content"]["text"].as_str()
            {
                chat.push(String::new(), Role::User, text);
            }
        }
        Some("agent_message_chunk") => {
            if entry["content"]["type"] == "text"
                && let Some(text) = entry["content"]["text"].as_str()
            {
                // Text deltas share the last message until a tool/user boundary.
                let key = chat
                    .items
                    .last()
                    .filter(|(_, msg)| msg.role == Role::Assistant)
                    .map(|(key, _)| key.clone())
                    .unwrap_or_else(|| Uuid::new_v4().to_string());
                chat.delta(&key, Role::Assistant, text);
            }
        }
        Some("tool_call" | "tool_call_update") => {
            let Some(key) = entry["toolCallId"].as_str().filter(|s| s.len() <= 256) else {
                return;
            };
            let status = match entry["status"].as_str() {
                Some("failed") => "失敗",
                Some("completed") => "完了",
                Some("pending") => "待機中",
                _ => "実行中",
            };
            // Intentionally omit tool output, arguments and private reasoning.
            let name = match entry["kind"]
                .as_str()
                .or_else(|| entry["_meta"]["x.ai/tool"]["kind"].as_str())
            {
                Some("execute") => "コマンド",
                Some("edit" | "delete" | "move") => "ファイル操作",
                Some("read" | "search") => "調査",
                _ => "ツール",
            };
            // Tool IDs need only be unique within one turn. A new call
            // must not replace a historical activity during replay.
            let key = format!("tool-{key}");
            if entry["sessionUpdate"] == "tool_call" {
                for (old, _) in &mut chat.items {
                    if *old == key {
                        old.clear();
                    }
                }
            }
            chat.push(key, Role::Activity, &format!("{name} · {status}"));
        }
        _ => (),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn never_maps_mode_switches_or_persistent_grants_to_once() {
        let mut p = json!({"toolCall":{"title":"Execute","rawInput":{"command":"pwd"}},
            "options":[{"kind":"allow_once","optionId":"enable-always-approve"},
                       {"kind":"reject_once","optionId":"reject-once"}]});
        assert!(permission(Provider::Grok, &json!(1), &p).is_none());
        p["options"]
            .as_array_mut()
            .unwrap()
            .push(json!({"kind":"allow_once","optionId":"allow-once"}));
        let approval = permission(Provider::Grok, &json!(2), &p).unwrap();
        assert!(approval.description.contains("pwd"));
        assert_eq!(
            decision(approval, true)["result"]["outcome"]["optionId"],
            "allow-once"
        );
        p["toolCall"]["rawInput"]["command"] = json!("x".repeat(17000));
        assert!(permission(Provider::Grok, &json!(2), &p).is_none());
    }
    #[test]
    fn acp_chunks_are_joined_and_private_events_are_not_published() {
        let mut c = Chat::default();
        for (kind, text) in [
            ("user_message_chunk", "質問"),
            ("agent_message_chunk", "前"),
            ("agent_thought_chunk", "secret"),
            ("agent_message_chunk", "後"),
        ] {
            update(
                &mut c,
                &json!({"sessionUpdate":kind,"content":{"type":"text","text":text}}),
            );
        }
        assert_eq!(c.items.len(), 2);
        assert_eq!(c.items[1].1.text, "前後");
    }
}
