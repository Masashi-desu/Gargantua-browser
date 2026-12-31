use super::{Approval, Lease, Message, Reply, Role, Uuid};
use serde_json::Value;
use std::{collections::BTreeMap, time::Instant};

pub(super) struct Pending {
    pub id: Value,
    pub description: String,
    pub choices: Option<(String, String)>,
}

pub(super) struct Chat {
    pub owner: Lease,
    pub updated: Instant,
    pub turn: Option<String>,
    pub model: Option<String>,
    pub pending: BTreeMap<Uuid, Pending>,
    pub before: Option<Uuid>,
    pub items: Vec<(String, Message)>,
    pub finished: Option<String>,
    pub truncated: bool,
    pub changes: BTreeMap<String, String>,
}

impl Default for Chat {
    fn default() -> Self {
        Self {
            owner: Lease::default(),
            updated: Instant::now(),
            turn: None,
            model: None,
            pending: BTreeMap::new(),
            before: None,
            items: vec![],
            finished: None,
            truncated: false,
            changes: BTreeMap::new(),
        }
    }
}

const TEXT_LIMIT: usize = 128 * 1024;

fn clipped(value: &str) -> String {
    if value.len() <= TEXT_LIMIT {
        return value.into();
    }
    let mut len = TEXT_LIMIT;
    while !value.is_char_boundary(len) {
        len -= 1;
    }
    format!("{}\n…（続きは PC 側で表示）", &value[..len])
}

impl Chat {
    pub fn snapshot(&self, id: &str, caller: &Lease) -> Reply {
        let mut size = 0;
        let mut messages = Vec::new();
        let mut truncated = self.truncated;
        for (_, msg) in self.items.iter().rev() {
            size += msg.text.len() + 64;
            if size > 300 * 1024 || messages.len() >= 256 {
                truncated = true;
                break;
            }
            messages.push(msg.clone());
        }
        if truncated {
            messages.push(Message {
                role: Role::Activity,
                text: "表示を省略した項目があります。全文は PC 側で確認できます。".into(),
            });
        }
        messages.reverse();
        let controls = caller.controls(&self.owner) && self.owner.live();
        let approval = if controls {
            self.pending.first_key_value().map(|(id, p)| Approval {
                id: *id,
                description: p.description.clone(),
            })
        } else {
            None
        };
        Reply {
            session: Some(id.to_owned()),
            messages,
            before: self.before,
            model: self.model.clone(),
            turn: self.turn.clone(),
            observing: self.turn.is_some() && !controls,
            approval,
            ..Default::default()
        }
    }

    pub fn push(&mut self, key: String, role: Role, text: &str) {
        if text.is_empty() {
            return;
        }
        let msg = Message {
            role,
            text: clipped(text),
        };
        if !key.is_empty()
            && let Some((_, last)) = self.items.iter_mut().rev().find(|(k, _)| *k == key)
        {
            *last = msg;
        } else {
            self.items.push((key, msg));
        }
        // Keep a bounded sliding window even for long tool-heavy turns.
        // Older history is still owned by the provider.
        let mut bytes = 0;
        for (index, (_, msg)) in self.items.iter().enumerate().rev() {
            bytes += msg.text.len();
            if bytes > 512 * 1024 || self.items.len() - index > 300 {
                self.items.drain(..=index);
                self.truncated = true;
                break;
            }
        }
    }

    pub fn delta(&mut self, id: &str, role: Role, text: &str) {
        if let Some((_, msg)) = self.items.iter_mut().rev().find(|(k, _)| k == id) {
            if msg.text.len() < TEXT_LIMIT {
                msg.text.push_str(text);
                if msg.text.len() > TEXT_LIMIT {
                    msg.text = clipped(&msg.text);
                }
            }
        } else {
            self.push(id.to_owned(), role, text);
        }
    }
}
