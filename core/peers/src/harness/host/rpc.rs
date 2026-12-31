//! Private JSONL transport for installed provider CLIs. No listener, shell command
//! interpolation, login token handling or access to Codex's internal database.
use super::{Issue, Provider, Result};
use serde_json::Value;
use std::{
    env,
    io::{BufRead, BufReader, Read, Write},
    path::{Path, PathBuf},
    process::{Child, Command, Stdio},
    sync::mpsc::{self, Receiver, SyncSender},
    thread,
    time::Duration,
};

const MAX_LINE: u64 = 32 * 1024 * 1024;

pub(super) fn override_key(provider: Provider) -> &'static str {
    match provider {
        Provider::Codex => "GARGANTUA_CODEX",
        Provider::Grok => "GARGANTUA_GROK",
        Provider::Opencode => "GARGANTUA_OPENCODE",
    }
}

pub(super) fn valid_binary(exe: &Path) -> bool {
    if !exe.is_absolute()
        || !exe.is_file()
        || exe
            .to_str()
            .is_none_or(|s| s.len() > 4096 || s.chars().any(char::is_control))
    {
        return false;
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        exe.metadata()
            .is_ok_and(|m| m.permissions().mode() & 0o111 != 0)
    }
    #[cfg(windows)]
    {
        exe.extension()
            .and_then(|ext| ext.to_str())
            .is_some_and(|ext| ext.eq_ignore_ascii_case("exe"))
    }
}

pub(super) fn command(provider: Provider, selected: Option<&Path>) -> Result<(PathBuf, Command)> {
    let home = env::home_dir().ok_or(Issue::Unavailable)?;
    let mut dirs = vec![home.join(".local/bin"), home.join(".cargo/bin")];
    #[cfg(unix)]
    dirs.extend(
        [
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "/usr/bin",
            "/bin",
            "/usr/sbin",
            "/sbin",
        ]
        .map(PathBuf::from),
    );
    #[cfg(windows)]
    {
        let local = env::var_os("LOCALAPPDATA")
            .map(PathBuf::from)
            .unwrap_or_else(|| home.join("AppData/Local"));
        dirs.extend([
            local.join("Programs/OpenAI/Codex/bin"),
            local.join("Microsoft/WinGet/Links"),
            home.join("scoop/shims"),
        ]);
    }
    if let Some(paths) = env::var_os("PATH") {
        dirs.extend(env::split_paths(&paths).filter(|p| p.is_absolute()));
    }
    let name = format!("{}{}", provider.command(), env::consts::EXE_SUFFIX);
    let custom = selected
        .map(PathBuf::from)
        .or_else(|| env::var_os(override_key(provider)).map(PathBuf::from));
    let mut binaries = Vec::new();
    if let Some(path) = custom.as_ref() {
        binaries.push(path.clone());
    } else {
        if provider == Provider::Grok {
            binaries.push(home.join(".grok/bin").join(&name));
        }
        if provider.uses_opencode() {
            binaries.push(home.join(".opencode/bin").join(&name));
        }
        binaries.extend(dirs.iter().map(|dir| dir.join(&name)));
        #[cfg(target_os = "macos")]
        if provider == Provider::Codex {
            binaries.extend([
                "/Applications/Codex.app/Contents/Resources/codex",
                "/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex",
            ].map(PathBuf::from));
        }
    }
    let (path, mut cmd) = if let Some(path) = binaries.into_iter().find(|path| valid_binary(path)) {
        let cmd = Command::new(&path);
        (path, cmd)
    } else {
        // Never run .cmd/.bat via cmd.exe. Resolve the npm entry point directly.
        #[cfg(windows)]
        {
            let script = home.join("AppData/Roaming/npm/node_modules/@openai/codex/bin/codex.js");
            let node = dirs
                .iter()
                .map(|dir| dir.join("node.exe"))
                .find(|path| path.is_file());
            if provider != Provider::Codex || !script.is_file() || custom.is_some() {
                return Err(Issue::NotInstalled);
            }
            let mut cmd = Command::new(node.ok_or(Issue::NotInstalled)?);
            cmd.arg(&script);
            (script, cmd)
        }
        #[cfg(not(windows))]
        return Err(Issue::NotInstalled);
    };
    let paths = env::join_paths(&dirs).map_err(|_| Issue::Unavailable)?;
    environment(&mut cmd, &home, &paths);
    let key = match provider {
        Provider::Codex => "CODEX_HOME",
        Provider::Grok => "GROK_HOME",
        Provider::Opencode => {
            super::opencode::environment(&mut cmd);
            return Ok((path, cmd));
        }
    };
    if let Some(root) = env::var_os(key).filter(|dir| Path::new(dir).is_absolute()) {
        cmd.env(key, root);
    }
    Ok((path, cmd))
}

