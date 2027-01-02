#![forbid(unsafe_code)]
#![cfg_attr(windows, windows_subsystem = "windows")]
mod activation;
mod cloud;
mod core;
mod dialog;
mod process;
#[cfg(windows)]
mod registration;
mod storage;

use crate::{
    core::{Browser, Effect},
    process::{Event, Host},
    storage::{StaticView, Storage},
};
use gargantua_contracts::{Fault, Request, Result as CoreResult, failure, success};
use serde_json::{Value, json};
use std::{
    collections::BTreeMap,
    env,
    error::Error,
    io,
    path::PathBuf,
    process::ExitCode,
    sync::mpsc::{self, SyncSender},
    time::Duration,
};
use uuid::Uuid;

type Result<T> = std::result::Result<T, Box<dyn Error>>;

struct Supervisor {
    browser: Browser,
    cloud: cloud::Cloud,
    home: PathBuf,
    show_hidden: bool,
    executable: PathBuf,
    hosts: BTreeMap<Uuid, Host>,
    events: SyncSender<Event>,
    failed: bool,
    selecting_profile: bool,
    confirming_deletion: bool,
}

impl Supervisor {
    fn show(&mut self, owner: Uuid, restart_allowed: bool) -> Result<()> {
        self.browser.ensure_tab(owner)?;
        if let Some(host) = self.hosts.get_mut(&owner) {
            if host.closing {
                return Err(Fault::stale().into());
            }
            host.notify("window.focus", json!({}));
            return Ok(());
        }
        let profile = self.browser.profile(owner)?;
        let host = Host::spawn(
            &self.executable,
            &self.home,
            &profile,
            self.events.clone(),
            restart_allowed,
        )?;
        self.hosts.insert(owner, host);
        self.refresh_profiles();
        Ok(())
    }
    fn refresh_profiles(&mut self) {
        for host in self.hosts.values_mut() {
            host.notify("window.changed", json!({}));
        }
    }
    fn handle(&mut self, owner: Uuid, request: Request) -> CoreResult<Value> {
        if matches!(
            request.method.as_str(),
            "profile.delete" | "profile.requestDeletion"
        ) && (self.confirming_deletion
            || self.selecting_profile
            || self.hosts.values().any(|h| h.delete_for.is_some()))
        {
            return Err(Fault::stale());
        }
        let host = self.hosts.get_mut(&owner).ok_or_else(Fault::stale)?;
        if !host.ready {
            return host.hello(&request);
        }
        if host.closing {
            return Err(Fault::stale());
        }
        let method = request.method.as_str();
        if method == "profile.requestDeletion" {
            request.validate(gargantua_runtime::now_ms())?;
            let target: Uuid = serde_json::from_value(request.params["target"].clone())?;
            if host.private || target == owner || request.params.get("profileId").is_some() {
                return Err(Fault::denied());
            }
            let profile = self.browser.profile(target)?;
            if profile.is_ephemeral {
                return Err(Fault::denied());
            }
            // The requesting host never receives or supplies the consent result.
            let instance = host.instance;
            let events = self.events.clone();
            std::thread::spawn(move || {
                let name = profile.name;
                let confirmed = dialog::confirm_deletion(target, &name);
                let _ = events.send(Event::DeletionConsent {
                    owner,
                    instance,
                    target,
                    name,
                    confirmed,
                });
            });
            self.confirming_deletion = true;
            return Ok(json!({}));
        }
        if method == "files.showHidden" {
            request.validate(gargantua_runtime::now_ms())?;
            let enabled = request.params["enabled"]
                .as_bool()
                .ok_or_else(Fault::denied)?;
            storage::set_show_hidden(&self.home, enabled).map_err(|_| Fault::unavailable())?;
            self.show_hidden = enabled;
            self.refresh_profiles();
            return Ok(json!({}));
        }
        let window = method == "window.state";
        let address = method == "address.open";
        let agents = method == "harness.open";
        let folder = method == "files.openTab";
        let edit = matches!(
            method,
            "profile.create"
                | "profile.rename"
                | "launcher.toggle"
                | "bookmark.toggle"
                | "tab.close"
                | "tab.open"
                | "files.openTab"
                | "tab.select"
                | "tab.reorder"
                | "history.clear"
                | "session.event"
                | "address.open"
        );
        if method.starts_with("cloud.") {
            request.validate(gargantua_runtime::now_ms())?;
            if host.private || request.params.get("profileId").is_some() {
                return Err(Fault::denied());
            }
            if method == "cloud.stopSharing" {
                let result = self.cloud.stop_sharing(&mut self.browser)?;
                self.refresh_profiles();
                return Ok(result);
            }
            let mut reply = self.cloud.request(owner, method, &request.params)?;
            if method == "cloud.assets" {
                reply["cache"] = host.view_cache(StaticView::Home)?;
            }
            return Ok(reply);
        }
        // Prepare the isolated file view before creating the tab so a
        // failed cache allocation cannot leave a stray empty tab behind.
        let directory_cache = folder
            .then(|| host.view_cache(StaticView::Files))
            .transpose()?;
        let mut reply = self.browser.dispatch(owner, request)?;
        if let Some(cache) = directory_cache {
            reply.data["cache"] = cache;
        }
        if window {
            reply.data["showHiddenFiles"] = json!(self.show_hidden);
        }
        if agents {
            reply.data["cache"] = host.view_cache(StaticView::Agents)?;
        }
        if address && reply.data["localPath"].is_string() {
            reply.data["cache"] = host.view_cache(StaticView::Files)?;
            return Ok(reply.data);
        }
        if !host.private {
            if window {
                reply.data["cloud"] = self.cloud.window(owner);
            }
            if edit {
                self.cloud.changed();
            }
        }
        match reply.effect {
            Effect::None => (),
            Effect::Show(target) => {
                self.show(target, true).map_err(|_| Fault::unavailable())?;
                reply.data["activated"] = json!(target);
            }
            Effect::RefreshProfiles => self.refresh_profiles(),
            Effect::Close | Effect::Delete => {
                host.closing(matches!(reply.effect, Effect::Delete).then_some(owner));
                reply.data = json!({"close":true});
            }
        }
        Ok(reply.data)
    }
    fn erase_profile(&mut self, target: Uuid) -> Result<()> {
        Storage::erase(&self.home, target)?;
        self.browser.delete(target)?;
        self.cloud.changed();
        self.refresh_profiles();
        Ok(())
    }
    fn remove_other(
        &mut self,
        owner: Uuid,
        instance: Uuid,
        target: Uuid,
        name: &str,
    ) -> Result<()> {
        // Recheck the origin and target after the asynchronous OS prompt.
        if !self
            .hosts
            .get(&owner)
            .is_some_and(|h| h.instance == instance && !h.closing && !h.private)
        {
            return Ok(());
        }
        let profile = self.browser.profile(target)?;
        if target == owner || profile.is_ephemeral || profile.name != name {
            return Err(Fault::stale().into());
        }
        if let Some(host) = self.hosts.get_mut(&target) {
            if !host.ready || host.closing {
                return Err(Fault::stale().into());
            }
            host.notify("window.close", json!({}));
            host.closing(Some(owner));
            return Ok(());
        }
        self.erase_profile(target)
    }
    fn select_profile(&mut self) -> Result<()> {
        let choices = dialog::choices(self.browser.profiles()?);
        let events = self.events.clone();
        std::thread::spawn(move || {
            let _ = events.send(Event::ProfileSelected(dialog::choose_profile(&choices)));
        });
        self.selecting_profile = true;
        Ok(())
    }
    fn event(&mut self, event: Event) {
        let (owner, instance, request) = match event {
            Event::Activate(open, ack) => {
                let result = self
                    .browser
                    .activate(open)
                    .map_err(Into::into)
                    .and_then(|owner| self.show(owner, true));
                let _ = ack.send(result.is_ok());
                return;
            }
            Event::ProfileSelected(choice) => {
                self.selecting_profile = false;
                if let Some(id) = choice
                    && self.browser.profile(id).is_ok_and(|p| !p.is_ephemeral)
                    && self.show(id, true).is_err()
                {
                    self.failed = true;
                }
                return;
            }
            Event::DeletionConsent {
                owner,
                instance,
                target,
                name,
                confirmed,
            } => {
                self.confirming_deletion = false;
                if confirmed
                    && self.remove_other(owner, instance, target, &name).is_err()
                    && let Some(host) = self.hosts.get_mut(&owner)
                {
                    host.notify("error.Unavailable", json!({}));
                }
                return;
            }
            Event::Request(owner, instance, request) => (owner, instance, Some(request)),
            Event::Disconnected(owner, instance) => (owner, instance, None),
        };
        let Some(host) = self
            .hosts
            .get_mut(&owner)
            .filter(|h| h.instance == instance)
        else {
            return;
        };
        let Some(request) = request else {
            host.disconnected();
            return;
        };
        let id = request.id;
        let response = match self.handle(owner, request) {
            Ok(data) => success(id, data),
            Err(error) => failure(Some(id), &error),
        };
        if let Some(host) = self.hosts.get_mut(&owner) {
            host.send(response);
        }
    }
    fn reap(&mut self) -> Result<()> {
        let mut finished = Vec::new();
        for (&owner, host) in &mut self.hosts {
            if let Some(status) = host.exited()? {
                finished.push((owner, status));
            }
        }
        for (owner, status) in finished {
            let Some(host) = self.hosts.remove(&owner) else {
                continue;
            };
            self.browser.release_host(owner)?;
            if host.private {
                drop(host);
                self.browser.delete(owner)?;
                self.cloud.changed();
                self.refresh_profiles();
            } else if let Some(requester) = host.delete_for {
                // Wait for CEF and its helpers to release the data directory.
                drop(host);
                if let Err(error) = self.erase_profile(owner) {
                    // Returning from the supervisor would close unrelated windows too.
                    eprintln!("Gargantua profile removal failed: {error}");
                    if let Some(origin) = self.hosts.get_mut(&requester) {
                        origin.notify("error.Unavailable", json!({}));
                    } else {
                        self.failed = true;
                    }
                } else if requester == owner {
                    self.select_profile()?;
                }
            } else if !status.success() || !host.ready {
                eprintln!("Gargantua engine host exited: {status}");
                if host.ready && !host.closing && host.restart_allowed {
                    drop(host);
                    self.show(owner, false)?;
                } else {
                    self.failed = true;
                }
            }
        }
        Ok(())
    }
}

