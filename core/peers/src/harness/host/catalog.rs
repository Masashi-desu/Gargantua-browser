use super::{Issue, Project, Result, Session, Uuid};
use serde_json::Value;
use sha2::{Digest, Sha256};
use std::{
    collections::{BTreeMap, VecDeque},
    path::{Path, PathBuf},
};

pub(super) fn short(value: &str, limit: usize) -> String {
    value
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
        .chars()
        .take(limit)
        .collect()
}

pub fn directory_id(path: &Path) -> String {
    use std::fmt::Write;
    let mut id = String::from("p-");
    for byte in Sha256::digest(path.to_string_lossy().as_bytes()) {
        let _ = write!(id, "{byte:02x}");
    }
    id
}

pub(super) fn issue(error: &Value) -> Issue {
    let message = error["message"]
        .as_str()
        .unwrap_or_default()
        .to_ascii_lowercase();
    if error["code"] == -32000
        || message.contains("authentication")
        || message.contains("sign in")
        || message.contains("login")
        || message.contains("unauthorized")
        || message.contains("401")
    {
        Issue::SignIn
    } else if error["code"] == -32601 || error["code"] == -32602 {
        Issue::Unsupported
    } else if message.contains("not found") || message.contains("no rollout") {
        Issue::Stale
    } else if message.contains("busy") || message.contains("in progress") {
        Issue::Busy
    } else {
        Issue::Unavailable
    }
}

#[derive(Default)]
pub(super) struct Catalog {
    pub directories: BTreeMap<String, PathBuf>,
    pub threads: BTreeMap<String, String>,
    cursors: VecDeque<(Uuid, String, String)>,
}

impl Catalog {
    pub fn known(&self, session: &str) -> Result<&String> {
        self.threads.get(session).ok_or(Issue::Stale)
    }

    pub fn remember(&mut self, owner: &str, cursor: &Value) -> Option<Uuid> {
        let token = cursor.as_str().filter(|v| !v.is_empty())?;
        let key = Uuid::new_v4();
        self.cursors
            .push_back((key, owner.to_owned(), token.to_owned()));
        if self.cursors.len() > 256 {
            self.cursors.pop_front();
        }
        Some(key)
    }

    pub fn cursor(&self, owner: &str, key: Option<Uuid>) -> Result<Option<&str>> {
        let Some(key) = key else {
            return Ok(None);
        };
        self.cursors
            .iter()
            .find(|(k, scope, _)| *k == key && scope == owner)
            .map(|(_, _, token)| Some(token.as_str()))
            .ok_or(Issue::Stale)
    }

    /// Create project IDs only from host-side selections or provider results.
    pub fn projects(
        &mut self,
        pinned: &[PathBuf],
        sessions: impl IntoIterator<Item = (PathBuf, Session)>,
    ) -> Vec<Project> {
        let mut projects = Vec::new();
        let mut add = |path: &Path, session: Option<Session>| {
            let Some(location) = path
                .to_str()
                .filter(|s| s.len() <= 4096 && path.is_absolute())
            else {
                return;
            };
            let id = directory_id(path);
            self.directories.insert(id.clone(), path.to_owned());
            let index = projects
                .iter()
                .position(|p: &Project| p.id == id)
                .unwrap_or_else(|| {
                    projects.push(Project {
                        id: id.clone(),
                        name: path
                            .file_name()
                            .and_then(|s| s.to_str())
                            .unwrap_or(location)
                            .into(),
                        location: location.into(),
                        sessions: vec![],
                    });
                    projects.len() - 1
                });
            if let Some(session) = session {
                self.threads.insert(session.id.clone(), id);
                projects[index].sessions.push(session);
            }
        };
        for path in pinned {
            add(path, None);
        }
        for (path, session) in sessions {
            add(&path, Some(session));
        }
        projects
    }
}
