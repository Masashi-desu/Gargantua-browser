//! Encrypted, optional per-device announcements. The shared replica contains
//! no file grants, paths or private keys. Only a host action can grant access.
use super::*;
use gargantua_peers::{Identity, PublicKey, Route, Session, fingerprint};

#[cfg(not(any(target_os = "android", target_os = "ios")))]
use gargantua_peers::Permission;

// A separate, local-only row permits emergency revocation without a keyring
// or network. No cloud payload is ever deserialized as a grant.
#[cfg(not(any(target_os = "android", target_os = "ios")))]
// Trust for a single harness must not silently expand to additional providers.
const TRUST: &str = "sync.external.trust.v3";

const MAX_CARDS: usize = 64;
const CARD_SIZE: usize = 16 * 1024;

pub(super) fn slot(vault: &Vault) -> String {
    format!("sync.files.v1.{}", vault.id)
}

fn filename(vault: &Vault, device: Uuid) -> String {
    format!("{}{device}.gfd", vault.prefix())
}

#[derive(Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct Card {
    version: u8,
    device: Uuid,
    revision: u64,
    public: PublicKey,
    enabled: bool,
    name: String,
    desktop: bool,
    routes: Vec<Route>,
}

impl Card {
    fn open(vault: &Vault, value: &Value) -> Result<Self> {
        let name = string(&value["fileName"])?;
        let payload = string(&value["payload"])?;
        if !name.starts_with(&vault.prefix())
            || !name.ends_with(".gfd")
            || payload.len() > CARD_SIZE
        {
            return Err(invalid());
        }
        let card: Self = vault.open_limited(name, payload, CARD_SIZE)?;
        if card.version != 1
            || card.device.is_nil()
            || filename(vault, card.device) != name
            || card.revision == 0
            || card.revision > MAX_SAFE_INTEGER
            || card.public == [0; 32]
            || !valid_name(&card.name)
            || card.routes.len() > 12
            || !card.routes.iter().all(Route::permitted)
            || ((!card.enabled || !card.desktop) && !card.routes.is_empty())
        {
            return Err(invalid());
        }
        Ok(card)
    }

    fn expose(&self) -> Value {
        json!({"id":fingerprint(&self.public), "name":self.name,
            "desktop":self.desktop,"routes":self.routes})
    }
}

pub(super) fn valid_name(s: &str) -> bool {
    s.len() <= 160 && gargantua_peers::displayable(s)
}

// Never serialize this type to a transport. Only the Card above is portable.
#[derive(Serialize, Deserialize)]
struct Registration {
    identity: Identity,
    own: Card,
    peers: BTreeMap<Uuid, Card>,
}

impl Registration {
    fn new(device: Uuid, client: bool) -> Result<Self> {
        let identity = Identity::new()?;
        let own = Card {
            version: 1,
            device,
            revision: 1,
            public: identity.public,
            enabled: false,
            desktop: !client && cfg!(not(any(target_os = "ios", target_os = "android"))),
            name: "Gargantua".into(),
            routes: vec![],
        };
        Ok(Self {
            identity,
            own,
            peers: BTreeMap::new(),
        })
    }

    fn peer(&self, p: &Value) -> Result<&Card> {
        let code = string(&p["peer"])?;
        let mut matching = self
            .peers
            .values()
            .filter(|c| c.enabled && fingerprint(&c.public) == code);
        let peer = matching.next().ok_or_else(Fault::denied)?;
        if matching.next().is_some() {
            return Err(Fault::denied());
        }
        Ok(peer)
    }

    fn update(&mut self, enabled: bool, p: &Value, session: &Session) -> Result<bool> {
        let name = if enabled {
            string(&p["deviceName"])?
        } else {
            "Gargantua"
        };
        if !valid_name(name) {
            return Err(invalid());
        }
        let routes = session.routes();
        if self.own.enabled == enabled && self.own.name == name && self.own.routes == routes {
            return Ok(false);
        }
        self.own.enabled = enabled;
        self.own.name = name.to_owned();
        self.own.routes = routes;
        self.own.revision = self
            .own
            .revision
            .checked_add(1)
            .filter(|n| *n <= MAX_SAFE_INTEGER)
            .ok_or_else(full)?;
        Ok(true)
    }

