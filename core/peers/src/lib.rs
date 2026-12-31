//! Typed file and harness requests for registered devices. Peers cannot send
//! browser RPC, absolute paths, arbitrary provider RPC, or process arguments.
#![forbid(unsafe_code)]

pub mod harness;
#[cfg(not(any(target_os = "android", target_os = "ios")))]
mod host;
mod wire;

use gargantua_contracts::{Fault, Result};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::{
    collections::BTreeMap,
    net::IpAddr,
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
        mpsc,
    },
    time::{Duration, Instant},
};
use uuid::Uuid;
use zeroize::{Zeroize, ZeroizeOnDrop};

pub type PublicKey = [u8; 32];
const PORT: u16 = 54182;
const BLOCK: usize = 1024 * 1024;
const PAGE: usize = 256;
const ROUTES: usize = 12;

#[derive(Serialize, Deserialize, Zeroize, ZeroizeOnDrop)]
pub struct Identity {
    private: [u8; 32],
    pub public: PublicKey,
}

impl Identity {
    pub fn new() -> Result<Self> {
        wire::identity().map_err(|_| Fault::unavailable())
    }

    /// The invitation's short-lived private key never leaves the PC.
    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    pub fn open_registration(&self, message: &[u8]) -> Result<zeroize::Zeroizing<Vec<u8>>> {
        let mut noise = registration()?
            .local_private_key(&self.private)
            .and_then(snow::Builder::build_responder)
            .map_err(|_| Fault::denied())?;
        if message.len() > 2048 {
            return Err(Fault::denied());
        }
        let mut clear = zeroize::Zeroizing::new(vec![0; 2048]);
        let count = noise
            .read_message(message, &mut clear)
            .map_err(|_| Fault::denied())?;
        clear.truncate(count);
        Ok(clear)
    }
}

/// A standard one-way Noise N message protects the mobile's fresh sync
/// credential. Anyone with the QR can request enrollment, so the host must
/// separately verify the displayed fingerprint before authorizing anything.
fn registration() -> Result<snow::Builder<'static>> {
    let suite = "Noise_N_25519_ChaChaPoly_BLAKE2s"
        .parse()
        .map_err(|_| Fault::unavailable())?;
    snow::Builder::new(suite)
        .prologue(b"gargantua/sync/register/v2")
        .map_err(|_| Fault::unavailable())
}

pub fn seal_registration(pc: &PublicKey, clear: &[u8]) -> Result<Vec<u8>> {
    let mut noise = registration()?
        .remote_public_key(pc)
        .and_then(snow::Builder::build_initiator)
        .map_err(|_| Fault::denied())?;
    let mut message = vec![0; 2048];
    let count = noise
        .write_message(clear, &mut message)
        .map_err(|_| Fault::denied())?;
    message.truncate(count);
    Ok(message)
}

pub fn fingerprint(key: &PublicKey) -> String {
    let bytes = Sha256::digest(key);
    let mut short = [0; 8];
    short.copy_from_slice(&bytes[..8]);
    format!("{:016x}", u64::from_be_bytes(short))
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Network {
    Lan,
    Vpn,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Route {
    pub address: IpAddr,
    pub network: Network,
}

impl Route {
    pub fn permitted(&self) -> bool {
        match self.address {
            IpAddr::V4(ip) => ip.is_private() || Self::carrier(ip.octets()),
            IpAddr::V6(ip) => ip.is_unique_local(),
        }
    }

    fn carrier(bytes: [u8; 4]) -> bool {
        bytes[0] == 100 && (64..=127).contains(&bytes[1])
    }
}

/// Only this typed request can cross the device connection. A missing share
/// means the virtual root containing the folders granted to the caller.
#[derive(Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields, default)]
pub struct Query {
    pub share: Option<Uuid>,
    pub parts: Vec<String>,
    pub offset: u64,
    pub version: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub write: Option<WriteRequest>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub harness: Option<harness::Request>,
}

/// A second location is always relative to a grant on the same peer.
/// The final component is the intended new name, even for a directory.
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Destination {
    pub share: Uuid,
    pub parts: Vec<String>,
}

/// Each write is authorized on the host. Only an upload can replace an
/// existing file. Every operation on an existing item requires its version.
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "camelCase", deny_unknown_fields)]
pub enum WriteRequest {
    CreateFolder,
    Upload {
        transfer: Uuid,
        data: String,
        last: bool,
    },
    Abort {
        transfer: Uuid,
    },
    Rename {
        transfer: Uuid,
        name: String,
    },
    Move {
        transfer: Uuid,
        destination: Destination,
    },
    Copy {
        transfer: Uuid,
        destination: Destination,
    },
    Trash {
        transfer: Uuid,
    },
}

