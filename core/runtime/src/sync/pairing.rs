//! A PC invitation is a single-use public key. Nothing in the QR can read
//! browsing data. Each phone sends its own independent key, sealed to that
//! invitation. Only the PC's local registry authorizes a channel.
use super::*;
use base64::{Engine as _, engine::general_purpose::URL_SAFE_NO_PAD as B64};
use gargantua_peers::PublicKey;
use zeroize::{Zeroize, Zeroizing};

const LIFE: u64 = 10 * 60;

fn expired() -> Fault {
    Fault::new(
        "InvitationExpired",
        "Request a new registration code from the PC.",
    )
}

fn invalid_code() -> Fault {
    Fault::new("InvalidSyncKey", "Use a Gargantua PC registration code.")
}

fn invitation(code: &str) -> Result<(PublicKey, u64)> {
    let body = code
        .strip_prefix("G2-")
        .filter(|s| s.len() == 54)
        .ok_or_else(invalid_code)?;
    let bytes = B64.decode(body).map_err(|_| invalid_code())?;
    if bytes.len() != 40 || Sha256::digest(&bytes[..36])[..4] != bytes[36..] {
        return Err(invalid_code());
    }
    let public: PublicKey = bytes[..32].try_into().map_err(|_| invalid_code())?;
    let expires = u32::from_be_bytes(bytes[32..36].try_into().map_err(|_| invalid_code())?) as u64;
    let now = now_ms() / 1000;
    if expires <= now {
        return Err(expired());
    }
    if public == [0; 32] || expires > now + LIFE + 120 {
        return Err(invalid_code());
    }
    Ok((public, expires))
}