    fn exchange(
        &mut self,
        vault: &Vault,
        linked: Option<Uuid>,
        p: &Value,
        session: &mut Session,
    ) -> Result<(Value, bool)> {
        let files = p["files"].as_array().ok_or_else(invalid)?;
        if files.len() > MAX_CARDS {
            return Err(full());
        }
        let mut changed = false;
        let mut existing = None;
        for item in files {
            let card = Card::open(vault, item)?;
            if card.device == self.own.device {
                if existing.is_some() || card.public != self.own.public {
                    return Err(invalid());
                }
                existing = Some(card);
            } else if self.own.enabled {
                if linked.is_some_and(|id| id != card.device || card.desktop == self.own.desktop) {
                    return Err(Fault::denied());
                }
                if card.public == self.own.public {
                    return Err(invalid());
                }
                if let Some(previous) = self.peers.get(&card.device) {
                    // The same sync identity cannot silently substitute a new key.
                    if previous.public != card.public
                        || (previous.revision == card.revision && *previous != card)
                    {
                        return Err(invalid());
                    }
                    if previous.revision >= card.revision {
                        continue;
                    }
                } else if self.peers.len() >= MAX_CARDS - 1 {
                    return Err(full());
                }
                if self
                    .peers
                    .values()
                    .any(|other| other.device != card.device && other.public == card.public)
                {
                    return Err(invalid());
                }
                self.peers.insert(card.device, card);
                changed = true;
            }
        }
        #[cfg(not(any(target_os = "android", target_os = "ios")))]
        session.refresh(
            &self.identity,
            &self
                .peers
                .values()
                .filter(|c| c.enabled)
                .map(|c| c.public)
                .collect::<Vec<_>>(),
        );
        changed |= self.update(self.own.enabled, p, session)?;
        if existing
            .as_ref()
            .is_some_and(|c| c.revision >= self.own.revision && *c != self.own)
        {
            return Err(invalid());
        }
        let name = filename(vault, self.own.device);
        let bytes = serde_json::to_vec(&self.own)?;
        let payload = if existing.as_ref() != Some(&self.own) {
            Some(vault.seal(&name, &bytes)?)
        } else {
            None
        };
        Ok((
            json!({"fileName": name, "version": crypto::digest(&bytes), "payload": payload}),
            changed,
        ))
    }
}

#[derive(Default)]
pub(crate) struct FileSharing {
    group: Option<String>,
    pub(crate) session: Session,
    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    trusted: BTreeMap<Uuid, PublicKey>,
}

fn disabled() -> Value {
    json!({"enabled":false, "code":"", "peers":[], "grants":[], "routes":[]})
}

impl FileSharing {
    fn fresh(&self) -> Self {
        Self {
            session: self.session.fresh(),
            ..Self::default()
        }
    }

    /// Revocation commits deletion of the sync credential, peer card and
    /// persistent grants together. The live host is updated before returning.
    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    pub(crate) fn change_link(
        &mut self,
        store: &mut Store,
        method: &str,
        p: &Value,
    ) -> Result<Value> {
        let vault = Vault::new(string(&p["key"])?)?;
        let label = slot(&vault);
        let (result, removed) = store.transact(|db| {
            let (result, replaced) = pairing::host::change(db, &vault, method, p)?;
            let Some(id) = replaced else {
                return Ok((result, None));
            };
            let Some(sealed) = db.setting::<Option<String>>(&label)? else {
                return Ok((result, None));
            };
            let mut reg: Registration = vault.open(&label, &sealed)?;
            let Some(card) = reg.peers.remove(&id) else {
                return Ok((result, None));
            };
            db.set_setting(&label, &vault.seal(&label, &serde_json::to_vec(&reg)?)?)?;
            if let Some((group, sealed)) = db.setting::<Option<(String, String)>>(TRUST)?
                && group == vault.id
            {
                let mut trusted: BTreeMap<Uuid, PublicKey> = vault.open(TRUST, &sealed)?;
                trusted.retain(|_, key| *key != card.public);
                let next = if trusted.is_empty() {
                    None
                } else {
                    Some((group, vault.seal(TRUST, &serde_json::to_vec(&trusted)?)?))
                };
                db.set_setting(TRUST, &next)?;
            }
            Ok((result, Some((reg.identity, card.public))))
        })?;
        if self.group.as_ref() == Some(&vault.id)
            && let Some((identity, public)) = removed
        {
            self.trusted.retain(|_, key| *key != public);
            self.session.forget(&identity, public);
        }
        Ok(result)
    }

