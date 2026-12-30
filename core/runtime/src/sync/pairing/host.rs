use super::*;
use gargantua_peers::Identity;

const MAX_LINKS: usize = 32;

#[derive(Default, Serialize, Deserialize)]
struct Registry {
    invitation: Option<Invitation>,
    links: BTreeMap<Uuid, Link>,
    // Already encrypted revocations. No retired device keys are retained.
    retired: Vec<Post>,
}

#[derive(Serialize, Deserialize)]
struct Invitation {
    identity: Identity,
    expires: u64,
    pending: Option<Claim>,
}

#[derive(Serialize, Deserialize)]
struct Link {
    claim: Claim,
    approval: Post,
}

/// P2 credentials stay on the issuing PC. The registry starts empty:
/// even the first export requires an approved device.
pub(in crate::sync) fn create(db: &View<'_>) -> Result<Value> {
    let key = Zeroizing::new(Vault::fresh("P2-")?);
    let vault = Vault::new(&key)?;
    save(db, &vault, &Registry::default())?;
    store_ledger(db, &vault, &Ledger::fresh())?;
    Ok(json!({"key":key.as_str()}))
}

fn pc_id(db: &View<'_>, vault: &Vault) -> Result<Uuid> {
    let slot = format!("sync.v1.{}", vault.id);
    let data = db
        .setting::<Option<String>>(&slot)?
        .ok_or_else(Fault::stale)?;
    Ok(vault.open::<Ledger>(&slot, &data)?.device)
}

impl Claim {
    fn summary(&self) -> Value {
        json!({"id":self.device,"name":self.name,"code":self.code()})
    }
    fn decision(&self, file_name: String, pc: Uuid, outcome: Outcome) -> Result<Post> {
        let vault = Vault::new(&self.key)?;
        let body = Decision {
            device: self.device,
            pc,
            outcome,
        };
        let payload = vault.seal(&file_name, &serde_json::to_vec(&body)?)?;
        Ok(Post { file_name, payload })
    }
}

impl Invitation {
    fn code(&self) -> String {
        let mut body = self.identity.public.to_vec();
        body.extend_from_slice(&(self.expires as u32).to_be_bytes());
        body.extend_from_slice(&Sha256::digest(&body)[..4]);
        format!("G2-{}", B64.encode(body))
    }
    fn name(&self, device: Uuid) -> String {
        format!("{}{device}.gfd", prefix(&self.identity.public))
    }
}

impl Registry {
    fn read(db: &View<'_>, vault: &Vault) -> Result<Self> {
        if vault.client {
            return Err(Fault::denied());
        }
        let mut registry: Self = load(db, vault)?.ok_or_else(Fault::denied)?;
        if registry
            .invitation
            .as_ref()
            .is_some_and(|i| i.expires <= now_ms() / 1000)
        {
            registry.invitation = None;
            save(db, vault, &registry)?;
        }
        Ok(registry)
    }
    fn retire(&mut self, post: Post) {
        self.retired.push(post);
        // Old notices are informational only. Authority is local.
        if self.retired.len() > 128 {
            self.retired.remove(0);
        }
    }

    fn previous(&self, claim: &Claim) -> Option<Uuid> {
        self.links
            .iter()
            .find_map(|(id, link)| (link.claim.installation == claim.installation).then_some(*id))
    }

    fn status(&self) -> Value {
        let pending = self.invitation.as_ref().and_then(|i| i.pending.as_ref());
        let listening = self.invitation.as_ref().filter(|i| i.pending.is_none());
        let posts: Vec<_> = self
            .links
            .values()
            .map(|link| &link.approval)
            .chain(&self.retired)
            .collect();
        let pending = pending.map(|claim| {
            let mut summary = claim.summary();
            summary["replacing"] = json!(self.previous(claim));
            summary
        });
        json!({"pending":pending,
            "prefix":listening.map(|i|prefix(&i.identity.public)),
            "expires":self.invitation.as_ref().map(|i|i.expires),
            "devices":self.links.values().map(|link|link.claim.summary()).collect::<Vec<_>>(),
            "posts":posts})
    }
    fn receive(&mut self, p: &Value, pc: Uuid) -> Result<()> {
        let invite = self.invitation.as_mut().ok_or_else(expired)?;
        if invite.pending.is_some() {
            return Err(Fault::denied());
        }
        let data = string(&p["payload"])?
            .strip_prefix("GPR2.")
            .filter(|s| s.len() <= 3000)
            .ok_or_else(invalid)?;
        let message = B64.decode(data).map_err(|_| invalid())?;
        let clear = invite.identity.open_registration(&message)?;
        let claim: Claim = serde_json::from_slice(&clear).map_err(|_| invalid())?;
        if claim.installation.is_nil()
            || claim.device.is_nil()
            || claim.device == pc
            || p["fileName"] != invite.name(claim.device)
            || !files::valid_name(&claim.name)
            || self.links.contains_key(&claim.device)
            || !claim.key.starts_with("M2-")
            || claim.key.len() != 51
            || !Vault::new(&claim.key)?.client
            || self.links.values().any(|v| v.claim.key == claim.key)
        {
            return Err(invalid());
        }
        invite.pending = Some(claim);
        Ok(())
    }
}

