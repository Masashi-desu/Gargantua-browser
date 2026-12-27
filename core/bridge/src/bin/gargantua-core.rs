#![forbid(unsafe_code)]
use gargantua_bridge::transport::serve;
use std::{
    env,
    io::{self, IsTerminal},
    path::PathBuf,
    process::ExitCode,
};

fn main() -> ExitCode {
    let mut args = env::args_os().skip(1);
    let path = match args.next().as_deref().and_then(|s| s.to_str()) {
        Some("--memory") => None,
        Some("--database") => match args.next().map(PathBuf::from).filter(|p| p.is_absolute()) {
            Some(p) => Some(p),
            None => return ExitCode::from(64),
        },
        _ => return ExitCode::from(64),
    };
    if args.next().is_some() || io::stdin().is_terminal() || io::stdout().is_terminal() {
        return ExitCode::from(64);
    }
    if serve(path.as_deref(), io::stdin().lock(), io::stdout().lock()).is_err() {
        return ExitCode::FAILURE;
    }
    ExitCode::SUCCESS
}
