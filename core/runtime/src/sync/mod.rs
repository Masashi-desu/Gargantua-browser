//! The host transports opaque, independently replaceable device files. Each
//! file is a replica, not a database backup. No I/O with a provider happens in
//! the core transaction. Read every destination before publishing to any.
mod crypto;
mod files;
pub(super) use files::FileSharing;
mod merge;
mod model;
mod pairing;
mod project;

use super::*;
use crypto::Vault;
use model::*;
use serde::Deserialize;
use std::collections::BTreeSet;

fn invalid() -> Fault {
    Fault::new(
        "InvalidSyncData",
        "The sync file is invalid or failed authentication.",
    )
}
fn full() -> Fault {
    Fault::new("SyncTooLarge", "The sync file exceeds the size limit.")
}

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct Wire {
    version: u32,
    device: Uuid,
    records: Vec<Record>,
}

impl Wire {
    fn read(vault: &Vault, p: &Value) -> Result<Self> {
        let name = string(&p["fileName"])?;
        let file: Self = vault.open(name, string(&p["payload"])?)?;
        if file.version != 1 || file.device.is_nil() || name != vault.filename(file.device) {
            return Err(invalid());
        }
        let mut profiles = BTreeSet::new();
        let mut previous = None;
        for record in &file.records {
            record.validate()?;
            let key = record.key;
            if previous.is_some_and(|k| k >= key) {
                return Err(invalid());
            }
            previous = Some(key);
            if key.kind == Kind::Profile {
                if record.data.is_some() {
                    profiles.insert(key.profile);
                }
            } else if !profiles.contains(&key.profile) {
                return Err(invalid());
            }
        }
        Ok(file)
    }
}

// Only a fingerprint for rows already owned by the store. A deleted visit must
// not be recoverable from a sync cache. Only remote tabs and inert home packages
// need a body outside the ordinary tables.
#[derive(Deserialize, Serialize)]
struct Mark {
    key: Key,
    stamp: Stamp,
    hash: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    saved: Option<Body>,
}
#[derive(Deserialize, Serialize)]
struct EngineOverride {
    desired: String,
    fallback: String,
}
#[derive(Deserialize, Serialize)]
struct Ledger {
    device: Uuid,
    clock: u64,
    marks: Vec<Mark>,
    observed: BTreeMap<Uuid, String>,
    engines: BTreeMap<Uuid, EngineOverride>,
    // A newly imported profile needs usable local defaults even if its
    // preferences were not shared. They must not win over an unseen edit.
    initial_preferences: BTreeMap<Uuid, String>,
}

impl Ledger {
    fn fresh() -> Self {
        Self {
            device: Uuid::new_v4(),
            clock: 0,
            marks: Vec::new(),
            observed: BTreeMap::new(),
            engines: BTreeMap::new(),
            initial_preferences: BTreeMap::new(),
        }
    }

    fn tick(&mut self) -> Result<Stamp> {
        self.clock = self
            .clock
            .checked_add(1)
            .filter(|n| *n <= MAX_SAFE_INTEGER)
            .ok_or_else(full)?;
        Ok(Stamp {
            clock: self.clock,
            author: self.device,
        })
    }