pub(super) fn handle(db: &View<'_>, vault: &Vault, method: &str, p: &Value) -> Result<Value> {
    let mut registry = Registry::read(db, vault)?;
    match method {
        "sync.pair.status" => return Ok(registry.status()),
        "sync.key.qr" => {
            if registry.links.len() >= MAX_LINKS {
                return Err(full());
            }
            if registry
                .invitation
                .as_ref()
                .is_some_and(|i| i.pending.is_some())
            {
                return Err(Fault::new(
                    "PairPending",
                    "Review the pending device before inviting another.",
                ));
            }
            // Redisplaying the same outstanding code does not create a second slot.
            if registry.invitation.is_none() {
                registry.invitation = Some(Invitation {
                    identity: Identity::new()?,
                    expires: now_ms() / 1000 + LIFE,
                    pending: None,
                });
                save(db, vault, &registry)?;
            }
            let invite = registry.invitation.as_ref().ok_or_else(expired)?;
            let mut result = crypto::key_qr(&invite.code())?;
            result["expires"] = json!(invite.expires);
            return Ok(result);
        }
        "sync.pair.receive" => registry.receive(p, pc_id(db, vault)?)?,
        "sync.pair.cancel" => {
            let invite = registry.invitation.take().ok_or_else(expired)?;
            if let Some(pending) = &invite.pending {
                if p["code"] != pending.code() {
                    return Err(Fault::stale());
                }
                registry.retire(pending.decision(
                    invite.name(pending.device),
                    pc_id(db, vault)?,
                    Outcome::Rejected,
                )?);
            } else if p["prefix"] != prefix(&invite.identity.public) {
                return Err(Fault::stale());
            }
        }
        _ => return Err(unknown()),
    }
    save(db, vault, &registry)?;
    Ok(registry.status())
}

/// Caller updates the grant registry in the very same local transaction.
pub(in crate::sync) fn change(
    db: &View<'_>,
    vault: &Vault,
    method: &str,
    p: &Value,
) -> Result<(Value, Option<Uuid>)> {
    let mut registry = Registry::read(db, vault)?;
    let pc = pc_id(db, vault)?;
    let removed = match method {
        "sync.pair.approve" => {
            let mut invite = registry.invitation.take().ok_or_else(expired)?;
            let claim = invite.pending.take().ok_or_else(Fault::stale)?;
            if p["code"] != claim.code() || p["device"] != json!(claim.device) {
                return Err(Fault::stale());
            }
            let previous = registry.previous(&claim);
            if p["replacing"] != json!(previous) {
                return Err(Fault::stale());
            }
            if let Some(id) = previous {
                let old = registry.links.remove(&id).ok_or_else(Fault::stale)?;
                registry.retire(old.claim.decision(
                    old.approval.file_name,
                    pc,
                    Outcome::Revoked,
                )?);
            }
            let approval = claim.decision(invite.name(claim.device), pc, Outcome::Approved)?;
            registry
                .links
                .insert(claim.device, Link { claim, approval });
            previous
        }
        "sync.pair.revoke" => {
            let device = decode(&p["device"])?;
            let link = registry.links.remove(&device).ok_or_else(Fault::stale)?;
            if p["code"] != link.claim.code() {
                return Err(Fault::stale());
            }
            registry.retire(
                link.claim
                    .decision(link.approval.file_name, pc, Outcome::Revoked)?,
            );
            Some(device)
        }
        _ => return Err(unknown()),
    };
    save(db, vault, &registry)?;
    Ok((registry.status(), removed))
}

pub(super) fn channel(
    db: &View<'_>,
    vault: &Vault,
    p: &Value,
) -> Result<(Option<Vault>, Option<Uuid>)> {
    let registry: Registry = load(db, vault)?.ok_or_else(Fault::denied)?;
    let device: Uuid = decode(&p["link"]).map_err(|_| Fault::denied())?;
    let link = registry.links.get(&device).ok_or_else(Fault::denied)?;
    Ok((Some(Vault::new(&link.claim.key)?), Some(device)))
}
