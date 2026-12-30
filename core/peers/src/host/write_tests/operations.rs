use super::*;

fn item(s: &Share, names: &[&str]) -> Query {
    let (name, parent) = names.split_last().unwrap();
    let Page::Directory { entries, .. } = respond(&s.roots, PHONE, s.query(parent)) else {
        panic!()
    };
    let entry = entries.into_iter().find(|e| e.name == *name).unwrap();
    assert!(entry.version.is_some());
    Query {
        version: entry.version,
        ..s.query(names)
    }
}

fn target(share: Uuid, names: &[&str]) -> Destination {
    Destination {
        share,
        parts: names.iter().map(|n| n.to_string()).collect(),
    }
}

fn rename(name: &str) -> WriteRequest {
    WriteRequest::Rename {
        transfer: Uuid::new_v4(),
        name: name.into(),
    }
}

fn copy(share: Uuid, names: &[&str]) -> WriteRequest {
    WriteRequest::Copy {
        transfer: Uuid::new_v4(),
        destination: target(share, names),
    }
}

fn relocation(share: Uuid, names: &[&str]) -> WriteRequest {
    WriteRequest::Move {
        transfer: Uuid::new_v4(),
        destination: target(share, names),
    }
}

fn additional(s: &mut Share, path: &Path, peer: PublicKey, permission: Permission) -> Uuid {
    let id = Uuid::new_v4();
    let mut root = Root::new(peer, Some(path)).unwrap();
    root.permission = permission;
    s.roots.insert(id, Arc::new(root));
    id
}

#[test]
fn names_and_stale_selections_are_checked_before_writing() {
    let mut s = Share::new(Permission::ReadWrite);
    fs::write(s.path().join("a"), b"first").unwrap();
    fs::write(s.path().join("b"), b"second").unwrap();
    let q = item(&s, &["a"]);
    for bad in [".env", "a/b", "..", "id_ed25519", ""] {
        assert!(matches!(s.write(&q, rename(bad)), Page::Denied));
        assert!(matches!(s.write(&q, copy(s.id, &[bad])), Page::Denied));
    }
    for action in [rename("b"), copy(s.id, &["b"]), relocation(s.id, &["b"])] {
        assert!(matches!(s.write(&q, action), Page::Exists));
    }
    assert_eq!(fs::read(s.path().join("b")).unwrap(), b"second");
    assert!(matches!(
        s.write(&s.query(&["a"]), rename("c")),
        Page::Denied
    ));
    fs::write(s.path().join("a"), b"someone else's revision").unwrap();
    assert!(matches!(s.write(&q, rename("c")), Page::Changed));
    assert!(matches!(s.write(&q, copy(s.id, &["c"])), Page::Changed));
    assert!(matches!(
        s.write(&q, relocation(s.id, &["c"])),
        Page::Changed
    ));
    assert!(!s.path().join("c").exists());
    let root = Query { parts: vec![], ..q };
    assert!(matches!(s.write(&root, rename("root")), Page::Denied));
}

#[test]
fn both_grants_are_authorized_and_directories_cannot_contain_themselves() {
    let mut s = Share::new(Permission::ReadWrite);
    let tree = s.path().join("tree");
    fs::create_dir_all(tree.join("empty")).unwrap();
    fs::write(tree.join("note"), b"text").unwrap();
    let dest = s.home.path().join("Destination");
    fs::create_dir(&dest).unwrap();
    let other = additional(&mut s, &dest, [2; 32], Permission::ReadWrite);
    let read_only = additional(&mut s, &dest, PHONE, Permission::Read);
    let nested = additional(&mut s, &tree, PHONE, Permission::ReadWrite);
    let out = additional(&mut s, &dest, PHONE, Permission::ReadWrite);
    let q = item(&s, &["tree"]);
    assert!(matches!(s.write(&q, copy(other, &["test"])), Page::Denied));
    assert!(matches!(
        s.write(&q, relocation(read_only, &["test"])),
        Page::ReadOnly
    ));
    assert!(matches!(
        s.write(&q, copy(nested, &["self"])),
        Page::InsideSource
    ));
    assert!(matches!(
        s.write(&q, relocation(s.id, &["tree", "empty", "self"])),
        Page::InsideSource
    ));
    assert!(matches!(
        s.write(&q, copy(out, &["複製"])),
        Page::Written { .. }
    ));
    assert!(dest.join("複製/empty").is_dir());
    assert_eq!(fs::read(dest.join("複製/note")).unwrap(), b"text");
    assert!(matches!(
        s.write(&q, relocation(out, &["移動"])),
        Page::Written { .. }
    ));
    assert!(!tree.exists());
    assert_eq!(fs::read(dest.join("移動/note")).unwrap(), b"text");
    let read = Query {
        share: Some(read_only),
        ..s.query(&["移動", "note"])
    };
    let read = Query {
        version: Some(s.version(&read)),
        ..read
    };
    assert!(matches!(s.write(&read, rename("other")), Page::ReadOnly));
    assert!(matches!(
        s.write(&read, copy(s.id, &["safe"])),
        Page::Written { .. }
    ));
    assert_eq!(fs::read(s.path().join("safe")).unwrap(), b"text");
}