fn run() -> Result<ExitCode> {
    let mut args = env::args_os().skip(1).peekable();
    #[cfg(windows)]
    if args.len() == 1
        && let Some(mode @ ("--register-browser" | "--unregister-browser")) =
            args.peek().and_then(|s| s.to_str())
    {
        registration::update(&env::current_exe()?, mode == "--register-browser")?;
        return Ok(ExitCode::SUCCESS);
    }
    let from_shell = args.peek().is_some_and(|arg| arg == "--open-url");
    if from_shell {
        args.next();
        if args.len() != 1 {
            return Err("Expected one HTTP(S) URL.".into());
        }
    }
    let explicit = if !from_shell && args.peek().is_some_and(|arg| arg == "--profile") {
        args.next();
        Some(
            args.next()
                .and_then(|v| v.into_string().ok())
                .and_then(|s| Uuid::parse_str(&s).ok())
                .ok_or_else(|| io::Error::other("Expected a profile UUID."))?,
        )
    } else {
        None
    };
    let url = args
        .next()
        .map(|v| {
            v.into_string()
                .map_err(|_| io::Error::other("The URL must be UTF-8."))
        })
        .transpose()?;
    if args.next().is_some() {
        return Err("Usage: gargantua [--profile UUID] [https://example.org/]".into());
    }
    if let Some(url) = url.as_deref() {
        gargantua_domain::web_url(url)?;
    }
    let executable = env::current_exe()?.with_file_name(if cfg!(windows) {
        "gargantua-host.exe"
    } else {
        "gargantua-host"
    });
    if !executable.is_file() || executable.is_symlink() {
        return Err("Missing Gargantua browser host.".into());
    }
    let home = storage::home()?;
    let open = activation::Open {
        profile: explicit,
        url,
    };
    let mut browser = match Browser::open(Some(&home.join("Browser.sqlite3"))) {
        Ok(browser) => browser,
        Err(error) if error.kind == "RootBusy" => {
            activation::forward(&home, open)?;
            return Ok(ExitCode::SUCCESS);
        }
        Err(error) => return Err(error.into()),
    };
    Storage::reap(&home)?;
    let profile = browser.activate(open)?;
    let (events, rx) = mpsc::sync_channel(128);
    let mut service = Supervisor {
        browser,
        cloud: cloud::Cloud::open(&home),
        show_hidden: storage::show_hidden(&home),
        home,
        executable,
        events,
        hosts: BTreeMap::new(),
        failed: false,
        selecting_profile: false,
        confirming_deletion: false,
    };
    let _activation = activation::listen(&service.home, service.events.clone())?;
    service.show(profile, true)?;
    while !service.hosts.is_empty() || service.selecting_profile {
        if let Ok(event) = rx.recv_timeout(Duration::from_millis(100)) {
            service.event(event);
        }
        if service.cloud.tick(&mut service.browser) {
            service.refresh_profiles();
        }
        service.reap()?;
    }
    Ok(if service.failed {
        ExitCode::FAILURE
    } else {
        ExitCode::SUCCESS
    })
}

fn main() -> ExitCode {
    match run() {
        Ok(code) => code,
        Err(error) => {
            eprintln!("Gargantua: {error}");
            ExitCode::FAILURE
        }
    }
}
