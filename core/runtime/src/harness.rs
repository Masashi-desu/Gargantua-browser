//! Native agent tabs. The profile affects presentation only. No transcript,
//! prompt, ticket or approval is persisted in Gargantua or replicated.
use super::*;
use gargantua_peers::{
    Page,
    harness::{self, Reply},
};
use serde::Deserialize;
use std::collections::BTreeSet;
#[cfg(not(any(target_os = "android", target_os = "ios")))]
use std::{
    path::PathBuf,
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
        mpsc,
    },
};

const VISIBILITY: &str = "harness.visibility.v1";
#[cfg(not(any(target_os = "android", target_os = "ios")))]
const PROJECTS: &str = "harness.projects.v1";
#[cfg(not(any(target_os = "android", target_os = "ios")))]
const PROVIDERS: &str = "harness.providers.v1";

#[derive(Default, Serialize, Deserialize)]
struct Visibility {
    individual: bool,
    common: BTreeSet<String>,
    profiles: BTreeMap<Uuid, BTreeSet<String>>,
}
type Preferences = BTreeMap<String, Visibility>;

fn update_visibility(db: &View<'_>, profile: Uuid, p: &Value) -> Result<Value> {
    let peer = match p["peer"].as_str() {
        None if p["peer"].is_null() => "local",
        Some(value) if value.len() == 16 && value.bytes().all(|b| b.is_ascii_hexdigit()) => value,
        _ => return Err(Fault::invalid("Expected a peer fingerprint.")),
    };
    let mut prefs: Preferences = db.setting(VISIBILITY)?;
    let provider = decode::<Option<harness::Provider>>(&p["provider"])?.unwrap_or_default();
    let scope = match provider {
        harness::Provider::Codex => peer.to_owned(),
        other => format!("{peer}/{}", other.id()),
    };
    let entry = prefs.entry(scope).or_default();
    let mut changed = false;
    if let Some(shared) = decode::<Option<bool>>(&p["shared"])? {
        entry.individual = !shared;
        changed = true;
    }
    // The first edit in a profile starts with the common list. Keep both
    // sets when switching modes so returning to either restores the choices.
    let hidden = if entry.individual {
        entry
            .profiles
            .entry(profile)
            .or_insert_with(|| entry.common.clone())
    } else {
        &mut entry.common
    };
    if !p["item"].is_null() || !p["hidden"].is_null() {
        let id = string(&p["item"])?;
        if !id
            .strip_prefix("p-")
            .or_else(|| id.strip_prefix("s-"))
            .is_some_and(harness::identifier)
        {
            return Err(Fault::invalid("Expected a project or session identifier."));
        }
        if decode::<bool>(&p["hidden"])? {
            if hidden.len() >= 10000 {
                return Err(too_large());
            }
            hidden.insert(id.into());
        } else {
            hidden.remove(id);
        }
        changed = true;
    }
    let result = json!({"shared":!entry.individual,"hidden":hidden});
    if changed {
        db.set_setting(VISIBILITY, &prefs)?;
    }
    Ok(result)
}

pub(super) fn forget_profile(db: &View<'_>, profile: Uuid) -> Result<()> {
    let mut prefs: Preferences = db.setting(VISIBILITY)?;
    let mut changed = false;
    for entry in prefs.values_mut() {
        changed |= entry.profiles.remove(&profile).is_some();
    }
    if changed {
        db.set_setting(VISIBILITY, &prefs)?;
    }
    Ok(())
}

#[cfg(not(any(target_os = "android", target_os = "ios")))]
pub(super) fn restore(store: &mut Store, files: &sync::FileSharing) -> Result<()> {
    let paths = store.transact(|db| db.setting(PROJECTS))?;
    let settings: BTreeMap<harness::Provider, harness::Options> =
        store.transact(|db| db.setting(PROVIDERS))?;
    for (provider, options) in settings {
        files.session.harness().configure(provider, options);
    }
    files.session.harness().set_projects(paths);
    Ok(())
}

