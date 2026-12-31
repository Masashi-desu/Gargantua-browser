//! One ordered mailbox per data directory. No platform or renderer code runs in a transaction.
#![forbid(unsafe_code)]

mod browser;
mod harness;
mod library;
mod media;
mod sessions;
mod state;
mod sync;

use gargantua_contracts::*;
use gargantua_domain as domain;
use gargantua_store::{
    Collection::{self, *},
    Filter, Store, View, Zone,
};
use serde::{Serialize, de::DeserializeOwned};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::{
    collections::{BTreeMap, VecDeque},
    path::Path,
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};
use uuid::Uuid;

const FEATURES: &[&str] = &[
    "browser.v1",
    "profiles.private",
    "state.changes",
    "operations",
    "surface.generations",
    "policy.v1",
    "media.one-use",
    "switch.live",
    "route.choices",
    "route.open",
    "recovery.v1",
    "sync.v1",
    "sync.pair.v2",
    "sync.files.v1",
    "harness.v1",
];
const MIN_FRAME: usize = 1024;
const MAX_CHANGES: usize = 128;
const EXTERNAL: &str = "externalOpenPolicy";

pub fn now_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis() as u64
}
fn decode<T: DeserializeOwned>(v: &Value) -> Result<T> {
    Ok(serde_json::from_value(v.clone())?)
}
fn encode(v: impl Serialize) -> Result<Value> {
    Ok(serde_json::to_value(v)?)
}
fn string(v: &Value) -> Result<&str> {
    v.as_str()
        .filter(|s| !s.is_empty() && !s.contains('\0'))
        .ok_or_else(|| Fault::invalid("Expected a non-empty string."))
}
fn time(p: &Value) -> f64 {
    p["at"].as_f64().unwrap_or_else(|| now_ms() as f64)
}
fn limit(p: &Value) -> usize {
    p["limit"].as_i64().unwrap_or(1000).clamp(0, 10000) as usize
}
fn ok() -> Result<Value> {
    Ok(json!({}))
}
fn incompatible() -> Fault {
    Fault::new("Incompatible", "No compatible protocol or feature set.")
}
fn too_large() -> Fault {
    Fault::new(
        "FrameTooLarge",
        "The negotiated message limit was exceeded.",
    )
}
fn stale_plan(id: Uuid) -> Fault {
    Fault::new("StaleEngineSwitch", "The switch is no longer current.").entity(id)
}
fn duplicate(kind: &'static str, id: impl ToString) -> Fault {
    Fault::new("DuplicateEntity", kind).entity(id)
}

#[derive(Clone, Default)]
struct Active {
    revision: u64,
    // None denotes a state-only connection. Some(empty) means the host
    // explicitly withdrew every provider, including from future operations.
    engines: Option<BTreeMap<String, Engine>>,
    switches: BTreeMap<Uuid, SwitchPlan>,
    surfaces: BTreeMap<Uuid, Surface>,
    choices: VecDeque<state::Choice>,
    consents: BTreeMap<Uuid, media::Consent>,
    next_generation: u64,
    changes: VecDeque<Value>,
}
struct Context<'a> {
    db: &'a View<'a>,
    active: &'a mut Active,
}

