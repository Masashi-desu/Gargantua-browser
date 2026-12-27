//! Profile-scoped metadata. Identifier matching mirrors SQLite's ASCII-only folding.
use super::{View, Zone, database_error};
use gargantua_contracts::Result;
use rusqlite::params;
use serde_json::{Value, json};
use std::collections::BTreeMap;
use uuid::Uuid;

#[derive(Debug)]
struct Table {
    name: String,
    columns: Vec<Value>,
    keys: Vec<String>,
}
impl Table {
    fn actual(&self, column: &str) -> Option<&str> {
        self.columns
            .iter()
            .filter_map(|col| col["name"].as_str())
            .find(|c| c.eq_ignore_ascii_case(column))
    }
}

struct Link {
    target: String,
    columns: Vec<(String, Option<String>)>,
}

impl View<'_> {
    pub fn overview(&self, profile: Uuid) -> Result<Value> {
        let schema = match self.locate(crate::Collection::Profiles, &profile.to_string())? {
            Some(Zone::Private) => "ephemeral",
            _ => "main",
        };
        let mut stmt=self.conn.prepare(&format!(
            "SELECT namespace,owner_kind,schema_version,count(*) FROM {schema}.arbitrary_data
             WHERE profile_id=?1 GROUP BY namespace,owner_kind,schema_version ORDER BY namespace COLLATE NOCASE,owner_kind,schema_version"
        )).map_err(database_error)?;
        let schemas = stmt
            .query_map([profile.to_string()], |row| {
                Ok(json!({
                    "namespace":row.get::<_,String>(0)?,"ownerKind":row.get::<_,String>(1)?,
                    "schemaVersion":row.get::<_,i64>(2)?,"recordCount":row.get::<_,i64>(3)?
                }))
            })
            .map_err(database_error)?
            .collect::<rusqlite::Result<Vec<_>>>()
            .map_err(database_error)?;
        let mut stmt=self.conn.prepare(&format!(
            "SELECT name,sql FROM {schema}.sqlite_schema WHERE type='table' AND name NOT LIKE 'sqlite_%' ORDER BY name COLLATE NOCASE"
        )).map_err(database_error)?;
        let mut definitions = stmt.query([]).map_err(database_error)?;
        let mut tables = Vec::new();
        let mut visible = Vec::new();
        while let Some(def) = definitions.next().map_err(database_error)? {
            let name: String = def.get(0).map_err(database_error)?;
            let sql: String = def.get(1).map_err(database_error)?;
            let mut stmt=self.conn.prepare("SELECT cid,name,type,\"notnull\",dflt_value,pk FROM pragma_table_info(?1,?2) ORDER BY cid").map_err(database_error)?;
            let columns=stmt.query_map(params![name,schema],|row|Ok(json!({
                "position":row.get::<_,i64>(0)?,"name":row.get::<_,String>(1)?,"declaredType":row.get::<_,String>(2)?,
                "isRequired":row.get::<_,bool>(3)?,"defaultValue":row.get::<_,Option<String>>(4)?,"primaryKeyPosition":row.get::<_,i64>(5)?
            }))).map_err(database_error)?.collect::<rusqlite::Result<Vec<_>>>().map_err(database_error)?;
            let selector = if name == "profiles" {
                "id"
            } else {
                "profile_id"
            };
            if !columns.iter().any(|c| {
                c["name"]
                    .as_str()
                    .is_some_and(|n| n.eq_ignore_ascii_case(selector))
            }) {
                continue;
            }
            let quoted = name.replace('"', "\"\"");
            let count: i64 = self
                .conn
                .query_row(
                    &format!("SELECT count(*) FROM {schema}.\"{quoted}\" WHERE {selector}=?1"),
                    [profile.to_string()],
                    |r| r.get(0),
                )
                .map_err(database_error)?;
            tables.push(json!({"schemaName":schema,"name":name,"profileRowCount":count,"columns":columns,"creationSQL":sql}));
            let mut pk = columns
                .iter()
                .filter_map(|c| Some((c["primaryKeyPosition"].as_i64()?, c["name"].as_str()?)))
                .filter(|(i, _)| *i > 0)
                .collect::<Vec<_>>();
            pk.sort();
            let keys = pk.into_iter().map(|(_, k)| k.to_owned()).collect();
            visible.push(Table {
                name,
                columns,
                keys,
            })
        }
        let mut references = Vec::new();
        for source in &visible {
            let mut stmt=self.conn.prepare("SELECT id,\"table\",\"from\",\"to\" FROM pragma_foreign_key_list(?1,?2) ORDER BY id,seq").map_err(database_error)?;
            let mut rows = stmt
                .query(params![source.name, schema])
                .map_err(database_error)?;
            let mut links = BTreeMap::new();
            while let Some(row) = rows.next().map_err(database_error)? {
                let id: i64 = row.get(0).map_err(database_error)?;
                let index = links.entry(id).or_insert(Link {
                    target: row.get(1).map_err(database_error)?,
                    columns: vec![],
                });
                index.columns.push((
                    row.get(2).map_err(database_error)?,
                    row.get(3).map_err(database_error)?,
                ));
            }
            for link in links.values() {
                let Some(target) = visible
                    .iter()
                    .find(|t| t.name.eq_ignore_ascii_case(&link.target))
                else {
                    continue;
                };
                let pairs = link
                    .columns
                    .iter()
                    .enumerate()
                    .map(|(i, (from, to))| {
                        let column = to.as_ref().or_else(|| target.keys.get(i))?;
                        Some(json!({"source":source.actual(from)?,"target":target.actual(column)?}))
                    })
                    .collect::<Option<Vec<_>>>();
                if let Some(pairs) = pairs {
                    references.push(json!({"sourceTableID":format!("{schema}.{}",source.name),
                        "targetTableID":format!("{schema}.{}",target.name),"columns":pairs}))
                }
            }
        }
        Ok(json!({"structuredDataSchemas":schemas,"tables":tables,"foreignKeys":references}))
    }
}
