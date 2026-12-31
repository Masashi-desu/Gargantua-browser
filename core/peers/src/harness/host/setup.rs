//! PC-only provider management. These operations never appear in the peer
//! request vocabulary. The CLI owns credentials, browser login and updates.
use super::{Preferences, Provider, acp, codex, models::Model, opencode, rpc};
use serde::{Deserialize, Serialize};
use std::{
    env,
    io::{Read, Write},
    path::PathBuf,
    process::{Command, Stdio},
    thread,
    time::{Duration, Instant},
};
mod installer;

// A new installation must not inspect or start any user's existing CLI
// until they explicitly enable that harness on this PC.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Options {
    pub enabled: bool,
    pub executable: Option<PathBuf>,
    #[serde(default)]
    pub preferences: Preferences,
}

impl Options {
    pub fn valid(&self) -> bool {
        self.executable.as_deref().is_none_or(rpc::valid_binary)
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Setup {
    Check,
    Login,
    Update,
    Install,
    Disconnect,
    // Only the local, confirmed setup endpoint constructs this variant. Never
    // deserialize it from a peer, persist it, or include it in Debug output.
    #[serde(skip)]
    Register {
        service: String,
        secret: zeroize::Zeroizing<String>,
        path: PathBuf,
    },
    #[serde(skip)]
    Remove {
        service: String,
        path: PathBuf,
    },
    #[serde(skip)]
    Prompt {
        service: String,
        prompt: fn(&str, &std::path::Path) -> Option<String>,
        path: PathBuf,
    },
}

impl Setup {
    pub fn with_connection(
        self,
        service: &str,
        path: PathBuf,
        key: Option<&str>,
        prompt: Option<fn(&str, &std::path::Path) -> Option<String>>,
    ) -> Option<Self> {
        if !opencode::service_id(service) || !path.is_absolute() {
            return None;
        }
        match (self, key, prompt) {
            (Self::Login, Some(value), None) => Self::register(service.into(), value, path),
            (Self::Login, None, Some(prompt)) => Some(Self::Prompt {
                service: service.into(),
                prompt,
                path,
            }),
            (Self::Disconnect, None, _) => Some(Self::Remove {
                service: service.into(),
                path,
            }),
            _ => None,
        }
    }

    fn register(service: String, value: &str, path: PathBuf) -> Option<Self> {
        let key = value.trim();
        if !opencode::valid_key(&service, key) || !path.is_absolute() {
            return None;
        }
        Some(Self::Register {
            service,
            secret: zeroize::Zeroizing::new(key.to_owned()),
            path,
        })
    }
}

#[derive(Clone, Copy, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
enum Problem {
    Busy,
    Failed,
    Cancelled,
    InvalidKey,
    NoModels,
    Timeout,
    Verification,
    Unsupported,
    Missing,
    Disabled,
}

/// Never pass raw account objects, URLs, credential hints or arbitrary CLI
/// strings to the settings UI. Only these local labels leave the adapter.
#[derive(Debug, Default, Serialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct Account {
    pub signed_in: Option<bool>,
    pub account_label: Option<&'static str>,
    pub models: Option<Vec<Model>>,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Status {
    provider: Provider,
    enabled: bool,
    executable: Option<PathBuf>,
    path: Option<PathBuf>,
    config: Option<PathBuf>,
    version: Option<String>,
    #[serde(flatten)]
    account: Account,
    #[serde(skip_serializing_if = "std::collections::BTreeMap::is_empty")]
    connections: std::collections::BTreeMap<String, &'static str>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    integrations: Vec<inventory::Integration>,
    preferences: Preferences,
    bundle_path: Option<PathBuf>,
    can_install: bool,
    error: Option<Problem>,
}

// A launcher can be symlinked into PATH and nested in a helper .app.
// Updates belong to the outer application, not to its embedded CLI.
fn containing_app(path: &std::path::Path) -> Option<PathBuf> {
    if !cfg!(target_os = "macos") {
        return None;
    }
    let resolved = path.canonicalize().ok();
    let outer_app = |file: &std::path::Path| {
        file.ancestors()
            .filter(|dir| dir.file_name().is_some_and(|name| name == "Contents"))
            .filter_map(|dir| dir.parent())
            .filter(|dir| {
                dir.extension()
                    .is_some_and(|ext| ext.eq_ignore_ascii_case("app"))
            })
            .last()
            .map(PathBuf::from)
    };
    resolved
        .as_deref()
        .and_then(outer_app)
        .or_else(|| outer_app(path))
}

impl Status {
    fn new(provider: Provider, options: &Options) -> Self {
        let config = match provider {
            _ if !options.enabled => None,
            Provider::Opencode => opencode::config_dir(),
            Provider::Codex | Provider::Grok => {
                let key = if provider == Provider::Codex {
                    "CODEX_HOME"
                } else {
                    "GROK_HOME"
                };
                env::var_os(key)
                    .map(PathBuf::from)
                    .filter(|p| p.is_absolute())
                    .or_else(|| env::home_dir().map(|h| h.join(format!(".{}", provider.command()))))
            }
        };
        let path = if options.enabled {
            rpc::command(provider, options.executable.as_deref())
                .ok()
                .map(|(p, _)| p)
        } else {
            None
        };
        let bundle_path = path.as_deref().and_then(containing_app);
        Self {
            provider,
            enabled: options.enabled,
            executable: options.executable.clone(),
            config,
            version: None,
            account: Account::default(),
            connections: Default::default(),
            integrations: Vec::new(),
            preferences: options.preferences.clone(),
            bundle_path,
            can_install: options.enabled
                && path.is_none()
                && options.executable.is_none()
                && env::var_os(rpc::override_key(provider)).is_none(),
            path,
            error: None,
        }
    }

    pub(super) fn busy(provider: Provider, options: &Options) -> Self {
        Self {
            error: Some(Problem::Busy),
            ..Self::new(provider, options)
        }
    }
}

type Result<T> = std::result::Result<T, Problem>;

fn execute(
    cmd: Command,
    seconds: u64,
    capture: usize,
    cancelled: &dyn Fn() -> bool,
) -> Result<(bool, Vec<u8>)> {
    execute_with_input(cmd, seconds, capture, cancelled, None)
}

fn execute_with_input(
    mut cmd: Command,
    seconds: u64,
    capture: usize,
    cancelled: &dyn Fn() -> bool,
    input: Option<&[u8]>,
) -> Result<(bool, Vec<u8>)> {
    if cancelled() {
        return Err(Problem::Cancelled);
    }
    // Do not pipe login output, authorization URLs or raw errors to a client.
    cmd.stdin(if input.is_some() {
        Stdio::piped()
    } else {
        Stdio::null()
    })
    .stdout(if capture > 0 {
        Stdio::piped()
    } else {
        Stdio::null()
    })
    .stderr(Stdio::null());
    #[cfg(unix)]
    {
        use std::os::unix::process::CommandExt;
        cmd.process_group(0);
    }
    let mut child = cmd.spawn().map_err(|_| Problem::Failed)?;
    if let Some(bytes) = input
        && child
            .stdin
            .take()
            .is_none_or(|mut pipe| pipe.write_all(bytes).is_err())
    {
        let _ = child.kill();
        let _ = child.wait();
        return Err(Problem::Failed);
    }
    let output = child.stdout.take().map(|stream| {
        let (tx, rx) = std::sync::mpsc::sync_channel(1);
        thread::spawn(move || {
            let mut bytes = vec![];
            if stream
                .take(capture as u64 + 1)
                .read_to_end(&mut bytes)
                .is_ok()
                && bytes.len() <= capture
            {
                let _ = tx.send(bytes);
            }
        });
        rx
    });
    let deadline = Instant::now() + Duration::from_secs(seconds);
    loop {
        match child.try_wait() {
            Ok(Some(exit)) => {
                let bytes = match output {
                    Some(rx) => rx
                        .recv_timeout(Duration::from_secs(1))
                        .map_err(|_| Problem::Failed)?,
                    None => vec![],
                };
                return Ok((exit.success(), bytes));
            }
            Ok(None) if !cancelled() && Instant::now() < deadline => {
                thread::sleep(Duration::from_millis(60))
            }
            _ => {
                #[cfg(unix)]
                {
                    use rustix::process::{Pid, Signal, kill_process_group};
                    let _ = kill_process_group(Pid::from_child(&child), Signal::KILL);
                }
                let _ = child.kill();
                let _ = child.wait();
                return Err(if cancelled() {
                    Problem::Cancelled
                } else {
                    Problem::Timeout
                });
            }
        }
    }
}

fn version(provider: Provider, stdout: &[u8]) -> Option<String> {
    let mut parts = std::str::from_utf8(stdout).ok()?.split_whitespace();
    let name = parts.next()?;
    if !match provider {
        Provider::Codex => matches!(name, "codex-cli" | "codex"),
        Provider::Grok => name == "grok",
        Provider::Opencode => name == "opencode",
    } {
        return None;
    }
    let ver = parts.next()?.trim_start_matches('v');
    if ver.len() > 64
        || !ver
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b".-+".contains(&b))
    {
        return None;
    }
    let base = ver.split(['-', '+']).next()?;
    let nums = base.split('.').collect::<Vec<_>>();
    (nums.len() == 3
        && (!provider.uses_opencode() || nums[0] == "2")
        && nums
            .iter()
            .all(|v| !v.is_empty() && v.bytes().all(|b| b.is_ascii_digit())))
    .then(|| ver.into())
}

impl Status {
    fn command(&self, args: &[&str]) -> Result<Command> {
        let (path, mut command) = rpc::command(self.provider, self.executable.as_deref())
            .map_err(|_| Problem::Missing)?;
        if self.path.as_ref() != Some(&path) {
            return Err(Problem::Missing);
        }
        command.args(args);
        Ok(command)
    }

