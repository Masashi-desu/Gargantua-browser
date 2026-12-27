//! Optional per-user Windows registration. Only Windows Settings can change
//! the user's default browser. Never write to a protocol's UserChoice key.
use super::Result;
use std::path::Path;
use windows_registry::{CURRENT_USER, Key, Transaction};

const APPLICATION: &str = "Gargantua";
const PROGID: &str = "Gargantua.Browser.URL";
const CLIENT: &str = r"Software\Clients\StartMenuInternet\Gargantua";
const CLASSES: &str = r"Software\Classes\Gargantua.Browser.URL";
const REGISTERED: &str = r"Software\RegisteredApplications";
const OWNER: &str = "GargantuaExecutable";

pub fn update(exe: &Path, register: bool) -> Result<()> {
    if register && !exe.with_file_name("gargantua-host.exe").is_file() {
        return Err("Install the entire browser bundle before registering it.".into());
    }
    let executable = exe.to_str().ok_or("Unsupported executable path.")?;
    apply(CURRENT_USER, executable, register)
}

fn apply(root: &Key, executable: &str, register: bool) -> Result<()> {
    if executable.contains(['"', '%']) || executable.chars().any(char::is_control) {
        return Err("Unsupported command path.".into());
    }
    let transaction = Transaction::new()?;
    let key = |path: &str| {
        root.options()
            .transaction(&transaction)
            .create()
            .read()
            .write()
            .open(path)
    };
    let registered = key(REGISTERED)?;
    let capabilities = format!(r"{CLIENT}\Capabilities");
    if registered
        .get_string(APPLICATION)
        .is_ok_and(|existing| existing != capabilities)
    {
        return Err("Another application owns this registration.".into());
    }
    for path in [CLIENT, CLASSES] {
        let current = key(path)?;
        let empty = current.keys()?.next().is_none() && current.values()?.next().is_none();
        if (!register || !empty) && current.get_string(OWNER).as_deref() != Ok(executable) {
            return Err("Another installation owns this registration.".into());
        }
        if register {
            current.set_string(OWNER, executable)?;
        }
    }
    if register {
        let icon = format!(r#""{executable}",0"#);
        let client = key(CLIENT)?;
        client.set_string("", APPLICATION)?;
        key(&format!(r"{CLIENT}\DefaultIcon"))?.set_string("", &icon)?;
        key(&format!(r"{CLIENT}\shell\open\command"))?
            .set_string("", format!(r#""{executable}""#))?;
        let url = key(CLASSES)?;
        url.set_string("", "Gargantua Web URL")?;
        url.set_string("URL Protocol", "")?;
        key(&format!(r"{CLASSES}\DefaultIcon"))?.set_string("", &icon)?;
        key(&format!(r"{CLASSES}\shell\open\command"))?
            .set_string("", format!(r#""{executable}" --open-url "%1""#))?;
        let app = key(&capabilities)?;
        app.set_string("ApplicationName", APPLICATION)?;
        app.set_string("ApplicationDescription", "Gargantua Browser")?;
        app.set_string("ApplicationIcon", &icon)?;
        let associations = key(&format!(r"{capabilities}\URLAssociations"))?;
        for scheme in ["http", "https"] {
            associations.set_string(scheme, PROGID)?;
        }
        key(&format!(r"{capabilities}\Startmenu"))?.set_string("StartMenuInternet", APPLICATION)?;
        registered.set_string(APPLICATION, &capabilities)?;
    } else {
        registered.remove_value(APPLICATION)?;
        key(r"Software\Clients\StartMenuInternet")?.remove_tree(APPLICATION)?;
        key(r"Software\Classes")?.remove_tree(PROGID)?;
    }
    transaction.commit()?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn registration_is_scoped_to_one_installation_and_reversible() -> Result<()> {
        // Never register a real URL handler during tests.
        let scratch = format!(r"Software\Gargantua-Test-{}", uuid::Uuid::new_v4());
        let root = CURRENT_USER.create(&scratch)?;
        let result = verify(&root);
        drop(root);
        CURRENT_USER.remove_tree(&scratch)?;
        result
    }

    fn verify(root: &Key) -> Result<()> {
        let path = r"C:\Test Folder\ガルガンチュア\gargantua.exe";
        apply(root, path, true)?;
        apply(root, path, true)?;
        assert!(apply(root, r"C:\Other\gargantua.exe", false).is_err());
        let registered = root.open(REGISTERED)?.get_string(APPLICATION)?;
        let urls = root.open(format!(r"{registered}\URLAssociations"))?;
        assert_eq!(urls.get_string("https")?, PROGID);
        assert_eq!(urls.get_string("http")?, PROGID);
        assert!(urls.get_string("file").is_err());
        let command = root.open(format!(r"{CLASSES}\shell\open\command"))?;
        assert_eq!(
            command.get_string("")?,
            format!(r#""{path}" --open-url "%1""#)
        );
        drop(command);
        drop(urls);
        apply(root, path, false)?;
        assert!(root.open(CLASSES).is_err() && root.open(CLIENT).is_err());
        assert!(root.open(REGISTERED)?.get_string(APPLICATION).is_err());
        Ok(())
    }
}