impl WriteRequest {
    fn operation(&self) -> Option<Uuid> {
        match self {
            Self::Rename { transfer, .. }
            | Self::Move { transfer, .. }
            | Self::Copy { transfer, .. }
            | Self::Trash { transfer } => Some(*transfer),
            _ => None,
        }
    }

    fn destination(&self) -> Option<&Destination> {
        match self {
            Self::Move { destination, .. } | Self::Copy { destination, .. } => Some(destination),
            _ => None,
        }
    }
}

fn is_false(value: &bool) -> bool {
    !*value
}

/// Names from a paired device are shown next to trusted permission prompts.
/// Do not allow control characters to reorder or split their labels.
pub fn displayable(name: &str) -> bool {
    !name.trim().is_empty() && !name.chars().any(|c| {
        c.is_control() || matches!(c, '\u{061c}' | '\u{200e}' | '\u{200f}' | '\u{2028}'..='\u{202e}' | '\u{2066}'..='\u{2069}')
    })
}

fn name_allowed(name: &str) -> bool {
    let lower = name.to_lowercase();
    !matches!(
        lower.as_str(),
        "appdata"
            | "library"
            | "gargantua-v2"
            | "gargantua"
            | "id_rsa"
            | "id_dsa"
            | "id_ed25519"
            | "id_ecdsa"
            | "credentials"
            | "credentials.json"
            | "login data"
            | "cookies"
            | "keychains"
            | "ntuser.dat"
    ) && ![
        ".key",
        ".pem",
        ".pfx",
        ".p12",
        ".kdbx",
        ".keychain-db",
        ".keychain",
        ".gcs",
        ".gfd",
    ]
    .iter()
    .any(|ext| lower.ends_with(ext))
        && name.len() <= 768
        && !name.starts_with('.')
        && !name.ends_with(['.', ' '])
        && !name.contains(['/', '\\', ':'])
        && displayable(name)
}

fn valid_parts(parts: &[String]) -> bool {
    parts.len() <= 128
        && parts.iter().all(|s| name_allowed(s))
        && parts.iter().map(String::len).sum::<usize>() <= 8192
}

