//! Native prompts run outside the browser host. Data travels only over the
//! helper's anonymous pipes, including profile labels and the user's choice.
use gargantua_contracts::Profile;
use std::{
    io::{self, Write},
    process::{Command, Output, Stdio},
};
use uuid::Uuid;

pub(crate) fn run(action: &str, input: &str) -> io::Result<Output> {
    let exe = std::env::current_exe()?.with_file_name(if cfg!(windows) {
        "gargantua-sync.exe"
    } else {
        "gargantua-sync"
    });
    if !exe.is_file() || exe.is_symlink() {
        return Err(io::Error::other("Missing native dialog helper"));
    }
    let mut command = Command::new(exe);
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        command.creation_flags(0x08000000); // CREATE_NO_WINDOW (the helper uses native dialogs)
    }
    let mut process = command
        .arg(action)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()?;
    let write = writeln!(process.stdin.take().expect("piped stdin"), "{input}");
    let output = process.wait_with_output()?;
    write?;
    Ok(output)
}

fn label(id: Uuid, name: &str) -> String {
    let clean: String = name.chars().filter(|c| !c.is_control()).take(80).collect();
    format!("{} · {}", clean, &id.to_string()[..8])
}

pub(crate) fn confirm_deletion(id: Uuid, name: &str) -> bool {
    let message = format!(
        "「{}」のウィンドウを閉じ、このプロフィールとこの端末に保存された閲覧データを削除しますか？",
        label(id, name)
    );
    run("confirm-profile-deletion", &message).is_ok_and(|o| o.status.success())
}

pub(crate) fn choices(profiles: Vec<Profile>) -> Vec<(Uuid, String)> {
    profiles
        .into_iter()
        .filter(|p| !p.is_ephemeral)
        .map(|p| (p.id, label(p.id, &p.name)))
        .collect()
}

pub(crate) fn choose_profile(choices: &[(Uuid, String)]) -> Option<Uuid> {
    let input = choices
        .iter()
        .map(|(_, name)| name.as_str())
        .collect::<Vec<_>>()
        .join("\n");
    let output = run("choose-profile", &input).ok()?;
    if !output.status.success() {
        return None;
    }
    // Resolve the index against the original list even if profiles changed.
    let index = std::str::from_utf8(&output.stdout)
        .ok()?
        .parse::<usize>()
        .ok()?;
    choices.get(index).map(|(id, _)| *id)
}
