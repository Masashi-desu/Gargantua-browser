use super::*;

fn optional(filter: &Value, value: &Value) -> bool {
    filter.is_null() || filter == value
}
fn bindings(v: &Value) -> Result<&[Value]> {
    v["profileBindings"]
        .as_array()
        .map(Vec::as_slice)
        .ok_or_else(|| Fault::invalid("Invalid extension bindings."))
}
impl Context<'_> {
    pub(super) fn library(&mut self, method: &str, p: &Value) -> Result<Value> {
        let v = &p["value"];
        match method {
            "history.get" => self.get(History, p),
            "history.save" => {
                let visit: Visit = decode(v)?;
                domain::web_url(&visit.url)?;
                self.db.put(History, &visit)?;
                ok()
            }
            "history.list" | "download.list" => {
                let table = if method == "history.list" {
                    History
                } else {
                    Downloads
                };
                let profile = decode(&p["profileId"])?;
                encode(self.db.list_limit::<Value>(
                    table,
                    Filter::Profile(profile),
                    Some(limit(p)),
                )?)
            }
            "history.clear" => {
                self.db.clear_history(decode(&p["profileId"])?)?;
                ok()
            }
            "bookmark.get" => self.get(Bookmarks, p),
            "bookmark.list" => encode(
                self.db
                    .list::<Bookmark>(Bookmarks, Filter::Profile(decode(&p["profileId"])?))?,
            ),
            "bookmark.toggle" => {
                let url = string(&p["url"])?;
                domain::web_url(url)?;
                let profile = decode(&p["profileId"])?;
                if let Some(existing) = self
                    .db
                    .list::<Bookmark>(Bookmarks, Filter::Profile(profile))?
                    .into_iter()
                    .find(|b| b.url.as_deref() == Some(url))
                {
                    self.library("bookmark.delete", &json!({"id":existing.id}))?;
                    Ok(json!({"saved":false}))
                } else {
                    self.library("bookmark.add", p)?;
                    Ok(json!({"saved":true}))
                }
            }
            "bookmark.add" => {
                let url = string(&p["url"])?;
                domain::web_url(url)?;
                let profile = decode(&p["profileId"])?;
                let parent = decode(&p["parentId"])?;
                let order = self
                    .db
                    .list::<Bookmark>(Bookmarks, Filter::Profile(profile))?
                    .iter()
                    .filter(|b| b.parent == parent)
                    .map(|b| b.sort_order)
                    .max()
                    .unwrap_or(-1)
                    .saturating_add(1);
                let item = Bookmark {
                    id: Uuid::new_v4(),
                    profile,
                    parent,
                    root: p["root"].as_str().unwrap_or("bar").into(),
                    title: p["title"]
                        .as_str()
                        .filter(|s| !s.is_empty())
                        .unwrap_or(url)
                        .into(),
                    url: Some(url.into()),
                    sort_order: order,
                    created_at: time(p),
                    updated_at: time(p),
                };
                self.save_bookmarks(std::slice::from_ref(&item))?;
                encode(item)
            }
            "bookmark.save" | "bookmark.saveAll" => {
                let values = if method == "bookmark.save" {
                    vec![decode(v)?]
                } else {
                    decode::<Vec<Bookmark>>(&p["values"])?
                };
                self.save_bookmarks(&values)?;
                ok()
            }
            "bookmark.delete" => {
                let id = string(&p["id"])?;
                let item = self
                    .db
                    .get::<Bookmark>(Bookmarks, id)?
                    .ok_or_else(|| Fault::new("MissingEntity", "bookmark").entity(id))?;
                for mut child in self
                    .db
                    .list::<Bookmark>(Bookmarks, Filter::Profile(item.profile))?
                {
                    if child.parent == Some(item.id) {
                        child.parent = None;
                        self.db.put(Bookmarks, &child)?;
                    }
                }
                self.remove(Bookmarks, p)
            }
            "launcher.toggle" => {
                let url = string(&p["url"])?;
                domain::web_url(url)?;
                let profile = decode(&p["profileId"])?;
                let items = self.db.list::<Value>(Launcher, Filter::Profile(profile))?;
                if let Some(item) = items.iter().find(|i| i["url"] == url) {
                    self.db.delete(Launcher, string(&item["id"])?)?;
                    return Ok(json!({"saved":false}));
                }
                let order = items
                    .iter()
                    .filter_map(|i| i["sortOrder"].as_i64())
                    .max()
                    .unwrap_or(-1)
                    .saturating_add(1);
                let title = p["title"]
                    .as_str()
                    .filter(|s| !s.trim().is_empty())
                    .unwrap_or(url);
                let at = time(p);
                self.db.put(
                    Launcher,
                    &json!({"id":Uuid::new_v4(),"profileID":profile,
                    "title":title,"url":url,"sortOrder":order,"createdAt":at,"updatedAt":at}),
                )?;
                Ok(json!({"saved":true}))
            }
            "launcher.get" => self.get(Launcher, p),
            "launcher.list" => encode(
                self.db
                    .list::<Value>(Launcher, Filter::Profile(decode(&p["profileId"])?))?,
            ),
            "launcher.save" => {
                domain::web_url(string(&v["url"])?)?;
                self.db.put(Launcher, v)?;
                ok()
            }
            "launcher.delete" => self.remove(Launcher, p),
            "download.get" => self.get(Downloads, p),
            "download.save" => {
                if let Some(tab) = decode::<Option<Uuid>>(&v["tabID"])?
                    && let Some(tab) = self.db.get::<Tab>(Tabs, tab)?
                    && v["profileID"] != json!(tab.profile)
                {
                    return Err(Fault::denied());
                }
                if !matches!(
                    v["state"].as_str(),
                    Some(
                        "pending" | "downloading" | "paused" | "completed" | "failed" | "cancelled"
                    )
                ) || v["receivedBytes"].as_i64().is_none_or(|n| n < 0)
                {
                    return Err(Fault::invalid("Invalid download."));
                }
                self.db.put(Downloads, v)?;
                ok()
            }
            "permission.save" | "permission.saveAll" => {
                let grants = if method == "permission.save" {
                    vec![decode(v)?]
                } else {
                    decode::<Vec<Grant>>(&p["values"])?
                };
                for grant in grants {
                    self.put_grant(&grant)?;
                }
                ok()
            }
            "permission.list" => {
                let mut grants = self.db.list::<Grant>(Permissions, Filter::All)?;
                if !p["subject"].is_null() {
                    let profile = decode(&p["profileId"])?;
                    grants.retain(|g| {
                        g.subject == p["subject"] && (g.profile.is_none() || g.profile == profile)
                    });
                }
                grants.sort_by(|a, b| a.created_at.total_cmp(&b.created_at).then(a.id.cmp(&b.id)));
                encode(grants)
            }
            "permission.delete" => self.remove(Permissions, p),
            "rule.list" => encode(self.db.list::<Rule>(Rules, Filter::All)?),
            "rule.save" => {
                let rule = decode::<Rule>(v)?;
                if let Some(engine) = &rule.engine {
                    domain::check_record_key(engine)?
                }
                self.db.put(Rules, &rule)?;
                if p["enableRouting"] == true {
                    let mut policy = self.db.setting::<Policy>(EXTERNAL)?;
                    policy.url_rule_handling = RuleHandling::ExplicitlyEnabled;
                    self.set_policy(&policy)?;
                }
                ok()
            }
            "rule.delete" => self.remove(Rules, p),
            "dashboard.get" => encode(
                self.db
                    .list::<Value>(Dashboards, Filter::Profile(decode(&p["profileId"])?))?
                    .first(),
            ),
            "dashboard.save" => {
                let path = string(&v["entryPoint"])?;
                if path.contains(['\\', ':'])
                    || path.split('/').any(|c| matches!(c, "" | "." | ".."))
                {
                    return Err(Fault::denied());
                }
                self.db.put(Dashboards, v)?;
                ok()
            }
            "extension.save" => {
                self.put_extension(v)?;
                ok()
            }
            "extension.list" => {
                let mut items = self.db.list::<Value>(Extensions, Filter::All)?;
                if !p["profileId"].is_null() {
                    items.retain(|v| {
                        bindings(v)
                            .is_ok_and(|bs| bs.iter().any(|b| b["profileID"] == p["profileId"]))
                    });
                }
                encode(items)
            }
            "extension.delete" => self.remove(Extensions, p),
            "record.put" => {
                domain::check_record_key(string(&v["namespace"])?)?;
                if let Some(rev) = p["expectedSchemaVersion"].as_u64() {
                    let previous = self.db.get::<Value>(Structured, string(&v["id"])?)?;
                    let version = previous
                        .and_then(|v| v["schemaVersion"].as_u64())
                        .unwrap_or(0);
                    if rev != version {
                        return Err(Fault::conflict(version));
                    }
                }
                self.db.put(Structured, v)?;
                ok()
            }
            "record.get" | "record.list" => {
                let q = if method == "record.get" {
                    p
                } else {
                    &p["query"]
                };
                let profile = decode(q.get("profileId").unwrap_or(&q["profileID"]))?;
                let items = self
                    .db
                    .list::<Value>(Structured, Filter::Profile(profile))?;
                let mut matches = items.into_iter().filter(|v| {
                    optional(&q["namespace"], &v["namespace"])
                        && optional(&q["owner"], &v["owner"])
                        && optional(&q["key"], &v["key"])
                        && q["minimumSchemaVersion"]
                            .as_u64()
                            .is_none_or(|min| v["schemaVersion"].as_u64().is_some_and(|n| n >= min))
                });
                if method == "record.get" {
                    string(&q["namespace"])?;
                    string(&q["key"])?;
                    if !q["owner"].is_object() {
                        return Err(Fault::denied());
                    }
                    encode(matches.next())
                } else {
                    encode(matches.take(limit(q)).collect::<Vec<_>>())
                }
            }
            "record.delete" => self.remove(Structured, p),
            "audit.append" => {
                self.db.put(Audit, v)?;
                ok()
            }
            "audit.list" => {
                let q = &p["query"];
                let filter =
                    decode::<Option<Uuid>>(&q["profileID"])?.map_or(Filter::All, Filter::Profile);
                let items = self.db.list::<Value>(Audit, filter)?;
                encode(
                    items
                        .into_iter()
                        .filter(|v| {
                            let t = v["timestamp"].as_f64().unwrap_or_default();
                            optional(&q["actor"], &v["actor"])
                                && optional(&q["action"], &v["action"])
                                && optional(&q["resourceKind"], &v["resource"]["kind"])
                                && q["since"].as_f64().is_none_or(|start| t >= start)
                                && q["until"].as_f64().is_none_or(|end| t <= end)
                        })
                        .take(limit(q))
                        .collect::<Vec<_>>(),
                )
            }
            _ => Err(unknown()),
        }
    }

    fn save_bookmarks(&self, items: &[Bookmark]) -> Result<()> {
        let mut profiles = std::collections::BTreeSet::new();
        for item in items {
            if !matches!(item.root.as_str(), "bar" | "other") {
                return Err(Fault::invalid("Invalid bookmark root."));
            }
            if let Some(url) = &item.url {
                domain::navigable(url)?;
            }
            self.db.put(Bookmarks, item)?;
            profiles.insert(item.profile);
        }
        for profile in profiles {
            domain::validate_bookmarks(&self.db.list(Bookmarks, Filter::Profile(profile))?)?;
        }
        Ok(())
    }
    pub(super) fn put_grant(&self, g: &Grant) -> Result<()> {
        if g.scope != "*" && !domain::known_scope(&g.scope) {
            return Err(Fault::invalid("Unknown permission scope."));
        }
        let mut grant = g.clone();
        if let Some(resource) = g.resource.get("profile") {
            let id = decode(&resource["_0"])?;
            if g.profile.is_some_and(|p| p != id) {
                return Err(Fault::denied());
            }
            if self.db.zone(id)? == Zone::Private {
                grant.profile = Some(id);
            }
        }
        if let Some(resource) = g.resource.get("tab") {
            let tab = self.tab(decode(&resource["_0"])?)?;
            if g.profile.is_some_and(|p| p != tab.profile) {
                return Err(Fault::denied());
            }
            grant.profile = Some(tab.profile);
        }
        self.db.put(Permissions, &grant)
    }
    pub(super) fn put_extension(&self, v: &Value) -> Result<()> {
        let mut seen = std::collections::HashSet::new();
        for binding in bindings(v)? {
            let id = decode(&binding["profileID"])?;
            if self.db.zone(id)? == Zone::Private || !seen.insert(id) {
                return Err(Fault::denied());
            }
        }
        self.db.put(Extensions, v)
    }
}