    fn library(&self, sections: &Sections) -> Result<Value> {
        let mut groups = Vec::new();
        let mut homes = Vec::new();
        let mut retired = Vec::new();
        for m in &self.marks {
            let profile = m.key.profile;
            if !sections.contains(&m.key.kind) {
                continue;
            }
            match &m.saved {
                Some(Body::Tabs(group)) if m.key.id != self.device => {
                    groups.push(json!({"profileId":profile,"deviceId":m.key.id,
                        "deviceName":group.device_name,"tabs":group.tabs}));
                }
                Some(Body::Home(home)) => {
                    homes.push(
                        json!({"profileId":profile,"name":home.name,"count":home.files.len(),
                        "version":m.hash,"local":self.observed.get(&profile)==m.hash.as_ref()}),
                    );
                }
                _ if m.key.kind == Kind::Profile && m.hash.is_none() => retired.push(profile),
                _ => {}
            }
        }
        Ok(json!({"groups":groups,"homes":homes,"retiredProfiles":retired}))
    }
    fn home(&self, db: &View<'_>, p: &Value, sections: &Sections, stage: bool) -> Result<Value> {
        let id: Uuid = decode(&p["profileId"])?;
        if !sections.contains(&Kind::Home) || db.zone(id)? != Zone::Durable {
            return Err(Fault::denied());
        }
        let key = Key::new(Kind::Home, id, id);
        if !stage {
            let mark = self
                .marks
                .iter()
                .find(|m| m.key == key)
                .ok_or_else(Fault::stale)?;
            if mark.hash.as_deref() != Some(string(&p["version"])?) {
                return Err(Fault::stale());
            }
            if let Some(Body::Home(h)) = &mark.saved {
                return encode(h);
            }
            return Err(Fault::stale());
        }
        ok()
    }
    fn stage(&mut self, p: &Value) -> Result<Value> {
        let id = decode(&p["profileId"])?;
        let key = Key::new(Kind::Home, id, id);
        if self
            .marks
            .iter()
            .any(|m| m.key == Key::profile(id) && m.hash.is_none())
        {
            // Retired profiles remain usable locally. Their files can be
            // observed by the host's directory scan but never republished.
            return if p["publish"] == true || !p["installedVersion"].is_null() {
                Err(Fault::denied())
            } else {
                ok()
            };
        }
        let data = decode::<Option<Home>>(&p["value"])?.map(Body::Home);
        let hash = data.as_ref().map(Body::fingerprint).transpose()?;
        let fingerprint = hash.clone().unwrap_or_default();
        // Installation is a receipt, never a new authoring action. If a
        // newer version arrived during local I/O it must still be offered,
        // and a subsequent directory scan must not publish the older one.
        if !p["installedVersion"].is_null() {
            if hash.as_deref() != Some(string(&p["installedVersion"])?)
                || !matches!(&data, Some(Body::Home(home)) if home.valid())
            {
                return Err(Fault::stale());
            }
            self.observed.insert(id, fingerprint);
            return ok();
        }
        // A pristine installation uses the bundled home. It is not a
        // deletion request for the custom home received on that installation.
        if data.is_none() && !self.observed.contains_key(&id) && p["publish"] != true {
            self.observed.insert(id, fingerprint);
            return ok();
        }
        // Scanning an unchanged local directory must never replace a newer
        // received home while the user is reviewing it.
        if self.observed.get(&id) != Some(&fingerprint) || p["publish"] == true {
            self.observed.insert(id, fingerprint);
            let existing = self.marks.iter().find(|m| m.key == key);
            if existing.and_then(|m| m.hash.as_ref()) != hash.as_ref() {
                let stamp = self.tick()?;
                Record {
                    key,
                    stamp,
                    data: data.clone(),
                }
                .validate()?;
                self.marks.retain(|m| m.key != key);
                self.marks.push(Mark {
                    key,
                    stamp,
                    hash,
                    saved: data,
                });
                self.marks.sort_by_key(|m| m.key);
            }
        }
        ok()
    }
}

