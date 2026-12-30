//! OS-managed sync roots only. Never traverse a provider-supplied path.
use super::*;
use std::io::{Read, Write};
use tempfile::NamedTempFile;

const MAX: u64 = 20 * 1024 * 1024;
pub(super) const PROVIDER: &str = "同期フォルダを確認してください";
const CHANGED: &str = "競合を検出しました。次回再試行します";
type Result<T> = std::result::Result<T, &'static str>;

pub(super) fn safe_dir(path: &Path) -> bool {
    path.is_absolute() && path.parent().is_some() && !path.is_symlink() && path.is_dir()
}

pub(super) fn load(path: &Path) -> Result<String> {
    let meta = fs::symlink_metadata(path).map_err(|_| PROVIDER)?;
    let limit = if path.extension().is_some_and(|e| e == "gfd") {
        16 * 1024
    } else {
        MAX
    };
    if !meta.is_file() || meta.len() == 0 || meta.len() > limit {
        return Err(PROVIDER);
    }
    let mut bytes = String::new();
    fs::File::open(path)
        .map_err(|_| PROVIDER)?
        .take(limit + 1)
        .read_to_string(&mut bytes)
        .map_err(|_| PROVIDER)?;
    if bytes.len() as u64 != meta.len() {
        return Err(CHANGED);
    }
    Ok(bytes)
}

pub(super) fn valid_name(name: &str, extension: &str) -> bool {
    name.strip_prefix("gargantua-")
        .and_then(|s| s.strip_suffix(extension))
        .and_then(|s| s.split_once('-'))
        .is_some_and(|(vault, id)| {
            vault.len() == 32
                && vault.bytes().all(|b| b.is_ascii_hexdigit())
                && Uuid::parse_str(id).is_ok_and(|u| u.to_string() == id)
        })
}

pub(super) fn files(root: &Path, prefix: &str, filename: &str) -> Result<Vec<String>> {
    if !safe_dir(root) {
        return Err(PROVIDER);
    }
    let mut names = Vec::new();
    let extension = if filename.ends_with(".gfd") {
        ".gfd"
    } else {
        ".gcs"
    };
    for entry in fs::read_dir(root).map_err(|_| PROVIDER)? {
        let Ok(name) = entry.map_err(|_| PROVIDER)?.file_name().into_string() else {
            continue;
        };
        if valid_name(&name, extension) && name.starts_with(prefix) {
            names.push(name);
            if names.len() > 64 {
                return Err("同期ファイルが多すぎます");
            }
        }
    }
    if names.len() == 64 && !names.iter().any(|n| n == filename) {
        return Err("同期ファイルが多すぎます");
    }
    names.sort();
    Ok(names)
}

pub(super) fn save(path: &Path, payload: &str, previous: Option<&str>) -> Result<()> {
    let root = path.parent().filter(|p| safe_dir(p)).ok_or(PROVIDER)?;
    let mut tmp = NamedTempFile::new_in(root).map_err(|_| PROVIDER)?;
    tmp.write_all(payload.as_bytes()).map_err(|_| PROVIDER)?;
    tmp.as_file().sync_all().map_err(|_| PROVIDER)?;
    if let Some(expected) = previous {
        if load(path)? != expected {
            return Err(CHANGED);
        }
        tmp.persist(path).map_err(|_| PROVIDER)?;
    } else {
        tmp.persist_noclobber(path).map_err(|_| CHANGED)?;
    }
    Ok(())
}

#[derive(Default)]
pub(super) struct Report {
    pub links: pairing::Links,
    pub errors: BTreeMap<Uuid, &'static str>,
    pub library: Value,
    pub devices: Devices,
    pub device_issue: bool,
    pub homes: BTreeMap<Uuid, Value>,
}