#[cfg(not(any(target_os = "android", target_os = "ios")))]
fn project(store: &mut Store, files: &sync::FileSharing, p: &Value) -> Result<Value> {
    if !p["peer"].is_null() || !p["key"].is_null() {
        return Err(Fault::denied());
    }
    let path = Path::new(string(&p["path"])?);
    if !path.is_absolute() || !path.is_dir() {
        return Err(Fault::invalid("Select an existing local directory."));
    }
    // Avoid Windows' extended-length path prefix in the Codex UI.
    #[cfg(not(windows))]
    let path = path.canonicalize().map_err(|_| Fault::denied())?;
    #[cfg(windows)]
    let path = path.to_path_buf();
    if path.to_str().is_none_or(|p| p.len() > 4096) {
        return Err(Fault::invalid("Invalid directory."));
    }
    let id = harness::directory_id(&path);
    let paths = store.transact(|db| {
        let mut paths: Vec<PathBuf> = db.setting(PROJECTS)?;
        paths.retain(|old| old != &path);
        if paths.len() >= 128 {
            return Err(too_large());
        }
        paths.insert(0, path);
        db.set_setting(PROJECTS, &paths)?;
        Ok(paths)
    })?;
    files.session.harness().set_projects(paths);
    Ok(json!({"project":id}))
}

// This local endpoint deliberately has no path from sync.files or the peer wire.
#[cfg(not(any(target_os = "android", target_os = "ios")))]
fn configure(store: &mut Store, files: &sync::FileSharing, p: &Value) -> Result<Value> {
    if p.get("peer").is_some() || p.get("key").is_some() || p["confirmed"] != true {
        return Err(Fault::denied());
    }
    let provider: harness::Provider = decode(&p["provider"])?;
    let options = store.transact(|db| {
        let mut settings: BTreeMap<harness::Provider, harness::Options> = db.setting(PROVIDERS)?;
        let mut options = settings.get(&provider).cloned().unwrap_or_default();
        match (p.get("options"), p.get("preferences")) {
            (Some(launch), None) => {
                let launch: harness::Options = decode(launch)?;
                options.enabled = launch.enabled;
                options.executable = launch.executable;
            }
            (None, Some(value)) => {
                options.preferences = decode(value)?;
                if !options.preferences.valid(provider) {
                    return Err(Fault::invalid("Invalid provider settings."));
                }
            }
            _ => return Err(Fault::invalid("Choose launch or model settings.")),
        }
        if !options.valid()
            && settings
                .get(&provider)
                .is_none_or(|old| old.executable != options.executable)
        {
            return Err(Fault::invalid("Choose a local executable."));
        }
        settings.insert(provider, options.clone());
        db.set_setting(PROVIDERS, &settings)?;
        Ok(options)
    })?;
    files.session.harness().configure(provider, options);
    ok()
}

enum Source {
    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    Setup {
        rx: mpsc::Receiver<harness::Status>,
        cancelled: Arc<AtomicBool>,
    },
    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    Local(mpsc::Receiver<Reply>),
    Remote(Uuid),
}

struct Pending {
    profile: Uuid,
    started: Instant,
    source: Source,
}

#[cfg(not(any(target_os = "android", target_os = "ios")))]
type KeyPrompt = fn(&str, &Path) -> Option<String>;

#[derive(Default)]
pub(super) struct Workspace {
    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    pub(super) key_prompt: Option<KeyPrompt>,
    pending: BTreeMap<Uuid, Pending>,
}