fn prefix(public: &PublicKey) -> String {
    let id = Sha256::new()
        .chain_update(b"gargantua/invite/v2")
        .chain_update(public)
        .finalize();
    format!(
        "gargantua-{:032x}-",
        u128::from_be_bytes(id[..16].try_into().expect("fixed length digest"))
    )
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Claim {
    // Private to the encrypted claim. Neither the name nor a hardware ID
    // determines whether two enrollments are from the same installation.
    installation: Uuid,
    device: Uuid,
    name: String,
    key: String,
}

impl Drop for Claim {
    fn drop(&mut self) {
        self.key.zeroize();
    }
}

impl Claim {
    fn code(&self) -> String {
        let digest = Sha256::new()
            .chain_update(b"gargantua/confirm/v2")
            .chain_update(self.device.as_bytes())
            .chain_update(self.key.as_bytes())
            .finalize();
        format!(
            "{:016x}",
            u64::from_be_bytes(digest[..8].try_into().expect("fixed length digest"))
        )
    }
}

#[derive(Serialize, Deserialize, Clone)]
#[serde(rename_all = "camelCase")]
struct Post {
    file_name: String,
    payload: String,
}

#[derive(Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
enum Outcome {
    Approved,
    Rejected,
    Revoked,
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Decision {
    device: Uuid,
    pc: Uuid,
    outcome: Outcome,
}

#[derive(Serialize, Deserialize)]
struct Client {
    device: Uuid,
    code: String,
    expires: u64,
    post: Post,
    decision: Option<Decision>,
}

fn load<T: DeserializeOwned>(db: &View<'_>, vault: &Vault) -> Result<Option<T>> {
    let slot = format!("sync.pair.v2.{}", vault.id);
    db.setting::<Option<String>>(&slot)?
        .map(|sealed| vault.open(&slot, &sealed))
        .transpose()
}

fn save(db: &View<'_>, vault: &Vault, state: &impl Serialize) -> Result<()> {
    let slot = format!("sync.pair.v2.{}", vault.id);
    let clear = Zeroizing::new(serde_json::to_vec(state)?);
    db.set_setting(&slot, &vault.seal(&slot, &clear)?)
}

fn client(db: &View<'_>, vault: &Vault) -> Result<Client> {
    load(db, vault)?.ok_or_else(Fault::denied)
}

fn store_ledger(db: &View<'_>, vault: &Vault, ledger: &Ledger) -> Result<()> {
    let label = format!("sync.v1.{}", vault.id);
    db.set_setting(&label, &vault.seal(&label, &serde_json::to_vec(ledger)?)?)
}

pub(super) fn join(db: &View<'_>, p: &Value) -> Result<Value> {
    let (public, expires) = invitation(string(&p["code"])?)?;
    let name = string(&p["deviceName"])?;
    if !files::valid_name(name) {
        return Err(invalid_code());
    }
    let ledger = Ledger::fresh();
    let device = ledger.device;
    const INSTALLATION: &str = "sync.installation.v2";
    let installation = match db.setting::<Option<Uuid>>(INSTALLATION)? {
        Some(id) => id,
        None => {
            let id = Uuid::new_v4();
            db.set_setting(INSTALLATION, &id)?;
            id
        }
    };
    let claim = Claim {
        installation,
        device,
        name: name.to_owned(),
        key: Vault::fresh("M2-")?,
    };
    let vault = Vault::new(&claim.key)?;
    let bytes = {
        let clear = Zeroizing::new(serde_json::to_vec(&claim)?);
        gargantua_peers::seal_registration(&public, &clear)?
    };
    let post = Post {
        file_name: format!("{}{device}.gfd", prefix(&public)),
        payload: format!("GPR2.{}", B64.encode(bytes)),
    };
    let state = Client {
        device,
        code: claim.code(),
        expires,
        post,
        decision: None,
    };
    save(db, &vault, &state)?;
    store_ledger(db, &vault, &ledger)?;
    Ok(json!({"key":claim.key, "code":state.code}))
}

pub(super) fn validate(code: &str) -> Result<Value> {
    invitation(code)?;
    ok()
}

fn client_status(state: &Client) -> Value {
    let status = match state.decision.as_ref().map(|decision| decision.outcome) {
        Some(Outcome::Approved) => "approved",
        Some(Outcome::Rejected) => "rejected",
        Some(Outcome::Revoked) => "revoked",
        None if state.expires <= now_ms() / 1000 => "expired",
        None => "pending",
    };
    json!({"devices":[],"posts":[],"client":{
        "code":state.code, "status":status, "request":state.post
    }})
}

pub(super) fn handle(db: &View<'_>, vault: &Vault, method: &str, p: &Value) -> Result<Value> {
    if vault.client {
        let mut state = client(db, vault)?;
        match method {
            "sync.pair.status" => (),
            "sync.pair.check" => {
                if p["fileName"] != state.post.file_name {
                    return Err(invalid());
                }
                let decision: Decision =
                    vault.open_limited(&state.post.file_name, string(&p["payload"])?, 4096)?;
                if decision.device != state.device
                    || decision.pc.is_nil()
                    || decision.pc == state.device
                    || state
                        .decision
                        .as_ref()
                        .is_some_and(|old| old.pc != decision.pc)
                {
                    return Err(invalid());
                }
                // A withdrawal may arrive before the original approval. Neither
                // rejection nor withdrawal may be undone by a stale provider.
                if state.decision.is_none()
                    || (state
                        .decision
                        .as_ref()
                        .is_some_and(|old| old.outcome == Outcome::Approved)
                        && decision.outcome == Outcome::Revoked)
                {
                    state.decision = Some(decision);
                    save(db, vault, &state)?;
                }
            }
            _ => return Err(unknown()),
        }
        return Ok(client_status(&state));
    }
    #[cfg(not(any(target_os = "ios", target_os = "android")))]
    {
        host::handle(db, vault, method, p)
    }
    #[cfg(any(target_os = "ios", target_os = "android"))]
    {
        Err(unknown())
    }
}

/// Always re-read local authority at the point of use, including if the
/// native UI cached an old plan. The PC storage key is never a transport key.
pub(super) fn channel(
    db: &View<'_>,
    root: &Vault,
    p: &Value,
) -> Result<(Option<Vault>, Option<Uuid>)> {
    if root.client {
        let state = client(db, root)?;
        let decision = state.decision.ok_or_else(Fault::denied)?;
        if decision.outcome != Outcome::Approved || p.get("link").is_some() {
            return Err(Fault::denied());
        }
        return Ok((None, Some(decision.pc)));
    }
    #[cfg(not(any(target_os = "ios", target_os = "android")))]
    {
        host::channel(db, root, p)
    }
    #[cfg(any(target_os = "ios", target_os = "android"))]
    {
        Err(Fault::denied())
    }
}

#[cfg(not(any(target_os = "ios", target_os = "android")))]
pub(super) mod host;