#[cfg(target_os = "macos")]
#[test]
fn finder_layout_does_not_block_renaming_and_stays_private() {
    let mut s = Share::new(Permission::ReadWrite);
    let folder = s.path().join("Photos");
    fs::create_dir(&folder).unwrap();
    fs::write(folder.join(".DS_Store"), b"layout").unwrap();
    let q = item(&s, &["Photos"]);
    assert!(matches!(
        s.write(&q, copy(s.id, &["Copy"])),
        Page::Written { .. }
    ));
    assert!(!s.path().join("Copy/.DS_Store").exists());
    assert!(matches!(s.write(&q, rename("Album")), Page::Written { .. }));
    assert_eq!(
        fs::read(s.path().join("Album/.DS_Store")).unwrap(),
        b"layout"
    );
}

#[test]
fn protected_children_cannot_be_moved_or_included_in_a_copy() {
    let mut s = Share::new(Permission::ReadWrite);
    let folder = s.path().join("folder");
    fs::create_dir(&folder).unwrap();
    fs::write(folder.join(".secret"), b"private").unwrap();
    fs::write(folder.join("ok"), b"public").unwrap();
    #[cfg(unix)]
    std::os::unix::fs::symlink(s.home.path(), folder.join("link")).unwrap();
    let q = item(&s, &["folder"]);
    assert!(matches!(
        s.write(&q, rename("another")),
        Page::ProtectedContents
    ));
    assert!(matches!(
        s.write(&q, copy(s.id, &["visible"])),
        Page::Written { .. }
    ));
    assert_eq!(fs::read_dir(s.path().join("visible")).unwrap().count(), 1);
    assert_eq!(fs::read(s.path().join("visible/ok")).unwrap(), b"public");
    assert!(folder.join(".secret").exists());
}

#[test]
fn a_copy_is_private_until_commit_and_cleaned_on_abort_collision_or_revocation() {
    let mut s = Share::new(Permission::ReadWrite);
    let file = fs::File::create(s.path().join("source")).unwrap();
    file.set_len((BLOCK * 17) as u64).unwrap();
    drop(file);
    let dest = s.home.path().join("target");
    fs::create_dir(&dest).unwrap();
    let out = additional(&mut s, &dest, PHONE, Permission::ReadWrite);
    let q = item(&s, &["source"]);
    let action = copy(out, &["copied"]);
    let transfer = action.operation().unwrap();
    let first = |s: &mut Share| {
        assert!(matches!(
            s.write(&q, action.clone()),
            Page::Working { offset: 1 }
        ));
        assert!(!dest.join("copied").exists());
    };
    first(&mut s);
    assert!(matches!(
        s.write(&q, WriteRequest::Abort { transfer }),
        Page::Written { .. }
    ));
    assert_eq!(fs::read_dir(&dest).unwrap().count(), 0);
    first(&mut s);
    fs::write(dest.join("copied"), b"late").unwrap();
    let next = Query {
        offset: 1,
        ..q.clone()
    };
    assert!(matches!(s.write(&next, action.clone()), Page::Exists));
    assert_eq!(fs::read(dest.join("copied")).unwrap(), b"late");
    fs::remove_file(dest.join("copied")).unwrap();
    first(&mut s);
    s.roots.remove(&out);
    s.pending.retain(&s.roots);
    assert_eq!(fs::read_dir(&dest).unwrap().count(), 0);
    assert!(matches!(s.write(&next, action.clone()), Page::Denied));
    assert!(s.path().join("source").exists());
}