impl Workspace {
    fn track(&mut self, profile: Uuid, source: Source) -> Result<Value> {
        let ticket = Uuid::new_v4();
        self.pending.insert(
            ticket,
            Pending {
                profile,
                started: Instant::now(),
                source,
            },
        );
        Ok(json!({"ticket":ticket}))
    }
    pub(super) fn request(
        &mut self,
        store: &mut Store,
        files: &mut sync::FileSharing,
        method: &str,
        p: &Value,
    ) -> Result<Value> {
        let profile: Uuid = decode(&p["profileId"])?;
        if store.transact(|db| db.zone(profile))? != Zone::Durable {
            return Err(Fault::denied());
        }
        self.pending.retain(|_, job| {
            #[cfg(not(any(target_os = "android", target_os = "ios")))]
            if matches!(&job.source, Source::Setup { .. }) {
                return job.started.elapsed() < Duration::from_secs(720);
            }
            job.started.elapsed() < Duration::from_secs(45)
        });
        match method {
            #[cfg(not(any(target_os = "android", target_os = "ios")))]
            "harness.configure" => configure(store, files, p),
            #[cfg(not(any(target_os = "android", target_os = "ios")))]
            "harness.setup" => {
                let provider: harness::Provider = decode(&p["provider"])?;
                let mut operation: harness::Setup = decode(&p["operation"])?;
                if p.get("peer").is_some()
                    || p.get("key").is_some()
                    || (!matches!(operation, harness::Setup::Check) && p["confirmed"] != true)
                {
                    return Err(Fault::denied());
                }
                if self.pending.len() >= 12 {
                    return Err(Fault::new("Busy", "Too many pending requests."));
                }
                if provider.uses_opencode()
                    && matches!(
                        operation,
                        harness::Setup::Login | harness::Setup::Disconnect
                    )
                {
                    if matches!(operation, harness::Setup::Login) && p["termsAccepted"] != true {
                        return Err(Fault::denied());
                    }
                    let service = p["connection"].as_str().ok_or_else(Fault::denied)?;
                    let path = p["expectedPath"].as_str().ok_or_else(Fault::denied)?;
                    operation = operation
                        .with_connection(
                            service,
                            PathBuf::from(path),
                            p.get("apiKey").map(string).transpose()?,
                            self.key_prompt,
                        )
                        .ok_or_else(Fault::denied)?;
                } else if p.get("apiKey").is_some()
                    || p.get("expectedPath").is_some()
                    || p.get("connection").is_some()
                    || matches!(operation, harness::Setup::Disconnect)
                {
                    return Err(Fault::denied());
                }
                let cancelled = Arc::new(AtomicBool::new(false));
                let rx = files
                    .session
                    .harness()
                    .setup(provider, operation, cancelled.clone())
                    .map_err(|_| Fault::new("Busy", "Provider setup is in progress."))?;
                self.track(profile, Source::Setup { rx, cancelled })
            }
            "harness.visibility" => store.transact(|db| update_visibility(db, profile, p)),
            #[cfg(not(any(target_os = "android", target_os = "ios")))]
            "harness.project" => project(store, files, p),
            "harness.start" => {
                if self.pending.len() >= 12 {
                    return Err(Fault::new("Busy", "Too many pending requests."));
                }
                let request: harness::Request = decode(&p["request"])?;
                if !request.valid() {
                    return Err(Fault::denied());
                }
                let source = if !p["peer"].is_null() {
                    let started = files.request(
                        store,
                        "sync.files.start",
                        &json!({
                            "peer":p["peer"],"key":p["key"],"query":{"harness":request}
                        }),
                    )?;
                    Source::Remote(decode(&started["ticket"])?)
                } else {
                    #[cfg(any(target_os = "android", target_os = "ios"))]
                    return Err(Fault::denied());
                    #[cfg(not(any(target_os = "android", target_os = "ios")))]
                    {
                        if !p["key"].is_null() {
                            return Err(Fault::denied());
                        }
                        let rx = files
                            .session
                            .harness()
                            .submit(request, Default::default())
                            .map_err(|_| Fault::new("Busy", "The agent is unavailable."))?;
                        Source::Local(rx)
                    }
                };
                self.track(profile, source)
            }
            "harness.poll" | "harness.cancel" => {
                let id = decode::<Uuid>(&p["ticket"])?;
                let job = self
                    .pending
                    .get(&id)
                    .filter(|job| job.profile == profile)
                    .ok_or_else(Fault::stale)?;
                if method == "harness.cancel" {
                    match job.source {
                        Source::Remote(ticket) => files.session.cancel(ticket),
                        #[cfg(not(any(target_os = "android", target_os = "ios")))]
                        Source::Local(_) => {}
                        #[cfg(not(any(target_os = "android", target_os = "ios")))]
                        Source::Setup { ref cancelled, .. } => {
                            cancelled.store(true, Ordering::Release)
                        }
                    }
                    self.pending.remove(&id);
                    return ok();
                }
                let result: Result<Reply> = match &job.source {
                    Source::Remote(ticket) => match files.session.poll(*ticket) {
                        Ok(None) => return Ok(json!({"result": null})),
                        Ok(Some(received)) => match received.page {
                            Page::Harness { reply } => Ok(*reply),
                            _ => Err(Fault::denied()),
                        },
                        Err(e) => Err(e),
                    },
                    #[cfg(not(any(target_os = "android", target_os = "ios")))]
                    Source::Setup { rx, .. } => {
                        let status = match rx.try_recv() {
                            Ok(status) => Ok(status),
                            Err(mpsc::TryRecvError::Empty) => return Ok(json!({"result":null})),
                            Err(mpsc::TryRecvError::Disconnected) => Err(Fault::stale()),
                        };
                        self.pending.remove(&id);
                        return Ok(json!({"result":status?}));
                    }
                    #[cfg(not(any(target_os = "android", target_os = "ios")))]
                    Source::Local(rx) => match rx.try_recv() {
                        Ok(reply) => Ok(reply),
                        Err(mpsc::TryRecvError::Empty) => return Ok(json!({"result":null})),
                        Err(mpsc::TryRecvError::Disconnected) => Err(Fault::stale()),
                    },
                };
                self.pending.remove(&id);
                Ok(json!({"result":result?}))
            }
            _ => Err(unknown()),
        }
    }
}