pub struct Runtime {
    store: Store,
    files: sync::FileSharing,
    harness: harness::Workspace,
    active: Active,
    connection: Option<Uuid>,
    max_frame: usize,
}
impl Runtime {
    pub fn open(path: Option<&Path>) -> Result<Self> {
        let mut store = Store::open(path)?;
        let revision = store.transact(|db| db.setting::<u64>("revision"))?;
        let files = sync::FileSharing::default();
        #[cfg(not(any(target_os = "android", target_os = "ios")))]
        harness::restore(&mut store, &files)?;
        Ok(Self {
            store,
            files,
            harness: harness::Workspace::default(),
            active: Active {
                revision,
                ..Active::default()
            },
            connection: None,
            max_frame: MAX_FRAME,
        })
    }
    /// In-process PC supervisors collect provider keys outside the browser
    /// host. The provider worker invokes this callback, never the DB mailbox.
    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    pub fn set_provider_key_prompt(&mut self, prompt: fn(&str, &Path) -> Option<String>) {
        self.harness.key_prompt = Some(prompt);
    }
    pub fn frame_limit(&self) -> usize {
        self.max_frame
    }
    pub fn dispatch(&mut self, bytes: &[u8]) -> Vec<u8> {
        let response = if bytes.len() > self.max_frame {
            failure(None, &too_large())
        } else {
            match serde_json::from_slice::<Request>(bytes) {
                Ok(req) => {
                    let id = req.id;
                    match self.invoke(req) {
                        Ok(result) => {
                            let mut value = success(id, result);
                            value["meta"] = json!({"revision":self.active.revision,"connectionId":self.connection});
                            value
                        }
                        Err(err) => failure(Some(id), &err),
                    }
                }
                Err(e) if e.is_data() => {
                    failure(None, &Fault::invalid("Invalid JSON-RPC request."))
                }
                Err(_) => failure(None, &Fault::new("ParseError", "Invalid JSON.")),
            }
        };
        // Error details (e.g. a supplied identifier) are subject to the same
        // limit as successful results. Never put an oversized frame on the wire.
        let bytes = response.to_string().into_bytes();
        if bytes.len() > self.max_frame {
            let id = serde_json::from_value(response["id"].clone()).ok();
            return failure(id, &too_large()).to_string().into_bytes();
        }
        bytes
    }
    pub fn invoke(&mut self, req: Request) -> Result<Value> {
        let start = Instant::now();
        let now = now_ms();
        req.validate(now)?;
        // Wall-clock corrections cannot prolong a command once admitted.
        let budget = Duration::from_millis((req.meta.deadline_unix_ms - now).min(30_000));
        if req.method == "system.hello" {
            return self.hello(&req.params);
        }
        let Some(connection) = self.connection else {
            return Err(incompatible());
        };
        if req.method == "system.status" {
            return Ok(json!({"connectionId":connection,"revision":self.active.revision}));
        }
        // Sync and agent requests can contain keys, prompts and private data.
        // Neither the response nor a digest of the input belongs in the operation log.
        if (req.method.starts_with("sync.") || req.method.starts_with("harness."))
            && req.meta.idempotency_key.is_some()
        {
            return Err(Fault::denied());
        }
        let expected_revision = decode::<Option<u64>>(&req.params["expectedStateRevision"])?;
        if expected_revision.is_some_and(|r| r != self.active.revision)
            && req.meta.idempotency_key.is_none()
        {
            return Err(Fault::conflict(self.active.revision));
        }
        #[cfg(not(any(target_os = "android", target_os = "ios")))]
        if matches!(
            req.method.as_str(),
            "sync.pair.approve" | "sync.pair.revoke"
        ) {
            return self
                .files
                .change_link(&mut self.store, &req.method, &req.params);
        }
        if req.method.starts_with("harness.") {
            return self.harness.request(
                &mut self.store,
                &mut self.files,
                &req.method,
                &req.params,
            );
        }
        if req.method.starts_with("sync.files.") {
            if req.method == "sync.files.start" && !req.params["query"]["harness"].is_null() {
                return Err(Fault::denied());
            }
            return self
                .files
                .request(&mut self.store, &req.method, &req.params);
        }
        let mut active = self.active.clone();
        let result = self.store.transact(|db| {
            // Live capabilities must never be serialized into receipts or
            // replayed across a consumed, expired or disconnected session.
            let key = if let Some(id) = req.meta.idempotency_key.filter(|_| {
                !req.method.starts_with("session.media.") && req.method != "switch.commitLive"
            }) {
                let digest = Sha256::digest(serde_json::to_vec(&(&req.method, &req.params))?);
                if let Some(value) = db.find_operation(id, Some(&digest), now)? {
                    if value.to_string().len() + 256 > self.max_frame {
                        return Err(too_large());
                    }
                    return Ok(value);
                }
                Some((id, digest))
            } else {
                None
            };
            if expected_revision.is_some_and(|r| r != active.revision) {
                return Err(Fault::conflict(active.revision));
            }
            let output = Context {
                db,
                active: &mut active,
            }
            .execute(&req.method, &req.params)?;
            if output.to_string().len() + 256 > self.max_frame {
                return Err(too_large());
            }
            if db.has_changes()
                || matches!(
                    req.method.as_str(),
                    "engine.register" | "engine.registerAll"
                )
            {
                active.revision += 1;
                if db.has_durable_changes() {
                    db.set_setting("revision", &active.revision)?;
                }
                active.changes.push_back(
                    json!({"method":req.method,"revision":active.revision,"requestId":req.id}),
                );
                if active.changes.len() > MAX_CHANGES {
                    active.changes.pop_front();
                }
                if let Some((id, digest)) = key {
                    db.save_operation(id, &digest, &output, now)?;
                }
            }
            if start.elapsed() >= budget {
                return Err(Fault::expired());
            }
            Ok(output)
        })?;
        self.active = active;
        Ok(result)
    }
    fn hello(&mut self, p: &Value) -> Result<Value> {
        let min: u32 = decode(&p["minVersion"])?;
        let max: u32 = decode(&p["maxVersion"])?;
        let nonce: Uuid = decode(&p["nonce"])?;
        let required: Vec<String> =
            decode::<Option<_>>(&p["requiredFeatures"])?.unwrap_or_default();
        let bound: usize = decode::<Option<_>>(&p["maxFrameBytes"])?.unwrap_or(MAX_FRAME);
        if self.connection.is_some()
            || nonce.is_nil()
            || !(min..=max).contains(&VERSION)
            || bound < MIN_FRAME
            || required.iter().any(|f| !FEATURES.contains(&f.as_str()))
        {
            return Err(incompatible());
        }
        self.connection = Some(Uuid::new_v4());
        self.max_frame = bound.min(MAX_FRAME);
        Ok(
            json!({"version":VERSION,"buildId":env!("CARGO_PKG_VERSION"),"maxFrameBytes":self.max_frame,
            "nonce":nonce,"connectionId":self.connection,"features":FEATURES,"revision":self.active.revision}),
        )
    }
}

