//! A fresh install is an explicit local PC action, never part of detection,
//! opening the tab, connecting a peer, or updating an existing install.
//! Review the official bootstrap files before updating the pins. A changed
//! script must fall back to the vendor instructions, never execute unchecked.
use super::*;
use sha2::{Digest, Sha256};
use std::ffi::OsString;

fn source(provider: Provider) -> (&'static str, &'static str) {
    match provider {
        Provider::Opencode => (
            "https://opencode.ai/v2/install",
            "46db1938207f40fa82c49e5c3ea55e774e3fc684eda4f0567a3e8b4ee036397b",
        ),
        #[cfg(unix)]
        Provider::Codex => (
            "https://chatgpt.com/codex/install.sh",
            "a1b306ce2341477eb7d1394055936020e2e1e2889ef02381b2265b57b37b991d",
        ),
        #[cfg(unix)]
        Provider::Grok => (
            "https://x.ai/cli/install.sh",
            "ccec6470ae378051141a8f4860b1a9d59c5b2d97950e94307bee1ab6759cd304",
        ),
        #[cfg(windows)]
        Provider::Codex => (
            "https://chatgpt.com/codex/install.ps1",
            "1a0fedbf69ff4dc63d8e34d688afc8b7de67c3003ed9ea9783495fc8c08835bd",
        ),
        #[cfg(windows)]
        Provider::Grok => (
            "https://x.ai/cli/install.ps1",
            "a0d2b28e1d7b2156177a78f913485728d56234585f620cf0f8c72c4dc39190a4",
        ),
    }
}

fn verify(provider: Provider, body: &[u8]) -> Result<()> {
    use std::fmt::Write;
    let mut hex = String::new();
    for byte in Sha256::digest(body) {
        let _ = write!(hex, "{byte:02x}");
    }
    if hex != source(provider).1 {
        return Err(Problem::Verification);
    }
    Ok(())
}

#[cfg(unix)]
fn tools(provider: Provider) -> Result<(PathBuf, PathBuf, OsString)> {
    let shell = match provider {
        Provider::Codex => "/bin/sh",
        Provider::Grok | Provider::Opencode => "/bin/bash",
    };
    Ok((
        "/usr/bin/curl".into(),
        shell.into(),
        "/usr/bin:/bin:/usr/sbin:/sbin".into(),
    ))
}
#[cfg(windows)]
fn tools(_: Provider) -> Result<(PathBuf, PathBuf, OsString)> {
    let root = env::var_os("SystemRoot")
        .map(PathBuf::from)
        .filter(|p| p.is_absolute())
        .ok_or(Problem::Failed)?;
    let system = root.join("System32");
    let ps = system.join("WindowsPowerShell/v1.0");
    let paths = env::join_paths([&system, &root, &ps]).map_err(|_| Problem::Failed)?;
    Ok((system.join("curl.exe"), ps.join("powershell.exe"), paths))
}

pub(super) fn install(provider: Provider, cancelled: &dyn Fn() -> bool) -> Result<()> {
    let home = env::home_dir().ok_or(Problem::Failed)?;
    #[cfg(windows)]
    if provider.uses_opencode() {
        let local = env::var_os("LOCALAPPDATA")
            .map(PathBuf::from)
            .filter(|p| p.is_absolute())
            .ok_or(Problem::Failed)?;
        let mut cmd = Command::new(local.join("Microsoft/WindowsApps/winget.exe"));
        let (_, _, paths) = tools(provider)?;
        rpc::environment(&mut cmd, &home, &paths);
        cmd.args([
            "install",
            "--exact",
            "--id",
            "Anomaly.OpenCode",
            "--source",
            "winget",
            "--disable-interactivity",
        ]);
        return if execute(cmd, 600, 0, cancelled)?.0 {
            Ok(())
        } else {
            Err(Problem::Failed)
        };
    }
    let (curl, shell, paths) = tools(provider)?;
    let mut fetch = Command::new(curl);
    rpc::environment(&mut fetch, &home, &paths);
    fetch.args([
        "--disable",
        "--fail",
        "--silent",
        "--location",
        "--proto",
        "=https",
        "--proto-redir",
        "=https",
        "--max-redirs",
        "4",
        "--max-time",
        "45",
        source(provider).0,
    ]);
    let (ok, body) = execute(fetch, 50, 256 * 1024, cancelled)?;
    if !ok {
        return Err(Problem::Failed);
    }
    verify(provider, &body)?;

    // Run exactly the checked bytes in a new private directory. No shell
    // interpolation, untrusted arguments, profile, or privilege elevation.
    let dir = tempfile::tempdir().map_err(|_| Problem::Failed)?;
    let script = dir.path().join(if cfg!(windows) {
        "install.ps1"
    } else {
        "install.sh"
    });
    std::fs::write(&script, body).map_err(|_| Problem::Failed)?;
    let mut cmd = Command::new(shell);
    rpc::environment(&mut cmd, &home, &paths);
    cmd.current_dir(dir.path())
        .env("CODEX_NON_INTERACTIVE", "1");
    #[cfg(windows)]
    cmd.args(["-NoProfile", "-NonInteractive", "-File"]);
    cmd.arg(script);
    if provider.uses_opencode() {
        cmd.arg("--no-modify-path").env("SHELL", "/bin/sh");
    }
    if !execute(cmd, 600, 0, cancelled)?.0 {
        return Err(Problem::Failed);
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn a_changed_installer_is_refused() {
        for p in [Provider::Codex, Provider::Grok, Provider::Opencode] {
            assert!(matches!(
                verify(p, b"unexpected"),
                Err(Problem::Verification)
            ));
            assert!(source(p).0.starts_with("https://"));
        }
    }
}
