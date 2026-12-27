use gargantua_contracts::{Fault, Result};
use gargantua_store::{Collection::*, Filter, Store, Zone};
use serde_json::{Value, json};
use uuid::Uuid;

#[test]
fn one_writer_private_isolation_and_restart() -> Result<()> {
    let root = tempfile::tempdir().unwrap();
    let file = root.path().join("browser.db");
    let durable = Uuid::new_v4();
    let private = Uuid::new_v4();
    let operation = Uuid::new_v4();
    let hidden = Uuid::new_v4();
    let mut store = Store::open(Some(&file))?;
    assert!(matches!(
        Store::open(Some(&file)),
        Err(Fault {
            kind: "RootBusy",
            ..
        })
    ));
    store.transact(|db| {
        db.put(Profiles, &json!({"id":durable,"name":"Durable"}))?;
        db.save_operation(operation, b"first", &json!(durable), 1)
    })?;
    store.transact(|db| {
        db.put(
            Profiles,
            &json!({"id":private,"name":"Private marker","isEphemeral":true}),
        )?;
        assert_eq!(db.zone(private)?, Zone::Private);
        db.save_operation(hidden, b"second", &json!("Private marker"), 2)
    })?;
    store.transact(|db| {
        assert_eq!(db.list::<Value>(Profiles, Filter::All)?.len(), 2);
        assert!(
            db.put(Profiles, &json!({"id":private,"name":"Private marker"}))
                .is_err()
        );
        Ok(())
    })?;
    drop(store);
    let content = std::fs::read(&file).unwrap();
    assert!(!content.windows(14).any(|w| w == b"Private marker"));
    Store::open(Some(&file))?.transact(|db| {
        assert_eq!(db.list::<Value>(Profiles, Filter::All)?.len(), 1);
        assert!(db.get::<Value>(Profiles, private)?.is_none());
        assert!(db.find_operation(hidden, None, 3)?.is_none());
        assert_eq!(
            db.find_operation(operation, Some(b"first"), 3)?,
            Some(json!(durable))
        );
        assert!(db.find_operation(operation, Some(b"other"), 3).is_err());
        assert!(db.find_operation(operation, None, 86_400_002)?.is_none());
        assert_eq!(db.configuration()?["journalMode"], "delete");
        Ok(())
    })
}
#[cfg(unix)]
#[test]
fn refuses_linked_and_writable_databases_or_writer_locks() {
    use std::os::unix::fs::{PermissionsExt, symlink};
    for suffix in ["", ".writer"] {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("core.db");
        let target = dir.path().join(format!("core.db{suffix}"));
        let other = dir.path().join("unrelated");
        std::fs::write(&other, b"preserve").unwrap();
        symlink(&other, &target).unwrap();
        assert!(matches!(
            Store::open(Some(&path)),
            Err(Fault { kind: "Denied", .. })
        ));
        std::fs::remove_file(&target).unwrap();
        std::fs::hard_link(&other, &target).unwrap();
        assert!(matches!(
            Store::open(Some(&path)),
            Err(Fault { kind: "Denied", .. })
        ));
        std::fs::remove_file(&target).unwrap();
        std::fs::write(&target, b"").unwrap();
        std::fs::set_permissions(&target, std::fs::Permissions::from_mode(0o666)).unwrap();
        assert!(matches!(
            Store::open(Some(&path)),
            Err(Fault { kind: "Denied", .. })
        ));
        assert_eq!(std::fs::read(&other).unwrap(), b"preserve");
    }
}

#[test]
fn rollback_and_foreign_keys() -> Result<()> {
    let mut db = Store::open(None)?;
    let id = Uuid::new_v4();
    let win = Uuid::new_v4();
    let result = db.transact(|v| {
        v.put(Profiles, &json!({"id":id,"name":"Work"}))?;
        v.put(
            Tabs,
            &json!({"id":Uuid::new_v4(),"windowID":win,"profileID":id,"updatedAt":1}),
        )
    });
    assert!(result.is_err());
    db.transact(|v| {
        assert!(v.get::<Value>(Profiles, id)?.is_none());
        let info = v.overview(id)?;
        assert!(
            info["foreignKeys"]
                .as_array()
                .unwrap()
                .iter()
                .any(|key| key["sourceTableID"] == "main.bookmarks"
                    && key["targetTableID"] == "main.bookmarks")
        );
        Ok(())
    })
}
#[test]
fn rejects_unknown_schema_without_replacing_it() {
    let root = tempfile::tempdir().unwrap();
    let file = root.path().join("newer.db");
    rusqlite::Connection::open(&file)
        .unwrap()
        .execute_batch("CREATE TABLE other(id); PRAGMA user_version=99;")
        .unwrap();
    let original = std::fs::read(&file).unwrap();
    assert!(matches!(
        Store::open(Some(&file)),
        Err(Fault {
            kind: "IncompatibleStore",
            ..
        })
    ));
    assert_eq!(std::fs::read(&file).unwrap(), original);
}
