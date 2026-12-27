use super::{View, Zone, database_error};
use gargantua_contracts::{Fault, Result};
use rusqlite::{OptionalExtension, params_from_iter, types::Value as Bind};
use serde::{Serialize, de::DeserializeOwned};
use serde_json::Value;
use uuid::Uuid;

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Collection {
    Profiles,
    Windows,
    Tabs,
    History,
    Bookmarks,
    Downloads,
    Permissions,
    Rules,
    Dashboards,
    Extensions,
    Launcher,
    Structured,
    Audit,
}
use Collection::*;
impl Collection {
    fn table(self) -> &'static str {
        match self {
            Profiles => "profiles",
            Windows => "windows",
            Tabs => "tabs",
            History => "history",
            Bookmarks => "bookmarks",
            Downloads => "downloads",
            Permissions => "permission_grants",
            Rules => "url_rules",
            Dashboards => "dashboards",
            Extensions => "extensions",
            Launcher => "launcher_items",
            Structured => "arbitrary_data",
            Audit => "audit_log",
        }
    }
    fn order(self) -> &'static str {
        match self {
            Profiles | Extensions => "name COLLATE NOCASE,id",
            Windows | Tabs => "updated_at,id",
            History => "visited_at DESC,id",
            Bookmarks => "parent_id,sort_order,id",
            Downloads | Structured => "updated_at DESC,id",
            Permissions => "subject_key,scope,id",
            Rules => "priority DESC,updated_at DESC,id",
            Launcher => "sort_order,id",
            Dashboards => "id",
            Audit => "timestamp DESC,sequence DESC",
        }
    }
}
#[derive(Clone, Copy, Debug)]
pub enum Filter {
    All,
    Profile(Uuid),
    Window(Uuid),
}

fn invalid() -> Fault {
    Fault::invalid("Missing or invalid record field.")
}
fn text(v: &Value) -> Result<&str> {
    v.as_str()
        .filter(|s| !s.is_empty() && !s.contains('\0'))
        .ok_or_else(invalid)
}
fn number(v: &Value) -> Result<f64> {
    v.as_f64().ok_or_else(invalid)
}
fn integer(v: &Value) -> Result<i64> {
    v.as_i64().ok_or_else(invalid)
}
fn uuid(v: &Value) -> Result<Uuid> {
    let id = Uuid::try_parse(text(v)?).map_err(|_| invalid())?;
    if id.is_nil() || id.to_string() != text(v)? {
        return Err(invalid());
    }
    Ok(id)
}
fn optional_id(v: &Value) -> Result<Option<Uuid>> {
    if v.is_null() {
        Ok(None)
    } else {
        uuid(v).map(Some)
    }
}
fn key(value: Option<Uuid>) -> Bind {
    value.map(|v| v.to_string()).into()
}