impl Context<'_> {
    fn execute(&mut self, method: &str, p: &Value) -> Result<Value> {
        match method {
            "runtime.recover" => self.recover(decode(&p["profileId"])?),
            "operation.get" => {
                let id = decode(&p["operationId"])?;
                Ok(match self.db.find_operation(id, None, now_ms())? {
                    Some(result) => json!({"state":"Committed","result":result}),
                    None => json!({"state":"Unknown"}),
                })
            }
            "address.parse" => encode(domain::address(string(&p["text"])?)?),
            "address.resolve" => encode(domain::native_address(string(&p["text"])?)?),
            "database.configuration" => self.db.configuration(),
            "database.overview" => self.db.overview(decode(&p["profileId"])?),
            "state.snapshot" | "state.window" | "state.changes" | "state.seed"
            | "engine.register" | "engine.registerAll" | "engine.get" => self.state(method, p),
            "route.open" | "route.request" | "route.pending" | "route.choose" | "route.cancel"
            | "route.resolve" | "route.pattern" | "route.engine" | "policy.evaluate"
            | "policy.get" | "policy.save" => self.policy(method, p),
            _ => match method.split('.').next().unwrap_or_default() {
                "profile" | "window" | "tab" | "navigation" | "switch" => self.browser(method, p),
                "sync" => self.sync(method, p),
                "session" | "surface" => self.session(method, p),
                _ => self.library(method, p),
            },
        }
    }
    fn profile(&self, id: Uuid) -> Result<Profile> {
        self.db
            .get(Profiles, id)?
            .ok_or_else(|| Fault::new("UnknownProfile", "Unknown profile.").entity(id))
    }
    fn window(&self, id: Uuid) -> Result<Window> {
        self.db
            .get(Windows, id)?
            .ok_or_else(|| Fault::new("UnknownWindow", "Unknown window.").entity(id))
    }
    fn tab(&self, id: Uuid) -> Result<Tab> {
        self.db
            .get(Tabs, id)?
            .ok_or_else(|| Fault::new("UnknownTab", "Unknown tab.").entity(id))
    }
    fn engine(&self, id: &str) -> Option<&Engine> {
        self.active.engines.as_ref()?.get(id)
    }
    fn require_engine(&self, id: &str, profile: &Profile, dashboard: bool) -> Result<()> {
        let engine = self.engine(id).ok_or_else(Fault::unavailable)?;
        domain::check_engine(engine, profile.is_ephemeral, dashboard)
    }
    fn check_configured_engine(&self, id: &str, profile: &Profile, dashboard: bool) -> Result<()> {
        // Offline imports and database tools can edit state without a live
        // engine. An operation that creates a surface always uses require_engine.
        if self.active.engines.is_some() {
            self.require_engine(id, profile, dashboard)?;
        }
        Ok(())
    }
    fn get(&self, table: Collection, p: &Value) -> Result<Value> {
        encode(self.db.get::<Value>(table, string(&p["id"])?)?)
    }
    fn remove(&self, table: Collection, p: &Value) -> Result<Value> {
        self.db.delete(table, string(&p["id"])?)?;
        ok()
    }
}
fn unknown() -> Fault {
    Fault::new(
        "MethodNotFound",
        "This core does not support the requested operation.",
    )
}
