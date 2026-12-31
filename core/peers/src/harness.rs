//! The native client and the enrolled phone use the same small vocabulary.
//! No executable, argument, working directory or arbitrary RPC crosses the wire.
use serde::{Deserialize, Serialize};
use uuid::Uuid;

#[cfg(not(any(target_os = "android", target_os = "ios")))]
mod host;
#[cfg(not(any(target_os = "android", target_os = "ios")))]
pub use host::{Hub, Lease, Options, Preferences, Setup, Status, directory_id};

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Provider {
    #[default]
    Codex,
    Grok,
    Opencode,
}

impl Provider {
    pub fn uses_opencode(self) -> bool {
        self == Self::Opencode
    }

    // OpenCode combines many providers into one menu. The byte limit on
    // peer responses remains independent of this validation bound.
    fn model_limit(self) -> usize {
        if self.uses_opencode() { 8192 } else { 2048 }
    }

    pub fn id(self) -> &'static str {
        match self {
            Self::Codex => "codex",
            Self::Grok => "grok",
            Self::Opencode => "opencode",
        }
    }

    pub fn command(self) -> &'static str {
        self.id()
    }
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Request {
    pub provider: Provider,
    pub action: Action,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "camelCase", deny_unknown_fields)]
pub enum Action {
    List {
        cursor: Option<Uuid>,
    },
    Read {
        session: String,
        before: Option<Uuid>,
    },
    Send {
        project: String,
        session: Option<String>,
        text: String,
        model: Option<String>,
    },
    Interrupt {
        session: String,
        turn: String,
    },
    Decide {
        session: String,
        approval: Uuid,
        accept: bool,
    },
}

pub fn identifier(id: &str) -> bool {
    (1..=160).contains(&id.len())
        && id
            .bytes()
            .all(|c| c.is_ascii_alphanumeric() || b"-_".contains(&c))
}

/// Model IDs are opaque to the UI. Only a PC catalog entry (including an
/// explicit PC override) can be selected. Never accept commands or URLs.
pub fn model_id(value: &str) -> bool {
    (1..=192).contains(&value.len())
        && value.as_bytes()[0].is_ascii_alphanumeric()
        && value
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"-_./:@+~".contains(&b))
        && !value.contains("..")
        && !value.contains("//")
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct LlmProvider {
    pub id: String,
    pub name: String,
}

/// The opaque ID selects the exact route. Never build a request from a
/// translated name, publisher namespace or the selected list section.
#[derive(Clone, Default, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct ModelChoice {
    pub id: String,
    pub name: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub llm_provider: Option<LlmProvider>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub namespace: Option<String>,
}

impl ModelChoice {
    fn valid(&self, harness: Provider) -> bool {
        let label = |s: &str| !s.is_empty() && s.len() <= 384 && !s.chars().any(char::is_control);
        if !model_id(&self.id) || !label(&self.name) {
            return false;
        }
        let Some(provider) = &self.llm_provider else {
            return !harness.uses_opencode() && self.namespace.is_none();
        };
        let Some((id, model)) = self.id.split_once('/') else {
            return false;
        };
        harness.uses_opencode()
            && id == provider.id
            && label(&provider.name)
            && !model.ends_with('/')
            && !model.is_empty()
            && self.namespace.as_deref().is_none_or(|ns| {
                model
                    .rsplit_once('/')
                    .is_some_and(|(prefix, _)| ns == prefix)
            })
    }
}

impl Request {
    pub fn valid(&self) -> bool {
        match &self.action {
            Action::List { .. } => true,
            Action::Read { session, .. } => identifier(session),
            Action::Send {
                project,
                session,
                text,
                model,
            } => {
                model.as_deref().is_none_or(model_id)
                    && identifier(project)
                    && session.as_deref().is_none_or(identifier)
                    && text.len() <= 64 * 1024
                    && !text.trim().is_empty()
                    && !text.contains('\0')
            }
            Action::Interrupt { session, turn } => identifier(session) && identifier(turn),
            Action::Decide {
                session, approval, ..
            } => identifier(session) && !approval.is_nil(),
        }
    }
    pub fn changes_state(&self) -> bool {
        !matches!(self.action, Action::List { .. } | Action::Read { .. })
    }
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Project {
    pub id: String,
    pub name: String,
    pub location: String,
    pub sessions: Vec<Session>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct Session {
    pub id: String,
    pub title: String,
    pub updated_at: i64,
    pub running: bool,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Message {
    pub role: Role,
    pub text: String,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Role {
    User,
    Assistant,
    Activity,
    Error,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Approval {
    pub id: Uuid,
    pub description: String,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Issue {
    Disabled,
    NotInstalled,
    Unavailable,
    Busy,
    Stale,
    Denied,
    SignIn,
    InvalidProject,
    InvalidModel,
    Unsupported,
    Unconfirmed,
}

#[derive(Clone, Debug, Default, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Reply {
    pub error: Option<Issue>,
    pub projects: Vec<Project>,
    pub cursor: Option<Uuid>,
    pub session: Option<String>,
    pub messages: Vec<Message>,
    pub before: Option<Uuid>,
    pub turn: Option<String>,
    /// The turn is running on another device and cannot be controlled here.
    pub observing: bool,
    pub approval: Option<Approval>,
    pub model: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub models: Vec<ModelChoice>,
    #[serde(rename = "defaultModel", skip_serializing_if = "Option::is_none")]
    pub default_model: Option<String>,
}

impl Reply {
    pub fn error(error: Issue) -> Self {
        Self {
            error: Some(error),
            ..Self::default()
        }
    }

    pub(crate) fn matches(&self, request: &Request) -> bool {
        if (!self.models.is_empty() || self.default_model.is_some())
            && (!matches!(request.action, Action::List { .. })
                || self.error.is_some()
                || self.models.len() > request.provider.model_limit()
                || self.models.iter().any(|m| !m.valid(request.provider))
                || self
                    .default_model
                    .as_deref()
                    .is_some_and(|id| !self.models.iter().any(|m| m.id == id)))
        {
            return false;
        }
        if self.observing && (self.turn.is_none() || self.approval.is_some()) {
            return false;
        }
        if self.error.is_some() {
            return self.projects.is_empty()
                && self.session.is_none()
                && self.messages.is_empty()
                && self.approval.is_none()
                && self.turn.is_none();
        }
        match &request.action {
            Action::List { .. } => {
                self.session.is_none()
                    && self.turn.is_none()
                    && self.approval.is_none()
                    && self.messages.is_empty()
                    && self
                        .projects
                        .iter()
                        .all(|p| identifier(&p.id) && p.sessions.iter().all(|s| identifier(&s.id)))
            }
            action => {
                let Some(id) = self.session.as_deref() else {
                    return false;
                };
                self.projects.is_empty()
                    && identifier(id)
                    && self.cursor.is_none()
                    && self.turn.as_deref().is_none_or(identifier)
                    && (self.approval.is_none() || self.turn.is_some())
                    && match action {
                        Action::Read { session, .. }
                        | Action::Interrupt { session, .. }
                        | Action::Decide { session, .. } => session == id,
                        Action::Send { session, .. } => session.as_deref().is_none_or(|s| s == id),
                        _ => false,
                    }
            }
        }
    }
}