impl Query {
    fn valid(&self) -> bool {
        if let Some(request) = &self.harness {
            return self.write.is_none()
                && self.share.is_none()
                && self.version.is_none()
                && self.parts.is_empty()
                && self.offset == 0
                && request.valid();
        }
        valid_parts(&self.parts)
            && self.version.as_ref().is_none_or(|s| s.len() <= 128)
            && (self.share.is_some()
                || (self.parts.is_empty() && self.offset == 0 && self.version.is_none()))
            && match &self.write {
                None => self.offset == 0 || self.version.is_some(),
                Some(_) if self.share.is_none() || self.parts.is_empty() => false,
                Some(WriteRequest::CreateFolder) => self.offset == 0 && self.version.is_none(),
                Some(WriteRequest::Abort { transfer }) => !transfer.is_nil(),
                Some(WriteRequest::Upload {
                    transfer,
                    data,
                    last,
                }) => {
                    !transfer.is_nil()
                        && data.len() <= BLOCK.div_ceil(3) * 4
                        && (*last || !data.is_empty())
                        && self.offset <= i64::MAX as u64
                }
                Some(action) => {
                    action.operation().is_some_and(|id| !id.is_nil())
                        && self.version.as_ref().is_some_and(|s| !s.is_empty())
                        && self.offset < i64::MAX as u64
                        && match action {
                            WriteRequest::Rename { name, .. } => {
                                let mut parts = self.parts.clone();
                                parts.pop();
                                parts.push(name.clone());
                                valid_parts(&parts)
                            }
                            _ => action.destination().is_none_or(|d| {
                                !d.share.is_nil() && !d.parts.is_empty() && valid_parts(&d.parts)
                            }),
                        }
                }
            }
    }
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Entry {
    pub name: String,
    pub directory: bool,
    pub size: u64,
    pub share: Option<Uuid>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub version: Option<String>,
    #[serde(default, skip_serializing_if = "is_false")]
    pub writable: bool,
}

#[derive(Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "camelCase", deny_unknown_fields)]
pub enum Page {
    Harness {
        reply: Box<harness::Reply>,
    },
    Directory {
        entries: Vec<Entry>,
        more: bool,
        version: String,
    },
    File {
        data: String,
        size: u64,
        version: String,
    },
    Written {
        offset: u64,
    },
    /// Opaque continuation for bounded batches of PC-local work.
    Working {
        offset: u64,
    },
    TrashUnavailable,
    CopiedOnly,
    ProtectedContents,
    DifferentVolume,
    InsideSource,
    Exists,
    LowSpace,
    ReadOnly,
    Denied,
    Changed,
    Missing,
    Unavailable,
}

impl Page {
    fn validate(&self, q: &Query) -> Result<()> {
        if q.harness.is_some()
            && !matches!(
                self,
                Self::Harness { .. } | Self::Denied | Self::Unavailable
            )
        {
            return Err(Fault::denied());
        }
        let valid = match self {
            Self::Harness { reply } => q.harness.as_ref().is_some_and(|r| reply.matches(r)),
            Self::Directory {
                entries,
                more,
                version,
            } => {
                q.write.is_none()
                    && entries.len() <= PAGE
                    && (!more || (q.share.is_some() && entries.len() == PAGE))
                    && version.len() <= 128
                    && q.version.as_ref().is_none_or(|v| v == version)
                    && entries.iter().all(|entry| {
                        name_allowed(&entry.name)
                            && entry.version.as_ref().is_none_or(|v| {
                                entry.share.is_none() && !v.is_empty() && v.len() <= 128
                            })
                            && entry.share.is_some() == q.share.is_none()
                            && (entry.share.is_none() || entry.directory)
                            && (!entry.writable || entry.share.is_some())
                    })
            }
            Self::File {
                data,
                size,
                version,
            } => {
                q.write.is_none()
                    && q.share.is_some()
                    && !q.parts.is_empty()
                    && q.offset <= *size
                    && version.len() <= 128
                    && q.version.as_ref().is_none_or(|v| v == version)
                    && data.len() == ((*size - q.offset).min(BLOCK as u64) as usize).div_ceil(3) * 4
            }
            Self::Written { offset } => match &q.write {
                Some(WriteRequest::CreateFolder | WriteRequest::Abort { .. }) => *offset == 0,
                Some(WriteRequest::Upload { data, .. }) => {
                    let length = data.len() / 4 * 3;
                    let padding = data.bytes().rev().take_while(|b| *b == b'=').count();
                    padding <= 2
                        && length >= padding
                        && q.offset.checked_add((length - padding) as u64) == Some(*offset)
                }
                Some(action) => action.operation().is_some() && *offset == 0,
                None => false,
            },
            Self::Working { offset } => {
                q.write.as_ref().and_then(WriteRequest::operation).is_some()
                    && q.offset.checked_add(1) == Some(*offset)
            }
            Self::TrashUnavailable => {
                return Err(Fault::new(
                    "PeerTrashUnavailable",
                    "Cannot move this item to the host's Trash.",
                ));
            }
            Self::CopiedOnly => {
                return Err(Fault::new(
                    "PeerCopiedOnly",
                    "The copy completed, but the original could not be moved to Trash.",
                ));
            }
            Self::ProtectedContents => {
                return Err(Fault::new(
                    "PeerProtectedContents",
                    "This folder contains items outside the grant.",
                ));
            }
            Self::DifferentVolume => {
                return Err(Fault::new(
                    "PeerDifferentVolume",
                    "Use copy to transfer between volumes.",
                ));
            }
            Self::InsideSource => {
                return Err(Fault::new(
                    "PeerInsideSource",
                    "A folder cannot contain itself.",
                ));
            }
            Self::Exists => return Err(Fault::new("PeerExists", "The name is already in use.")),
            Self::LowSpace => {
                return Err(Fault::new(
                    "PeerLowSpace",
                    "Insufficient disk space on the host.",
                ));
            }
            Self::ReadOnly => return Err(Fault::new("PeerReadOnly", "The folder is read-only.")),
            Self::Denied => return Err(Fault::denied()),
            Self::Missing => {
                return Err(Fault::new(
                    "PeerMissing",
                    "The item is no longer available.",
                ));
            }
            Self::Changed => {
                return Err(Fault::new("PeerChanged", "The file or folder has changed."));
            }
            Self::Unavailable => return Err(Fault::unavailable()),
        };
        if valid {
            Ok(())
        } else {
            Err(Fault::new(
                "InvalidPeerReply",
                "Invalid response from peer.",
            ))
        }
    }
}

#[derive(Serialize)]
pub struct Grant {
    pub id: Uuid,
    pub peer: String,
    pub name: String,
    pub home: bool,
    pub writable: bool,
    pub trusted: bool,
}

#[cfg(not(any(target_os = "android", target_os = "ios")))]
#[derive(Clone, Copy, PartialEq, Eq)]
pub enum Permission {
    Read,
    ReadWrite,
    Trusted(Uuid),
}

#[derive(Serialize)]
pub struct Received {
    #[serde(skip)]
    endpoint: IpAddr,
    pub network: Network,
    pub page: Page,
}

struct Job {
    peer: PublicKey,
    started: Instant,
    cancel: Arc<AtomicBool>,
    rx: mpsc::Receiver<Result<Received>>,
}

impl Drop for Job {
    fn drop(&mut self) {
        self.cancel.store(true, Ordering::Release);
    }
}

/// Scope network operations to one trusted shell and one sync group.
/// No socket I/O or directory traversal occurs in a database transaction.
#[derive(Default)]
pub struct Session {
    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    server: host::Server,
    preferred: BTreeMap<PublicKey, (IpAddr, Instant)>,
    jobs: BTreeMap<Uuid, Job>,
}

impl Session {
    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    pub fn harness(&self) -> &harness::Hub {
        &self.server.harness
    }

