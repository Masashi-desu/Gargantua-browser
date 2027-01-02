use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::collections::{BTreeMap, BTreeSet};
use uuid::Uuid;

pub type Fields = BTreeMap<String, Value>;

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct Engine {
    pub id: String,
    pub display_name: String,
    pub version: String,
    pub capabilities: BTreeSet<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub plugin_identifier: Option<String>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Profile {
    pub id: Uuid,
    pub name: String,
    pub preferred_engine: String,
    #[serde(default)]
    pub is_ephemeral: bool,
    pub created_at: f64,
    pub updated_at: f64,
    #[serde(default = "Profile::default_appearance")]
    pub appearance: Value,
    #[serde(default)]
    pub settings: Fields,
    #[serde(flatten)]
    pub other: Fields,
}

impl Profile {
    pub fn default_appearance() -> Value {
        json!({
            "theme":{"identifier":"gargantua","colors":["#8B441B","#EFBF94","#07080B"]},
            "avatar":{"kind":"color","colorHex":"#3D8B63"}
        })
    }
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Window {
    pub id: Uuid,
    #[serde(rename = "profileID")]
    pub profile: Uuid,
    #[serde(rename = "tabIDs", default)]
    pub tabs: Vec<Uuid>,
    #[serde(rename = "selectedTabID")]
    pub selected: Option<Uuid>,
    pub placement: Option<Value>,
    pub created_at: f64,
    pub updated_at: f64,
}
#[derive(Clone, Copy, Debug, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub enum Loading {
    #[default]
    Idle,
    Loading,
    Interactive,
    Complete,
    Failed,
    Crashed,
}

#[derive(Clone, Copy, Debug, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub enum Replay {
    #[serde(rename = "safeGET")]
    SafeGet,
    #[default]
    RequiresUserConfirmation,
    Prohibited,
}
#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Tab {
    pub id: Uuid,
    #[serde(rename = "profileID")]
    pub profile: Uuid,
    #[serde(rename = "windowID")]
    pub window: Uuid,
    #[serde(rename = "engineID")]
    pub engine: String,
    pub url: Option<String>,
    #[serde(default)]
    pub title: String,
    #[serde(default)]
    pub loading_state: Loading,
    #[serde(default)]
    pub is_pinned: bool,
    #[serde(default)]
    pub is_muted: bool,
    #[serde(default)]
    pub shared_resources: Vec<Value>,
    pub replay_safety: Option<Replay>,
    pub created_at: f64,
    pub updated_at: f64,
    #[serde(default)]
    pub revision: u64,
}
#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Visit {
    pub id: Uuid,
    #[serde(rename = "profileID")]
    pub profile: Uuid,
    #[serde(rename = "tabID")]
    pub tab: Option<Uuid>,
    pub url: String,
    pub title: String,
    pub visited_at: f64,
    pub transition: String,
    /// Kept with the visit even after its tab closes or navigates elsewhere.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub replay_safety: Option<Replay>,
}
#[derive(Clone, Debug, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct SwitchPlan {
    pub id: Uuid,
    #[serde(rename = "tabID")]
    pub tab: Uuid,
    #[serde(rename = "profileID")]
    pub profile: Uuid,
    #[serde(rename = "sourceEngineID")]
    pub source: String,
    #[serde(rename = "targetEngineID")]
    pub target: String,
    pub url: String,
    pub shared_resources: Vec<Value>,
    pub replay_safety: Replay,
    pub tab_revision: f64,
    pub created_at: f64,
    pub expected_revision: u64,
}
#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Bookmark {
    pub id: Uuid,
    #[serde(rename = "profileID")]
    pub profile: Uuid,
    #[serde(rename = "parentID")]
    pub parent: Option<Uuid>,
    pub root: String,
    pub title: String,
    pub url: Option<String>,
    pub sort_order: i64,
    pub created_at: f64,
    pub updated_at: f64,
}
#[derive(Clone, Debug, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub enum Pattern {
    Exact {
        #[serde(rename = "_0")]
        url: String,
    },
    Origin {
        scheme: String,
        host: String,
        port: Option<u16>,
    },
    Host {
        #[serde(rename = "_0")]
        host: String,
        #[serde(rename = "includeSubdomains")]
        include_subdomains: bool,
    },
    PathPrefix {
        host: String,
        path: String,
    },
    Scheme {
        #[serde(rename = "_0")]
        scheme: String,
    },
}
#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Rule {
    pub id: Uuid,
    pub pattern: Pattern,
    #[serde(rename = "profileID")]
    pub profile: Option<Uuid>,
    #[serde(rename = "engineID")]
    pub engine: Option<String>,
    pub priority: i64,
    pub is_enabled: bool,
    pub was_explicitly_approved: bool,
    pub created_at: f64,
    pub updated_at: f64,
}
#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum DefaultProfile {
    AlwaysAsk {},
    ExplicitlySelected {
        #[serde(rename = "_0")]
        id: Uuid,
    },
}
#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub enum RuleHandling {
    Disabled,
    ExplicitlyEnabled,
}
#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Policy {
    pub default_profile: DefaultProfile,
    pub url_rule_handling: RuleHandling,
}
impl Default for Policy {
    fn default() -> Self {
        Self {
            default_profile: DefaultProfile::AlwaysAsk {},
            url_rule_handling: RuleHandling::Disabled,
        }
    }
}
#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Grant {
    pub id: Uuid,
    #[serde(rename = "profileID")]
    pub profile: Option<Uuid>,
    pub subject: Value,
    pub scope: String,
    pub resource: Value,
    pub decision: Decision,
    pub granted_by: Value,
    pub created_at: f64,
    pub expires_at: Option<f64>,
}
#[derive(Clone, Copy, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub enum Decision {
    Allow,
    Deny,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Surface {
    pub session_id: Uuid,
    pub generation: u64,
    pub surface_generation: u64,
    pub attached: bool,
    pub event_sequence: u64,
    pub tab_id: Uuid,
    pub profile_id: Uuid,
    pub engine_id: String,
    pub navigation_id: Option<Uuid>,
    /// Only the first completion may create a visit. Never trust a host's copy.
    #[serde(skip)]
    pub completed: bool,
    #[serde(skip)]
    pub committed: bool,
}
