use super::*;

impl<'a> Replica<'a> {
    pub(super) fn project(
        db: &View<'_>,
        ledger: &'a mut Ledger,
        sections: &'a Sections,
        device_name: &str,
    ) -> Result<Self> {
        let marks = std::mem::take(&mut ledger.marks)
            .into_iter()
            .map(|m| (m.key, m))
            .collect();
        let mut replica = Self {
            ledger,
            sections,
            marks,
            rows: BTreeMap::new(),
            local_only: BTreeSet::new(),
        };
        for profile in db.list::<Profile>(Profiles, Filter::All)? {
            if profile.is_ephemeral {
                replica.local_only.insert(Key::profile(profile.id));
            } else if !replica.retired(profile.id) {
                replica.collect(db, &profile, device_name)?;
            }
        }
        replica.capture_changes()?;
        Ok(replica)
    }

    fn collect(&mut self, db: &View<'_>, p: &Profile, name: &str) -> Result<()> {
        let id = p.id;
        let filter = Filter::Profile(id);
        self.rows
            .insert(Key::profile(id), Body::Profile(Identity::project(p)?));
        if self.sections.contains(&Kind::Settings) {
            // A WebKit-only phone should not propagate its fallback back to a
            // Chromium desktop merely because the preferred engine is absent.
            let engine = match self.ledger.engines.get(&id) {
                Some(saved) if saved.fallback == p.preferred_engine => saved.desired.clone(),
                _ => {
                    self.ledger.engines.remove(&id);
                    p.preferred_engine.clone()
                }
            };
            if [CHROMIUM, WEBKIT, GECKO].contains(&engine.as_str()) {
                let prefs = Body::Settings(Preferences::project(p, engine));
                if self.ledger.initial_preferences.get(&id) != Some(&prefs.fingerprint()?) {
                    self.ledger.initial_preferences.remove(&id);
                    self.rows.insert(Key::new(Kind::Settings, id, id), prefs);
                }
            }
        }
        if self.sections.contains(&Kind::History) {
            for mut h in db.list::<Visit>(History, filter)? {
                let key = Key::new(Kind::History, id, h.id);
                h.title = project_title(h.title);
                if visit_allowed(&h) {
                    h.tab = None;
                    self.rows.insert(key, Body::History(h));
                } else {
                    self.local_only.insert(key);
                }
            }
        }
        if self.sections.contains(&Kind::Bookmarks) {
            for mut bookmark in db.list::<Bookmark>(Bookmarks, filter)? {
                bookmark.title = project_title(bookmark.title);
                let key = Key::new(Kind::Bookmarks, id, bookmark.id);
                if bookmark_allowed(&bookmark) {
                    self.rows.insert(key, Body::Bookmarks(bookmark));
                } else {
                    self.local_only.insert(key);
                }
            }
        }
        if self.sections.contains(&Kind::Favorites) {
            for value in db.list::<Value>(Launcher, filter)? {
                let key = Key::new(Kind::Favorites, id, decode(&value["id"])?);
                if let Ok(mut favorite) = decode::<Favorite>(&value) {
                    favorite.title = project_title(favorite.title);
                    if favorite.valid() {
                        self.rows.insert(key, Body::Favorites(favorite));
                        continue;
                    }
                }
                self.local_only.insert(key);
            }
        }
        if self.sections.contains(&Kind::Tabs) {
            let mut tabs = Vec::new();
            for window in db.list::<Window>(Windows, filter)? {
                let mut by_id: BTreeMap<_, _> = db
                    .list::<Tab>(Tabs, Filter::Window(window.id))?
                    .into_iter()
                    .map(|t| (t.id, t))
                    .collect();
                for tid in window.tabs {
                    if let Some(tab) = by_id.remove(&tid)
                        && tab.profile == id
                        && tab.replay_safety == Some(Replay::SafeGet)
                        && let Some(url) = tab.url
                        && domain::shareable_url(&url)
                    {
                        tabs.push(SharedTab {
                            id: tid,
                            title: project_title(tab.title),
                            url,
                            selected: window.selected == Some(tid),
                            pinned: tab.is_pinned,
                            updated_at: tab.updated_at,
                        });
                    }
                }
            }
            if !tabs.is_empty() {
                self.rows.insert(
                    Key::new(Kind::Tabs, id, self.ledger.device),
                    Body::Tabs(Group {
                        device_name: name.to_owned(),
                        tabs,
                    }),
                );
            }
        }
        Ok(())
    }

    fn owned(&self, k: Key) -> bool {
        match k.kind {
            Kind::Tabs => k.id == self.ledger.device,
            Kind::Home => false,
            _ => self.sections.contains(&k.kind),
        }
    }

    fn capture_changes(&mut self) -> Result<()> {
        let mut changed = Vec::new();
        for (&key, data) in &self.rows {
            let hash = data.fingerprint()?;
            if let Some(m) = self.marks.get(&key)
                && (m.hash.as_ref() == Some(&hash) || (m.hash.is_none() && !key.removable()))
            {
                continue;
            }
            changed.push((key, Some(hash)));
        }
        for (&key, mark) in &self.marks {
            if mark.hash.is_some()
                && key.kind != Kind::Settings
                && self.owned(key)
                && !self.rows.contains_key(&key)
            {
                changed.push((key, None));
            }
        }
        if !changed.is_empty() {
            let stamp = self.ledger.tick()?;
            for (key, hash) in changed {
                self.marks.insert(
                    key,
                    Mark {
                        key,
                        stamp,
                        hash,
                        saved: None,
                    },
                );
            }
        }
        Ok(())
    }

    pub(super) fn records(&self) -> Result<Vec<Record>> {
        let mut records = Vec::new();
        for (&key, m) in &self.marks {
            let withdrawal = key.kind == Kind::Tabs && self.owned(key) && m.hash.is_none();
            if (!self.sections.contains(&key.kind) && !withdrawal)
                || (key.kind != Kind::Profile && self.retired(key.profile))
                || (key.kind == Kind::Settings && !self.rows.contains_key(&key))
            {
                continue;
            }
            let data = if m.hash.is_some() {
                Some(
                    self.rows
                        .get(&key)
                        .or(m.saved.as_ref())
                        .ok_or_else(invalid)?
                        .clone(),
                )
            } else {
                None
            };
            let record = Record {
                key,
                stamp: m.stamp,
                data,
            };
            record.validate()?;
            records.push(record);
        }
        Ok(records)
    }
}