fn exchange(
    root: &Path,
    prefix: &str,
    own: &str,
    mut params: Value,
    call: &mut impl FnMut(&'static str, Value) -> Result<Value>,
) -> Result<()> {
    let mut cards = Vec::new();
    let mut previous = None;
    for name in files(root, prefix, own)? {
        let payload = load(&root.join(&name))?;
        if name == own {
            previous = Some(payload.clone());
        }
        cards.push(json!({"fileName":name,"payload":payload}));
    }
    params["files"] = Value::Array(cards);
    let output = call("sync.files.exchange", params)?;
    if output["fileName"] != own {
        return Err(CHANGED);
    }
    if let Some(payload) = output["payload"].as_str() {
        save(&root.join(own), payload, previous.as_deref())?;
    }
    Ok(())
}

pub(super) fn cycle(
    options: &Settings,
    key: &str,
    call: &mut impl FnMut(&'static str, Value) -> Result<Value>,
) -> Result<Report> {
    let params = json!({"key":key,"sections":options.sections,
        "deviceName":options.name()});
    let identity = call("sync.identity", params.clone())?;
    let mut report = Report {
        links: pairing::Links::get(key, call)?,
        ..Report::default()
    };
    let mut targets = Vec::new();
    for folder in &options.folders {
        match report.links.exchange(&folder.path, key, call) {
            Ok(true) => targets.push(folder),
            Ok(false) => (),
            Err(reason) => {
                report.errors.insert(folder.id, reason);
                if report.links.client.is_none() {
                    targets.push(folder);
                }
            }
        }
    }
    for link in report.links.channels() {
        let mut args = params.clone();
        if let Some(id) = link {
            args["link"] = json!(id);
        }
        transfer(&targets, args, &mut report, call)?;
    }
    if identity["fileExchange"] == true {
        report.devices = Devices::from_core(call("sync.files.state", params.clone())?)?;
    }
    report.library = call("sync.library", params.clone())?;
    for home in report.library["homes"].as_array().into_iter().flatten() {
        let Ok(profile) = serde_json::from_value::<Uuid>(home["profileId"].clone()) else {
            continue;
        };
        if let Some(version) = options.approved.get(&profile)
            && home["version"] == *version
        {
            let mut args = params.clone();
            args["profileId"] = json!(profile);
            args["version"] = json!(version);
            if let Ok(data) = call("sync.home", args) {
                report.homes.insert(profile, data);
            }
        }
    }
    Ok(report)
}

fn transfer(
    targets: &[&Folder],
    params: Value,
    report: &mut Report,
    call: &mut impl FnMut(&'static str, Value) -> Result<Value>,
) -> Result<()> {
    let mut ready = Vec::new();
    let identity = call("sync.identity", params.clone())?;
    let filename = identity["fileName"].as_str().ok_or(PROVIDER)?;
    let prefix = identity["prefix"].as_str().ok_or(PROVIDER)?;
    if filename.contains(['/', '\\']) {
        return Err(PROVIDER);
    }
    for folder in targets {
        let mut collect = || -> Result<_> {
            let mut own = None;
            for name in files(&folder.path, prefix, filename)? {
                let text = load(&folder.path.join(&name))?;
                let mut input = params.clone();
                input["fileName"] = json!(&name);
                input["payload"] = Value::String(text.clone());
                let receipt = call("sync.import", input)?;
                if name == filename {
                    own = Some((text, receipt["version"].clone()));
                }
            }
            Ok(own)
        };
        match collect() {
            Ok(own) => ready.push((folder, own)),
            Err(reason) => {
                report.errors.insert(folder.id, reason);
            }
        }
    }
    if !ready.is_empty() {
        let file = call("sync.export", params.clone())?;
        if file["fileName"] != filename {
            return Err(CHANGED);
        }
        for (target, own) in &ready {
            if own.as_ref().is_some_and(|(_, v)| v == &file["version"]) {
                continue;
            }
            if let Err(reason) = save(
                &target.path.join(filename),
                file["payload"].as_str().ok_or(PROVIDER)?,
                own.as_ref().map(|(v, _)| v.as_str()),
            ) {
                report.errors.insert(target.id, reason);
            }
        }
    }
    if identity["fileExchange"] == true {
        let own = format!("{}.gfd", filename.strip_suffix(".gcs").ok_or(PROVIDER)?);
        for (target, _) in ready {
            if exchange(&target.path, prefix, &own, params.clone(), call).is_err() {
                report.device_issue = true;
            }
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reserve_a_slot_for_this_device() {
        let root = tempfile::tempdir().unwrap();
        let prefix = "gargantua-0123456789abcdef0123456789abcdef-";
        let name = |i| format!("{prefix}{}.gcs", Uuid::from_u128(i));
        for i in 1..=64 {
            fs::write(root.path().join(name(i)), b"data").unwrap();
        }
        assert!(files(root.path(), prefix, &name(65)).is_err());
        assert_eq!(files(root.path(), prefix, &name(1)).unwrap().len(), 64);
    }

    #[test]
    fn only_write_the_version_that_was_read() {
        let root = tempfile::tempdir().unwrap();
        let path = root.path().join("device.gcs");
        save(&path, "first", None).unwrap();
        assert!(save(&path, "stale", None).is_err());
        save(&path, "second", Some("first")).unwrap();
        assert!(save(&path, "stale", Some("first")).is_err());
        assert_eq!(load(&path).unwrap(), "second");
        #[cfg(unix)]
        {
            let link = root.path().join("other.gcs");
            std::os::unix::fs::symlink(&path, &link).unwrap();
            assert!(load(&link).is_err());
            assert!(save(&link, "overwritten", Some("second")).is_err());
            assert_eq!(load(&path).unwrap(), "second");
        }
    }
}