    /// Reset the transport without interrupting a local PC tab.
    pub fn fresh(&self) -> Self {
        #[cfg(not(any(target_os = "android", target_os = "ios")))]
        {
            let mut next = Self::default();
            next.server.harness = self.server.harness.clone();
            next
        }
        #[cfg(any(target_os = "android", target_os = "ios"))]
        Self::default()
    }

    pub fn routes(&self) -> Vec<Route> {
        #[cfg(not(any(target_os = "android", target_os = "ios")))]
        {
            self.server.routes()
        }
        #[cfg(any(target_os = "android", target_os = "ios"))]
        {
            Vec::new()
        }
    }

    pub fn grants(&self) -> Vec<Grant> {
        #[cfg(not(any(target_os = "android", target_os = "ios")))]
        {
            self.server.grants()
        }
        #[cfg(any(target_os = "android", target_os = "ios"))]
        {
            Vec::new()
        }
    }

    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    pub fn grant(
        &mut self,
        identity: &Identity,
        peer: PublicKey,
        path: Option<&std::path::Path>,
        permission: Permission,
    ) -> Result<()> {
        self.server.grant(identity, peer, path, permission)
    }

    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    pub fn forget(&mut self, identity: &Identity, peer: PublicKey) {
        self.server.forget(identity, peer);
    }

    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    pub fn revoke(&mut self, identity: &Identity, id: Uuid) {
        self.server.revoke(identity, id)
    }

    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    pub fn refresh(&mut self, identity: &Identity, valid: &[PublicKey]) {
        self.server.refresh(identity, valid)
    }

    pub fn start(
        &mut self,
        identity: &Identity,
        peer: PublicKey,
        mut routes: Vec<Route>,
        query: Query,
    ) -> Result<Uuid> {
        if !query.valid()
            || routes.len() > ROUTES
            || !routes.iter().all(Route::permitted)
            || identity.public == peer
        {
            return Err(Fault::denied());
        }
        self.jobs
            .retain(|_, job| job.started.elapsed() < Duration::from_secs(45));
        if self.jobs.len() >= 8 {
            return Err(Fault::new("Busy", "Too many requests."));
        }
        // Avoid retrying every unreachable LAN address before *each* block
        // of a file already being streamed over a VPN. Only order existing,
        // freshly authorized routes. Never introduce a cached destination.
        let recent = self
            .preferred
            .get(&peer)
            .filter(|(_, used)| used.elapsed() < Duration::from_secs(60))
            .map(|(ip, _)| *ip);
        routes.sort_by_key(|r| (recent != Some(r.address), r.network == Network::Vpn));
        let (tx, rx) = mpsc::sync_channel(1);
        let ticket = Uuid::new_v4();
        let cancel = Arc::new(AtomicBool::new(false));
        let abort = cancel.clone();
        let key = zeroize::Zeroizing::new(identity.private);
        std::thread::Builder::new()
            .name("folder-client".into())
            .spawn(move || {
                let _ = tx.send(wire::fetch(&key, &peer, &routes, &query, &abort));
            })
            .map_err(|_| Fault::unavailable())?;
        self.jobs.insert(
            ticket,
            Job {
                peer,
                started: Instant::now(),
                cancel,
                rx,
            },
        );
        Ok(ticket)
    }

    pub fn poll(&mut self, ticket: Uuid) -> Result<Option<Received>> {
        let job = self.jobs.get(&ticket).ok_or_else(Fault::stale)?;
        let result = match job.rx.try_recv() {
            Ok(value) => value.map(Some),
            Err(mpsc::TryRecvError::Empty) if job.started.elapsed() < Duration::from_secs(35) => {
                return Ok(None);
            }
            Err(_) => Err(Fault::expired()),
        };
        if let Ok(Some(response)) = &result {
            self.preferred
                .insert(job.peer, (response.endpoint, Instant::now()));
        } else {
            self.preferred.remove(&job.peer);
        }
        self.jobs.remove(&ticket);
        result
    }
    pub fn cancel(&mut self, ticket: Uuid) {
        self.jobs.remove(&ticket);
    }
}