    fn state(&self, registration: &Registration) -> Value {
        if !registration.own.enabled {
            return disabled();
        }
        let peers: Vec<_> = registration
            .peers
            .values()
            .filter(|c| c.enabled)
            .map(Card::expose)
            .collect();
        json!({"enabled":true,"code":fingerprint(&registration.identity.public),
            "peers":peers, "grants":self.session.grants(), "routes":self.session.routes()})
    }

    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    fn resume(&mut self, store: &mut Store, reg: &Registration, vault: &Vault) -> Result<()> {
        if !reg.own.enabled {
            return Ok(());
        }
        let stored: Option<(String, String)> = store.transact(|db| db.setting(TRUST))?;
        let Some((group, sealed)) = stored else {
            return Ok(());
        };
        if group != vault.id {
            return Ok(());
        }
        let saved: BTreeMap<Uuid, PublicKey> = vault.open(TRUST, &sealed)?;
        for (id, public) in saved {
            if !reg.peers.values().any(|p| p.enabled && p.public == public) {
                continue;
            }
            self.session
                .grant(&reg.identity, public, None, Permission::Trusted(id))?;
            self.trusted.insert(id, public);
        }
        Ok(())
    }

    pub(crate) fn request(&mut self, store: &mut Store, method: &str, p: &Value) -> Result<Value> {
        match method {
            "sync.files.reset" | "sync.files.pause" => {
                *self = self.fresh();
                #[cfg(not(any(target_os = "android", target_os = "ios")))]
                if method == "sync.files.reset" {
                    store.transact(|db| db.set_setting(TRUST, &Value::Null))?;
                }
                return ok();
            }
            "sync.files.poll" => {
                return Ok(json!({"result":self.session.poll(decode(&p["ticket"])?)?}));
            }
            "sync.files.cancel" => {
                self.session.cancel(decode(&p["ticket"])?);
                return ok();
            }
            _ => {}
        }
        let vault = Vault::new(string(&p["key"])?)?;
        if vault.client && matches!(method, "sync.files.grant" | "sync.files.trust") {
            return Err(Fault::denied());
        }
        let (channel, linked) =
            if method == "sync.files.exchange" || (vault.client && method == "sync.files.start") {
                store.transact(|db| pairing::channel(db, &vault, p))?
            } else {
                (None, None)
            };
        let label = slot(&vault);
        let existing = store.transact(|db| db.setting::<Option<String>>(&label))?;
        let mut registration = match existing {
            Some(data) => vault.open::<Registration>(&label, &data)?,
            None if method == "sync.files.state" => return Ok(disabled()),
            None if method == "sync.files.configure" && p["enabled"] == true => {
                let ledger_slot = format!("sync.v1.{}", vault.id);
                let ledger = store
                    .transact(|db| db.setting::<Option<String>>(&ledger_slot))?
                    .ok_or_else(Fault::stale)?;
                Registration::new(
                    vault.open::<Ledger>(&ledger_slot, &ledger)?.device,
                    vault.client,
                )?
            }
            None => return Err(Fault::denied()),
        };
        // Disabling must work even if a saved grant can no longer be opened.
        // In particular, never start a listener just to turn it off.
        let disabling = method == "sync.files.configure" && p["enabled"] == false;
        if disabling || self.group.as_ref() != Some(&vault.id) {
            let mut next = self.fresh();
            #[cfg(not(any(target_os = "android", target_os = "ios")))]
            if !disabling {
                next.resume(store, &registration, &vault)?;
            }
            next.group = Some(vault.id.clone());
            *self = next;
        }
        #[cfg(not(any(target_os = "android", target_os = "ios")))]
        let previous = self.trusted.clone();
        let (value, changed) = match method {
            "sync.files.state" => return Ok(self.state(&registration)),
            "sync.files.configure" => {
                let enabled: bool = decode(&p["enabled"])?;
                if !enabled {
                    registration.peers.clear();
                }
                registration.update(enabled, p, &self.session)?;
                (self.state(&registration), true)
            }
            "sync.files.exchange" => registration.exchange(
                channel.as_ref().unwrap_or(&vault),
                linked,
                p,
                &mut self.session,
            )?,
            _ if !registration.own.enabled => return Err(Fault::denied()),
            #[cfg(not(any(target_os = "android", target_os = "ios")))]
            "sync.files.grant" => {
                let peer = registration.peer(p)?;
                let access = match p.get("writable") {
                    None | Some(Value::Bool(false)) => Permission::Read,
                    Some(Value::Bool(true)) => Permission::ReadWrite,
                    _ => return Err(invalid()),
                };
                let path = match (p.get("home"), p.get("path")) {
                    (Some(Value::Bool(true)), None) => None,
                    (None | Some(Value::Bool(false)), Some(path)) => Some(Path::new(string(path)?)),
                    _ => {
                        return Err(Fault::invalid(
                            "Select a folder or explicitly confirm home.",
                        ));
                    }
                };
                self.session
                    .grant(&registration.identity, peer.public, path, access)?;
                return Ok(self.state(&registration));
            }
            #[cfg(not(any(target_os = "android", target_os = "ios")))]
            "sync.files.trust" => {
                let public = registration.peer(p)?.public;
                if p.get("path").is_some()
                    || p["home"] != true
                    || p["writable"] != true
                    || p["external"] != true
                {
                    return Err(Fault::denied());
                }
                let id = self
                    .trusted
                    .iter()
                    .find_map(|(id, key)| (*key == public).then_some(*id))
                    .unwrap_or_else(Uuid::new_v4);
                self.session.grant(
                    &registration.identity,
                    public,
                    None,
                    Permission::Trusted(id),
                )?;
                self.trusted.insert(id, public);
                (self.state(&registration), false)
            }
            #[cfg(not(any(target_os = "android", target_os = "ios")))]
            "sync.files.forget" => {
                let public = registration.peer(p)?.public;
                self.session.forget(&registration.identity, public);
                self.trusted.retain(|_, key| *key != public);
                (self.state(&registration), false)
            }
            #[cfg(not(any(target_os = "android", target_os = "ios")))]
            "sync.files.revoke" => {
                let id = decode(&p["id"])?;
                self.session.revoke(&registration.identity, id);
                self.trusted.remove(&id);
                (self.state(&registration), false)
            }
            "sync.files.start" => {
                let peer = registration.peer(p)?;
                if !peer.desktop || peer.routes.is_empty() {
                    return Err(Fault::new("PeerOffline", "The computer is not sharing."));
                }
                let ticket = self.session.start(
                    &registration.identity,
                    peer.public,
                    peer.routes.clone(),
                    decode(&p["query"])?,
                )?;
                return Ok(json!({"ticket":ticket}));
            }
            _ => return Err(unknown()),
        };
        #[cfg(not(any(target_os = "android", target_os = "ios")))]
        let trust_update = {
            self.trusted.retain(|_, key| {
                registration.own.enabled
                    && registration
                        .peers
                        .values()
                        .any(|c| c.enabled && c.public == *key)
            });
            disabling || previous != self.trusted
        };
        #[cfg(any(target_os = "android", target_os = "ios"))]
        let trust_update = false;
        if changed || trust_update {
            let mut save = || -> Result<()> {
                let sealed = if changed {
                    Some(vault.seal(&label, &serde_json::to_vec(&registration)?)?)
                } else {
                    None
                };
                #[cfg(not(any(target_os = "android", target_os = "ios")))]
                let trust = if trust_update && !self.trusted.is_empty() {
                    Some((
                        &vault.id,
                        vault.seal(TRUST, &serde_json::to_vec(&self.trusted)?)?,
                    ))
                } else {
                    None
                };
                store.transact(|db| {
                    if let Some(sealed) = sealed {
                        db.set_setting(&label, &sealed)?;
                    }
                    #[cfg(not(any(target_os = "android", target_os = "ios")))]
                    if trust_update {
                        db.set_setting(TRUST, &trust)?;
                    }
                    Ok(())
                })
            };
            if let Err(e) = save() {
                *self = self.fresh();
                return Err(e);
            }
        }
        Ok(value)
    }
}