impl View<'_> {
    pub(super) fn locate(&self, table: Collection, id: &str) -> Result<Option<Zone>> {
        for zone in [Zone::Durable, Zone::Private] {
            let exists: bool = self
                .conn
                .query_row(
                    &format!(
                        "SELECT EXISTS (SELECT 1 FROM {}.{} WHERE id=?1)",
                        zone.name(),
                        table.table()
                    ),
                    [id],
                    |r| r.get(0),
                )
                .map_err(database_error)?;
            if exists {
                return Ok(Some(zone));
            }
        }
        Ok(None)
    }
    pub fn zone(&self, id: Uuid) -> Result<Zone> {
        self.locate(Profiles, &id.to_string())?
            .ok_or_else(|| Fault::new("UnknownProfile", "Unknown profile.").entity(id))
    }
    pub fn get<T: DeserializeOwned>(
        &self,
        table: Collection,
        id: impl ToString,
    ) -> Result<Option<T>> {
        let name = table.table();
        let sql = format!(
            "SELECT payload FROM main.{name} WHERE id=?1 UNION ALL SELECT payload FROM ephemeral.{name} WHERE id=?1"
        );
        let row: Option<String> = self
            .conn
            .query_row(&sql, [id.to_string()], |r| r.get(0))
            .optional()
            .map_err(database_error)?;
        Ok(row.map(|s| serde_json::from_str(&s)).transpose()?)
    }
    pub fn list<T: DeserializeOwned>(&self, table: Collection, filter: Filter) -> Result<Vec<T>> {
        self.list_limit(table, filter, None)
    }
    pub fn list_limit<T: DeserializeOwned>(
        &self,
        table: Collection,
        filter: Filter,
        limit: Option<usize>,
    ) -> Result<Vec<T>> {
        let (clause, bindings) = match filter {
            Filter::All => ("", vec![]),
            Filter::Profile(id) => (" WHERE profile_id=?1", vec![id.to_string()]),
            Filter::Window(id) => (" WHERE window_id=?1", vec![id.to_string()]),
        };
        let name = table.table();
        let limit = limit.map_or(-1, |n| n.min(10000) as i64);
        let sql = format!(
            "SELECT payload FROM (SELECT * FROM main.{name}{clause} UNION ALL SELECT * FROM ephemeral.{name}{clause}) ORDER BY {} LIMIT {limit}",
            table.order()
        );
        let mut stmt = self.conn.prepare_cached(&sql).map_err(database_error)?;
        let mut rows = stmt
            .query(params_from_iter(bindings))
            .map_err(database_error)?;
        let mut output = Vec::new();
        while let Some(row) = rows.next().map_err(database_error)? {
            let s: String = row.get(0).map_err(database_error)?;
            output.push(serde_json::from_str(&s)?)
        }
        Ok(output)
    }
    pub fn put(&self, table: Collection, value: &impl Serialize) -> Result<()> {
        let v = serde_json::to_value(value)?;
        let id = text(&v["id"])?;
        if table != Extensions {
            uuid(&v["id"])?;
        }
        let profile = if table == Profiles {
            Some(uuid(&v["id"])?)
        } else {
            optional_id(&v["profileID"])?
        };
        let zone = match table {
            Profiles => {
                if v["isEphemeral"] == true {
                    Zone::Private
                } else {
                    Zone::Durable
                }
            }
            Extensions => Zone::Durable,
            Permissions | Rules | Audit if profile.is_none() => Zone::Durable,
            _ => self.zone(profile.ok_or_else(invalid)?)?,
        };
        if let Some(existing) = self.locate(table, id)? {
            if existing != zone {
                return Err(Fault::denied());
            }
            let old: Value = self.get(table, id)?.ok_or_else(Fault::stale)?;
            if old["profileID"] != v["profileID"]
                || (table == Tabs && old["windowID"] != v["windowID"])
                || (table == Structured
                    && ["namespace", "owner", "key"]
                        .iter()
                        .any(|k| old[*k] != v[*k]))
            {
                return Err(Fault::denied());
            }
        }
        let mut columns = vec!["id", "payload"];
        let mut values = vec![
            Bind::Text(id.into()),
            Bind::Text(serde_json::to_string(&v)?),
        ];
        let mut add = |name, bind| {
            columns.push(name);
            values.push(bind);
        };
        if !matches!(table, Profiles | Extensions) {
            add("profile_id", key(profile));
        }
        if matches!(table, Windows | Tabs | Downloads | Rules | Structured) {
            add("updated_at", number(&v["updatedAt"])?.into());
        }
        if matches!(table, Bookmarks | Launcher) {
            add("sort_order", integer(&v["sortOrder"])?.into());
        }
        match table {
            Profiles | Extensions => add("name", Bind::Text(text(&v["name"])?.into())),
            Tabs => add("window_id", key(Some(uuid(&v["windowID"])?))),
            History => add("visited_at", number(&v["visitedAt"])?.into()),
            Bookmarks => add("parent_id", key(optional_id(&v["parentID"])?)),
            Permissions => {
                add("subject_key", serde_json::to_string(&v["subject"])?.into());
                add("scope", Bind::Text(text(&v["scope"])?.into()));
            }
            Rules => add("priority", integer(&v["priority"])?.into()),
            Structured => {
                let owner = v["owner"]
                    .as_object()
                    .filter(|o| o.len() == 1)
                    .ok_or_else(invalid)?;
                let (kind, ident) = owner.iter().next().ok_or_else(invalid)?;
                let record_key = text(&v["key"])?;
                if record_key.len() > 512 {
                    return Err(invalid());
                }
                add("namespace", Bind::Text(text(&v["namespace"])?.into()));
                add("owner_kind", Bind::Text(kind.clone()));
                add("owner_id", Bind::Text(text(&ident["_0"])?.into()));
                add("record_key", Bind::Text(record_key.into()));
                add("schema_version", integer(&v["schemaVersion"])?.into());
            }
            Audit => add("timestamp", number(&v["timestamp"])?.into()),
            Windows | Downloads | Dashboards | Launcher => {}
        }
        let schema = zone.name();
        let name = table.table();
        let placeholders = vec!["?"; columns.len()].join(",");
        let update = columns[1..]
            .iter()
            .map(|c| format!("{c}=excluded.{c}"))
            .collect::<Vec<_>>()
            .join(",");
        let conflict = match table {
            Audit => String::new(),
            Dashboards => format!(" ON CONFLICT(profile_id) DO UPDATE SET id=excluded.id,{update}"),
            _ => format!(" ON CONFLICT(id) DO UPDATE SET {update}"),
        };
        let sql = format!(
            "INSERT INTO {schema}.{name} ({}) VALUES({placeholders}){conflict}",
            columns.join(",")
        );
        self.conn
            .execute(&sql, params_from_iter(values))
            .map_err(database_error)?;
        if let Some(owner) = profile {
            *self.owners.borrow_mut().entry(owner).or_default() |= table == History;
        }
        self.changed(zone);
        Ok(())
    }
    pub fn delete(&self, table: Collection, id: impl ToString) -> Result<bool> {
        let id = id.to_string();
        let Some(zone) = self.locate(table, &id)? else {
            return Ok(false);
        };
        let schema = zone.name();
        if table == Profiles {
            self.retire_operations(zone, &id, false)?;
            if zone == Zone::Private {
                self.conn
                    .execute("DELETE FROM ephemeral.audit_log WHERE profile_id=?1", [&id])
                    .map_err(database_error)?;
            }
        }
        self.conn
            .execute(
                &format!("DELETE FROM {schema}.{} WHERE id=?1", table.table()),
                [id],
            )
            .map_err(database_error)?;
        self.changed(zone);
        Ok(true)
    }
    /// Invalidate receipts for erased visits without clearing unrelated, newer visits.
    pub fn retire_history_receipts(&self, profile: Uuid) -> Result<()> {
        self.retire_operations(self.zone(profile)?, &profile.to_string(), true)
    }
    pub fn clear_history(&self, profile: Uuid) -> Result<()> {
        let zone = self.zone(profile)?;
        self.conn
            .execute(
                &format!("DELETE FROM {}.history WHERE profile_id=?1", zone.name()),
                [profile.to_string()],
            )
            .map_err(database_error)?;
        self.retire_operations(zone, &profile.to_string(), true)?;
        self.changed(zone);
        Ok(())
    }
}