    fn inspect_version(&mut self, updating: bool, cancelled: &dyn Fn() -> bool) -> Result<()> {
        let command = self.command(&["--version"])?;
        let (success, stdout) = execute(command, 6, 1024, cancelled)?;
        if !success {
            return Err(Problem::Unsupported);
        }
        let current = version(self.provider, &stdout).ok_or(Problem::Unsupported)?;
        let supported = !self.provider.uses_opencode()
            || updating
            || current
                .split('.')
                .nth(1)
                .and_then(|n| n.parse::<u32>().ok())
                .is_some_and(|minor| minor >= 7);
        // An older 2.x can still run the updater, but never receives a key or prompt.
        self.version = Some(current);
        supported.then_some(()).ok_or(Problem::Unsupported)
    }

    fn operate(&mut self, operation: Setup, cancelled: &dyn Fn() -> bool) -> Result<()> {
        if !self.enabled {
            return if matches!(operation, Setup::Check) {
                Ok(())
            } else {
                Err(Problem::Disabled)
            };
        }
        if matches!(operation, Setup::Install) {
            if !self.can_install {
                return Err(Problem::Unsupported);
            }
            installer::install(self.provider, cancelled)?;
            *self = Self::new(
                self.provider,
                &Options {
                    enabled: self.enabled,
                    executable: None,
                    preferences: self.preferences.clone(),
                },
            );
        }
        if self.path.is_none() && matches!(operation, Setup::Check) && self.can_install {
            return Ok(());
        }
        self.inspect_version(matches!(operation, Setup::Update), cancelled)?;
        if matches!(operation, Setup::Login | Setup::Update) {
            let args: &[&str] = match operation {
                Setup::Login if self.provider.uses_opencode() => return Err(Problem::Unsupported),
                Setup::Login if self.provider == Provider::Grok => &["login", "--oauth"],
                Setup::Login => &["login"],
                Setup::Update if self.bundle_path.is_none() => &["update"],
                _ => return Err(Problem::Unsupported),
            };
            let (success, _) = execute(self.command(args)?, 600, 0, cancelled)?;
            if !success {
                return Err(Problem::Failed);
            }
            self.inspect_version(false, cancelled)?;
        }
        if cancelled() {
            return Err(Problem::Cancelled);
        }
        self.account = match self.provider {
            Provider::Codex => codex::account(self.executable.as_deref()),
            Provider::Grok => acp::grok_account(self.executable.as_deref()),
            Provider::Opencode => return self.check_connections(operation, cancelled),
        }
        .map_err(|_| Problem::Unsupported)?;
        if matches!(operation, Setup::Login) && self.account.signed_in == Some(false) {
            return Err(Problem::Failed);
        }
        Ok(())
    }
}

pub(super) fn run(
    provider: Provider,
    options: &Options,
    operation: Setup,
    cancelled: impl Fn() -> bool,
) -> Status {
    let mut status = Status::new(provider, options);
    if let Err(problem) = status.operate(operation, &cancelled) {
        status.error = Some(problem);
    }
    status
}

mod inventory;
mod keys;
pub(super) use keys::opencode_models;

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_the_version_token_can_reach_settings() {
        assert_eq!(
            version(Provider::Grok, b"grok 1.0.122 (abc)"),
            Some("1.0.122".into())
        );
        assert_eq!(
            version(Provider::Codex, b"codex-cli 0.180.0\nsecret"),
            Some("0.180.0".into())
        );
        assert!(version(Provider::Grok, b"other-cli 0.180.0").is_none());
        assert!(version(Provider::Opencode, b"opencode v1.3.0").is_none());
        assert!(version(Provider::Opencode, b"opencode v3.0.0").is_none());
        assert!(version(Provider::Codex, b"codex-cli https://example.com").is_none());
    }
}
