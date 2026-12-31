use super::*;
use std::{
    path::PathBuf,
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, Ordering},
        mpsc,
    },
    thread,
    time::{Duration, Instant},
};

mod acp;
mod catalog;
mod chat;
mod codex;
mod models;
mod opencode;
pub use models::Preferences;
mod rpc;
mod setup;
pub use catalog::directory_id;
pub use setup::{Options, Setup, Status};

pub(super) type Result<T> = std::result::Result<T, Issue>;

/// A live reference to the exact permission which authorized a turn. Revoke,
/// reset and a replaced listener invalidate it, including while the UI is away.
#[derive(Clone, Default)]
pub struct Lease {
    peer: Option<(Uuid, Arc<dyn Fn() -> bool + Send + Sync>)>,
    binding: Option<Arc<AtomicBool>>,
}

impl Lease {
    pub(crate) fn remote(id: Uuid, valid: impl Fn() -> bool + Send + Sync + 'static) -> Self {
        Self {
            peer: Some((id, Arc::new(valid))),
            binding: None,
        }
    }
    fn live(&self) -> bool {
        self.binding
            .as_ref()
            .is_none_or(|b| b.load(Ordering::Acquire))
            && self.peer.as_ref().is_none_or(|(_, valid)| valid())
    }
    fn controls(&self, owner: &Self) -> bool {
        self.live()
            && (self.peer.is_none()
                || self.peer.as_ref().map(|x| x.0) == owner.peer.as_ref().map(|x| x.0))
    }
    fn check(&self) -> Result<()> {
        self.live().then_some(()).ok_or(Issue::Denied)
    }
}

/// Each provider owns its native client, turn lifecycle and history. The
/// browser only invokes this interface, never implements a model/tool loop.
trait Adapter {
    fn request(
        &mut self,
        action: Action,
        lease: &Lease,
        pinned: &[PathBuf],
        settings: &Preferences,
    ) -> Result<Reply>;
    fn active(&self) -> bool;
    fn idle(&mut self);
}
struct Task {
    action: Action,
    lease: Lease,
    queued: Instant,
    reply: mpsc::SyncSender<Reply>,
}

enum Job {
    Chat(Task),
    LocalSetup {
        operation: Setup,
        reply: mpsc::SyncSender<Status>,
        cancelled: Arc<AtomicBool>,
    },
}

struct Worker {
    channel: mpsc::SyncSender<(Job, Preferences)>,
    live: Arc<AtomicBool>,
    managing: Arc<AtomicBool>,
    checking: Arc<AtomicBool>,
}

impl Drop for Worker {
    fn drop(&mut self) {
        self.live.store(false, Ordering::Release);
    }
}

#[derive(Default)]
struct Slot {
    options: Options,
    worker: Option<Worker>,
}

/// Separate queues keep a login or a slow response from one CLI from
/// blocking another provider, including while a permission is pending.
#[derive(Clone, Default)]
pub struct Hub {
    slots: Arc<Mutex<std::collections::BTreeMap<Provider, Slot>>>,
    pinned: Arc<Mutex<Vec<PathBuf>>>,
}

impl Provider {
    fn adapter(self, options: &Options) -> Box<dyn Adapter> {
        let path = options.executable.clone();
        match self {
            Self::Codex => Box::new(codex::Codex::new(path)),
            Self::Grok | Self::Opencode => Box::new(acp::Acp::new(self, path)),
        }
    }
}

impl Hub {
    pub fn set_projects(&self, paths: Vec<PathBuf>) {
        if let Ok(mut pinned) = self.pinned.lock() {
            *pinned = paths;
        }
    }

    pub fn configure(&self, provider: Provider, options: Options) {
        if let Ok(mut slots) = self.slots.lock() {
            let slot = slots.entry(provider).or_default();
            if slot.options.enabled != options.enabled
                || slot.options.executable != options.executable
            {
                // Retire all old handles and queued work before another executable can run.
                slot.worker = None;
            }
            slot.options = options;
        }
    }

    pub fn submit(&self, request: Request, lease: Lease) -> Result<mpsc::Receiver<Reply>> {
        lease.check()?;
        if !request.valid() {
            return Err(Issue::Denied);
        }
        let (reply, rx) = mpsc::sync_channel(1);
        let job = Job::Chat(Task {
            action: request.action,
            lease,
            queued: Instant::now(),
            reply,
        });
        self.dispatch(request.provider, job)?;
        Ok(rx)
    }

    pub fn setup(
        &self,
        provider: Provider,
        operation: Setup,
        cancelled: Arc<AtomicBool>,
    ) -> Result<mpsc::Receiver<Status>> {
        let (reply, rx) = mpsc::sync_channel(1);
        self.dispatch(
            provider,
            Job::LocalSetup {
                operation,
                reply,
                cancelled,
            },
        )?;
        Ok(rx)
    }