impl Context<'_> {
    pub(super) fn sync(&mut self, method: &str, p: &Value) -> Result<Value> {
        #[cfg(not(any(target_os = "ios", target_os = "android")))]
        if method == "sync.key" {
            return pairing::host::create(self.db);
        }
        #[cfg(any(target_os = "ios", target_os = "android"))]
        if matches!(method, "sync.key" | "sync.key.qr") {
            return Err(unknown());
        }
        if method == "sync.key.validate" {
            return pairing::validate(string(&p["code"])?);
        }
        if method == "sync.key.join" {
            return pairing::join(self.db, p);
        }
        let vault = Vault::new(string(&p["key"])?)?;
        if method == "sync.key.qr" || method.starts_with("sync.pair.") {
            return pairing::handle(self.db, &vault, method, p);
        }
        let (channel, peer) =
            if matches!(method, "sync.export" | "sync.import") || p.get("link").is_some() {
                pairing::channel(self.db, &vault, p)?
            } else {
                (None, None)
            };
        let wire = channel.as_ref().unwrap_or(&vault);
        let slot = format!("sync.v1.{}", vault.id);
        let stored = self
            .db
            .setting::<Option<String>>(&slot)?
            .ok_or_else(Fault::denied)?;
        let mut ledger = vault.open::<Ledger>(&slot, &stored)?;
        let original = serde_json::to_vec(&ledger)?;
        let mut sections = decode::<Option<Sections>>(&p["sections"])?.unwrap_or_default();
        sections.insert(Kind::Profile);
        let device = ledger.device;
        let name = wire.filename(device);
        let output = match method {
            "sync.identity" => json!({"deviceId":device,"prefix":wire.prefix(),"fileName":name,
                "fileExchange": self.db.setting::<Option<String>>(&files::slot(&vault))?.is_some()}),
            "sync.library" => ledger.library(&sections)?,
            "sync.home" | "sync.home.stage" => {
                let stage = method == "sync.home.stage";
                let result = ledger.home(self.db, p, &sections, stage)?;
                if stage { ledger.stage(p)? } else { result }
            }
            "sync.import" | "sync.export" => {
                let incoming = if method == "sync.import" {
                    let file = Wire::read(wire, p)?;
                    if file.device != device && peer.is_some_and(|id| id != file.device) {
                        return Err(Fault::denied());
                    }
                    Some(file)
                } else {
                    None
                };
                let device_name = string(&p["deviceName"])?;
                if device_name.trim().is_empty()
                    || device_name.len() > 160
                    || device_name.chars().any(char::is_control)
                {
                    return Err(invalid());
                }
                let mut replica = Replica::project(self.db, &mut ledger, &sections, device_name)?;
                if let Some(file) = incoming {
                    let version = crypto::digest(&serde_json::to_vec(&file)?);
                    replica.merge(self, file)?;
                    replica.finish();
                    json!({"version":version,"changed":self.db.has_changes()})
                } else {
                    let bytes = serde_json::to_vec(&Wire {
                        version: 1,
                        device,
                        records: replica.records()?,
                    })?;
                    replica.finish();
                    json!({"fileName":name,"version":crypto::digest(&bytes),"payload":wire.seal(&name,&bytes)?})
                }
            }
            _ => return Err(unknown()),
        };
        let updated = serde_json::to_vec(&ledger)?;
        if updated != original {
            self.db.set_setting(&slot, &vault.seal(&slot, &updated)?)?;
        }
        Ok(output)
    }
}

struct Replica<'a> {
    ledger: &'a mut Ledger,
    sections: &'a Sections,
    marks: BTreeMap<Key, Mark>,
    rows: BTreeMap<Key, Body>,
    local_only: BTreeSet<Key>,
}
impl Replica<'_> {
    fn retired(&self, id: Uuid) -> bool {
        self.marks
            .get(&Key::profile(id))
            .is_some_and(|m| m.hash.is_none())
    }
    fn finish(self) {
        let active: BTreeSet<Uuid> = self
            .marks
            .values()
            .filter(|m| m.key.kind == Kind::Profile && m.hash.is_some())
            .map(|m| m.key.profile)
            .collect();
        self.ledger.engines.retain(|id, _| active.contains(id));
        self.ledger
            .initial_preferences
            .retain(|id, _| active.contains(id));
        self.ledger.observed.retain(|id, _| active.contains(id));
        self.ledger.marks = self
            .marks
            .into_values()
            .filter(|m| m.key.kind == Kind::Profile || active.contains(&m.key.profile))
            .collect();
    }
}
