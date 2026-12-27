use super::*;

impl Replica<'_> {
    // Remove-wins for immutable entity IDs. Tab groups and the per-profile
    // home slot may deliberately be filled again. Ties between independent
    // edits have the same ordering on every platform, even after clock skew.
    fn accepts(&self, r: &Record, hash: Option<&String>) -> Result<bool> {
        let k = r.key;
        if !self.sections.contains(&k.kind)
            || self.retired(k.profile) && k.kind != Kind::Profile
            || self.local_only.contains(&k)
            || self.local_only.contains(&Key::profile(k.profile))
            || (k.kind == Kind::Tabs && k.id == self.ledger.device)
        {
            return Ok(false);
        }
        let Some(local) = self.marks.get(&k) else {
            return Ok(true);
        };
        if r.stamp == local.stamp {
            if local.hash.as_ref() != hash {
                return Err(invalid());
            }
            return Ok(false);
        }
        if !k.removable() && hash.is_none() != local.hash.is_none() {
            return Ok(hash.is_none());
        }
        Ok(r.stamp > local.stamp)
    }
    pub(super) fn merge(&mut self, ctx: &Context<'_>, file: Wire) -> Result<()> {
        let mut bookmarks = BTreeSet::new();
        let mut erased_history = BTreeSet::new();
        for r in file.records {
            let key = r.key;
            let hash = r.data.as_ref().map(Body::fingerprint).transpose()?;
            self.ledger.clock = self.ledger.clock.max(r.stamp.clock);
            if !self.accepts(&r, hash.as_ref())? {
                continue;
            }
            let mut saved = None;
            match r.data {
                Some(Body::Profile(identity)) => {
                    if let Some(defaults) = ctx.receive_profile(key.profile, identity)? {
                        self.ledger
                            .initial_preferences
                            .insert(key.profile, defaults);
                    }
                }
                Some(Body::Settings(prefs)) => {
                    self.ledger.initial_preferences.remove(&key.profile);
                    let mut p = ctx.profile(key.profile)?;
                    let chosen = ctx.sync_engine(&prefs.engine, &p)?;
                    if chosen == prefs.engine {
                        self.ledger.engines.remove(&p.id);
                    } else {
                        self.ledger.engines.insert(
                            p.id,
                            EngineOverride {
                                desired: prefs.engine.clone(),
                                fallback: chosen.clone(),
                            },
                        );
                    }
                    p.preferred_engine = chosen;
                    prefs.apply(&mut p);
                    p.updated_at = now_ms() as f64;
                    ctx.db.put(Profiles, &p)?;
                }
                Some(Body::History(h)) => ctx.db.put(History, &h)?,
                Some(Body::Favorites(f)) => ctx.db.put(Launcher, &f)?,
                Some(Body::Bookmarks(b)) => {
                    ctx.db.put(Bookmarks, &b)?;
                    bookmarks.insert(key.profile);
                }
                Some(body @ (Body::Home(_) | Body::Tabs(_))) => saved = Some(body),
                None => {
                    // Deleting a profile on another device retires the ID but
                    // must not destroy this device's web data, permissions or
                    // running windows. Never republish its children.
                    let table = match key.kind {
                        Kind::Favorites => Some(Launcher),
                        Kind::History => Some(History),
                        Kind::Bookmarks => Some(Bookmarks),
                        _ => None,
                    };
                    if let Some(table) = table
                        && let Some(row) = ctx.db.get::<Value>(table, key.id)?
                    {
                        if decode::<Uuid>(&row["profileID"])? != key.profile {
                            return Err(Fault::denied());
                        }
                        ctx.db.delete(table, key.id)?;
                        if table == History {
                            erased_history.insert(key.profile);
                        }
                        if table == Bookmarks {
                            bookmarks.insert(key.profile);
                        }
                    }
                }
            }
            self.marks.insert(
                key,
                Mark {
                    key,
                    stamp: r.stamp,
                    hash,
                    saved,
                },
            );
        }
        for profile in erased_history {
            ctx.db.retire_history_receipts(profile)?;
        }
        for profile in bookmarks {
            self.repair_folders(ctx.db, profile)?;
        }
        Ok(())
    }
    fn repair_folders(&mut self, db: &View<'_>, profile: Uuid) -> Result<()> {
        let items = db.list::<Bookmark>(Bookmarks, Filter::Profile(profile))?;
        let mut tree: BTreeMap<_, _> = items.into_iter().map(|b| (b.id, b)).collect();
        let mut checked = BTreeSet::new();
        let mut detach = BTreeSet::new();
        // Independent moves can create a cycle even though each edit was
        // originally valid. Break its smallest ID's parent edge, on every host.
        for start in tree.keys().copied() {
            let mut path = BTreeMap::new();
            let mut current = start;
            while !checked.contains(&current) {
                if let Some(&offset) = path.get(&current) {
                    if let Some((&first, _)) = path.iter().find(|&(_, pos)| *pos >= offset) {
                        detach.insert(first);
                    }
                    break;
                }
                path.insert(current, path.len());
                let item = &tree[&current];
                let Some(parent) = item.parent else {
                    break;
                };
                if tree
                    .get(&parent)
                    .is_none_or(|p| p.url.is_some() || p.root != item.root)
                {
                    detach.insert(current);
                    break;
                }
                current = parent;
            }
            checked.extend(path.into_keys());
        }
        if !detach.is_empty() {
            let stamp = self.ledger.tick()?;
            for id in detach {
                let b = tree.get_mut(&id).ok_or_else(invalid)?;
                b.parent = None;
                db.put(Bookmarks, b)?;
                let key = Key::new(Kind::Bookmarks, profile, id);
                if bookmark_allowed(b)
                    && let Some(mark) = self.marks.get_mut(&key)
                {
                    mark.hash = Some(Body::Bookmarks(b.clone()).fingerprint()?);
                    mark.stamp = stamp;
                }
            }
        }
        domain::validate_bookmarks(&tree.into_values().collect::<Vec<_>>())
    }
}

impl Context<'_> {
    fn sync_engine(&self, desired: &str, profile: &Profile) -> Result<String> {
        [desired, WEBKIT, CHROMIUM, GECKO]
            .into_iter()
            .find(|id| self.check_configured_engine(id, profile, false).is_ok())
            .map(str::to_owned)
            .ok_or_else(Fault::unavailable)
    }
    fn receive_profile(&self, id: Uuid, identity: Identity) -> Result<Option<String>> {
        let mut defaults = None;
        let mut profile = if let Some(existing) = self.db.get::<Profile>(Profiles, id)? {
            if existing.is_ephemeral {
                return Err(Fault::denied());
            }
            existing
        } else {
            let mut p: Profile = decode(&json!({
                "id":id,"name":identity.name,"preferredEngine":WEBKIT,
                "createdAt":identity.created_at,"updatedAt":identity.created_at
            }))?;
            p.preferred_engine = self.sync_engine(WEBKIT, &p)?;
            defaults = Some(
                Body::Settings(Preferences::project(&p, p.preferred_engine.clone()))
                    .fingerprint()?,
            );
            p
        };
        profile.name = identity.name;
        profile.created_at = identity.created_at;
        profile.appearance = encode(identity.appearance)?;
        profile.updated_at = now_ms() as f64;
        self.db.put(Profiles, &profile)?;
        Ok(defaults)
    }
}