pub(super) fn environment(cmd: &mut Command, home: &Path, paths: &std::ffi::OsStr) {
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        cmd.creation_flags(0x08000000); // CREATE_NO_WINDOW
    }
    cmd.env_clear()
        .env("HOME", home)
        .env("PATH", paths)
        .current_dir(home);
    for key in [
        "USER",
        "LOGNAME",
        "TMPDIR",
        "LANG",
        "DISPLAY",
        "XDG_RUNTIME_DIR",
        "DBUS_SESSION_BUS_ADDRESS",
        "WAYLAND_DISPLAY",
        "XAUTHORITY",
        "SystemRoot",
        "USERPROFILE",
        "LOCALAPPDATA",
        "APPDATA",
        "TEMP",
        "TMP",
        "ProgramFiles",
        "ProgramFiles(x86)",
        "ProgramData",
        "ComSpec",
        "PATHEXT",
        "WINDIR",
    ] {
        if let Some(val) = env::var_os(key) {
            cmd.env(key, val);
        }
    }
}

pub(super) struct Pipe {
    child: Child,
    output: Receiver<Value>,
    input: Option<SyncSender<Value>>,
}

impl Pipe {
    pub fn open(provider: Provider, selected: Option<&Path>) -> Result<Self> {
        let (_, mut cmd) = command(provider, selected)?;
        match provider {
            Provider::Codex => cmd.args(["app-server", "--listen", "stdio://"]),
            Provider::Grok => cmd.args(["agent", "--no-leader", "stdio"]),
            Provider::Opencode => cmd.arg("acp"),
        };
        let mut child = cmd
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .map_err(|_| Issue::Unavailable)?;
        let mut input = child.stdin.take().ok_or(Issue::Unavailable)?;
        let mut output = BufReader::new(child.stdout.take().ok_or(Issue::Unavailable)?);
        let (tx, rx) = mpsc::sync_channel(32);
        let (write, commands) = mpsc::sync_channel::<Value>(32);
        let pipe = Self {
            child,
            output: rx,
            input: Some(write),
        };
        thread::Builder::new()
            .name("harness-input".into())
            .spawn(move || {
                for msg in commands {
                    if serde_json::to_writer(&mut input, &msg).is_err()
                        || input.write_all(b"\n").and_then(|()| input.flush()).is_err()
                    {
                        break;
                    }
                }
            })
            .map_err(|_| Issue::Unavailable)?;
        thread::Builder::new()
            .name("harness-output".into())
            .spawn(move || {
                let mut line = Vec::new();
                loop {
                    line.clear();
                    if output
                        .by_ref()
                        .take(MAX_LINE)
                        .read_until(b'\n', &mut line)
                        .is_err()
                        || !line.ends_with(b"\n")
                    {
                        break;
                    }
                    let Ok(frame) = serde_json::from_slice(&line) else {
                        break;
                    };
                    if tx.send(frame).is_err() {
                        break;
                    }
                }
            })
            .map_err(|_| Issue::Unavailable)?;
        Ok(pipe)
    }

    pub fn send(&self, frame: Value) -> Result<()> {
        self.input
            .as_ref()
            .ok_or(Issue::Unavailable)?
            .try_send(frame)
            .map_err(|_| Issue::Unavailable)
    }

    pub fn receive(&self, timeout: Duration) -> Result<Option<Value>> {
        match self.output.recv_timeout(timeout) {
            Ok(v) => Ok(Some(v)),
            Err(mpsc::RecvTimeoutError::Timeout) => Ok(None),
            Err(mpsc::RecvTimeoutError::Disconnected) => Err(Issue::Unavailable),
        }
    }
}

impl Drop for Pipe {
    fn drop(&mut self) {
        // Signal EOF before terminating a launcher (notably npm's Node shim)
        // so the real app-server can release its threads and exit normally.
        self.input.take();
        for _ in 0..12 {
            match self.child.try_wait() {
                Ok(Some(_)) => return,
                Ok(None) => thread::sleep(Duration::from_millis(20)),
                Err(_) => break,
            }
        }
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}
