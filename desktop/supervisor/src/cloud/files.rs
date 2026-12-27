//! OS-managed sync roots only. Never traverse a provider-supplied path.
use super::*;
use std::io::{Read, Write};
use tempfile::NamedTempFile;

const MAX: u64 = 20 * 1024 * 1024;
const PROVIDER: &str = "同期フォルダを確認してください";
const CHANGED: &str = "競合を検出しました。次回再試行します";
type Result<T> = std::result::Result<T, &'static str>;

pub(super) fn safe_dir(path: &Path) -> bool {
    path.is_absolute() && path.parent().is_some() && !path.is_symlink() && path.is_dir()
}

fn load(path: &Path) -> Result<String> {
    let meta = fs::symlink_metadata(path).map_err(|_| PROVIDER)?;
    if !meta.is_file() || meta.len() == 0 || meta.len() > MAX {
        return Err(PROVIDER);
    }
    let mut bytes = String::new();
    fs::File::open(path)
        .map_err(|_| PROVIDER)?
        .take(MAX + 1)
        .read_to_string(&mut bytes)
        .map_err(|_| PROVIDER)?;
    if bytes.len() as u64 != meta.len() {
        return Err(CHANGED);
    }
    Ok(bytes)
}

fn files(root: &Path, prefix: &str, filename: &str) -> Result<Vec<String>> {
    if !safe_dir(root) {
        return Err(PROVIDER);
    }
    let mut names = Vec::new();
    let mut other = false;
    for entry in fs::read_dir(root).map_err(|_| PROVIDER)? {
        let Ok(name) = entry.map_err(|_| PROVIDER)?.file_name().into_string() else {
            continue;
        };
        if let Some(suffix) = name
            .strip_prefix("gargantua-")
            .and_then(|s| s.strip_suffix(".gcs"))
            && let Some((vault, id)) = suffix.split_once('-')
            && vault.len() == 32
            && vault.bytes().all(|b| b.is_ascii_hexdigit())
            && Uuid::parse_str(id).is_ok_and(|u| u.to_string() == id)
        {
            if name.starts_with(prefix) {
                names.push(name);
                if names.len() > 64 {
                    return Err("同期ファイルが多すぎます");
                }
            } else {
                other = true;
            }
        }
    }
    if names.is_empty() && other {
        return Err("別の同期キーのファイルがあります");
    }
    if names.len() == 64 && !names.iter().any(|n| n == filename) {
        return Err("同期ファイルが多すぎます");
    }
    names.sort();
    Ok(names)
}

fn save(path: &Path, payload: &str, previous: Option<&str>) -> Result<()> {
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
    pub errors: BTreeMap<Uuid, &'static str>,
    pub library: Value,
    pub homes: BTreeMap<Uuid, Value>,
}

pub(super) fn cycle(
    options: &Settings,
    key: &str,
    call: &mut impl FnMut(&'static str, Value) -> Result<Value>,
) -> Result<Report> {
    let mut report = Report::default();
    let mut ready = Vec::new();
    let params = json!({"key":key,"sections":options.sections,
        "deviceName":format!("{} {}", if cfg!(windows){"Windows"}else{"Linux"}, &options.device.to_string()[..4])});
    let identity = call("sync.identity", params.clone())?;
    let filename = identity["fileName"].as_str().ok_or(PROVIDER)?;
    let prefix = identity["prefix"].as_str().ok_or(PROVIDER)?;
    if filename.contains(['/', '\\']) {
        return Err(PROVIDER);
    }
    for folder in &options.folders {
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
        for (target, own) in ready {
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