    fn dispatch(&self, provider: Provider, mut job: Job) -> Result<()> {
        let mut slots = self.slots.lock().map_err(|_| Issue::Unavailable)?;
        let slot = slots.entry(provider).or_default();
        if !slot.options.enabled {
            match job {
                Job::Chat(task) => {
                    let _ = task.reply.send(Reply::error(Issue::Disabled));
                }
                Job::LocalSetup {
                    operation, reply, ..
                } => {
                    let _ = reply.send(setup::run(provider, &slot.options, operation, || false));
                }
            }
            return Ok(());
        }
        if slot.worker.is_none() {
            slot.worker = Some(self.spawn(provider, slot.options.clone())?);
        }
        let worker = slot.worker.as_ref().ok_or(Issue::Unavailable)?;
        if worker.managing.load(Ordering::Acquire) {
            return Err(Issue::Busy);
        }
        let admin = matches!(job, Job::LocalSetup { .. });
        if admin && worker.checking.load(Ordering::Acquire) {
            return Err(Issue::Busy);
        }
        // A status refresh starts a short-lived probe. Do not block the
        // chat worker's pending approvals or revocation handling on CLI I/O.
        if let Job::LocalSetup {
            operation: Setup::Check,
            reply,
            cancelled,
        } = job
        {
            let options = slot.options.clone();
            let checking = worker.checking.clone();
            let live = worker.live.clone();
            checking.store(true, Ordering::Release);
            return thread::Builder::new()
                .name(format!("harness-check-{}", provider.id()))
                .spawn(move || {
                    let status = setup::run(provider, &options, Setup::Check, || {
                        !live.load(Ordering::Acquire) || cancelled.load(Ordering::Acquire)
                    });
                    checking.store(false, Ordering::Release);
                    let _ = reply.send(status);
                })
                .map(|_| ())
                .map_err(|_| {
                    worker.checking.store(false, Ordering::Release);
                    Issue::Unavailable
                });
        }
        if admin {
            worker.managing.store(true, Ordering::Release);
        }
        if let Job::Chat(task) = &mut job {
            task.lease.binding = Some(worker.live.clone());
        }
        match worker
            .channel
            .try_send((job, slot.options.preferences.clone()))
        {
            Ok(()) => Ok(()),
            Err(mpsc::TrySendError::Full(_)) => {
                if admin {
                    worker.managing.store(false, Ordering::Release);
                }
                Err(Issue::Busy)
            }
            Err(mpsc::TrySendError::Disconnected(_)) => {
                slot.worker = None;
                Err(Issue::Unavailable)
            }
        }
    }

    fn spawn(&self, provider: Provider, options: Options) -> Result<Worker> {
        let (channel, rx) = mpsc::sync_channel::<(Job, Preferences)>(8);
        let paths = self.pinned.clone();
        let live = Arc::new(AtomicBool::new(true));
        let managing = Arc::new(AtomicBool::new(false));
        let worker = Worker {
            channel,
            live: live.clone(),
            managing: managing.clone(),
            checking: Arc::new(AtomicBool::new(false)),
        };
        thread::Builder::new()
            .name(format!("harness-{}", provider.id()))
            .spawn(move || {
                let mut options = options;
                let mut adapter = provider.adapter(&options);
                loop {
                    adapter.idle();
                    if !live.load(Ordering::Acquire) {
                        break;
                    }
                    let (job, preferences) = match rx.recv_timeout(Duration::from_millis(40)) {
                        Ok(task) => task,
                        Err(mpsc::RecvTimeoutError::Disconnected) => break,
                        Err(mpsc::RecvTimeoutError::Timeout) => continue,
                    };
                    options.preferences = preferences;
                    match job {
                        Job::Chat(task) => {
                            let handle = || {
                                if task.queued.elapsed() > Duration::from_secs(5) {
                                    return Err(Issue::Busy);
                                }
                                task.lease.check()?;
                                let pinned = paths.lock().map_err(|_| Issue::Unavailable)?.clone();
                                let result = adapter.request(
                                    task.action,
                                    &task.lease,
                                    &pinned,
                                    &options.preferences,
                                )?;
                                task.lease.check()?;
                                Ok(result)
                            };
                            let _ = task.reply.send(handle().unwrap_or_else(Reply::error));
                        }
                        Job::LocalSetup {
                            operation,
                            reply,
                            cancelled,
                        } => {
                            let result = if adapter.active() {
                                Status::busy(provider, &options)
                            } else {
                                adapter = provider.adapter(&options);
                                setup::run(provider, &options, operation, || {
                                    !live.load(Ordering::Acquire)
                                        || cancelled.load(Ordering::Acquire)
                                })
                            };
                            managing.store(false, Ordering::Release);
                            let _ = reply.send(result);
                        }
                    }
                }
                adapter.idle();
            })
            .map_err(|_| Issue::Unavailable)?;
        Ok(worker)
    }
}
