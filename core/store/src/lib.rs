//! Single-writer store. One transaction covers the state change and any replay receipt.
//! Private profiles live only in the attached memory database. Both have the same schema.
#![forbid(unsafe_code)]

mod inspector;
mod records;
use gargantua_contracts::{Fault, Result};
pub use records::{Collection, Filter};
use rusqlite::{Connection, OpenFlags, OptionalExtension, TransactionBehavior, params};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::{
    cell::{Cell, RefCell},
    collections::BTreeMap,
    fs::{File, OpenOptions},
    path::{Path, PathBuf},
    time::Duration,
};
use uuid::Uuid;

const VERSION: i64 = 4;
const SCHEMA: &str = include_str!("schema.sql");
const APPLICATION_ID: i64 = 0x47415247;
const RECEIPT_TTL: u64 = 86_400_000;

pub struct Store {
    conn: Connection,
    _lease: Option<File>,
}
pub struct View<'a> {
    conn: &'a Connection,
    durable: Cell<bool>,
    private: Cell<bool>,
    owners: RefCell<BTreeMap<Uuid, bool>>,
}
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Zone {
    Durable,
    Private,
}
impl Zone {
    fn name(self) -> &'static str {
        match self {
            Self::Durable => "main",
            Self::Private => "ephemeral",
        }
    }
}

fn database_error(e: rusqlite::Error) -> Fault {
    use rusqlite::ErrorCode::*;
    match e.sqlite_error_code() {
        Some(ConstraintViolation) => {
            Fault::reference("The data violates an identity or ownership constraint.")
        }
        Some(DatabaseBusy | DatabaseLocked) => Fault::new("Busy", "The store is busy."),
        Some(DiskFull) => Fault::new(
            "StorageFull",
            "There is not enough space to complete the operation.",
        ),
        Some(DatabaseCorrupt | NotADatabase) => {
            Fault::new("CorruptStore", "The store could not be verified.")
        }
        _ => Fault::new("StorageFailed", "Unable to access the browser data store."),
    }
}
fn location_error(_: std::io::Error) -> Fault {
    Fault::new(
        "StorageFailed",
        "Could not open the application data directory.",
    )
}
fn incompatible() -> Fault {
    Fault::new(
        "IncompatibleStore",
        "The database schema is unknown or has changed.",
    )
}

fn prepare_path(path: &Path) -> Result<(PathBuf, File)> {
    let parent = path
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .unwrap_or(Path::new("."));
    let mut builder = std::fs::DirBuilder::new();
    #[cfg(unix)]
    {
        use std::os::unix::fs::DirBuilderExt;
        builder.mode(0o700);
    }
    builder
        .recursive(true)
        .create(parent)
        .map_err(location_error)?;
    let path = parent
        .canonicalize()
        .map_err(location_error)?
        .join(path.file_name().ok_or_else(Fault::denied)?);
    let mut lock = path.as_os_str().to_owned();
    lock.push(".writer");
    let lock = PathBuf::from(lock);
    let mut options = OpenOptions::new();
    options.read(true).write(true).create(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options
            .mode(0o600)
            .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK);
    }
    if lock.is_symlink() || path.is_symlink() {
        return Err(Fault::denied());
    }
    let file = options.open(&lock).map_err(location_error)?;
    validate_file(&file)?;
    file.try_lock()
        .map_err(|_| Fault::new("RootBusy", "Another core owns this data directory."))?;
    let db = options.open(&path).map_err(location_error)?;
    validate_file(&db)?;
    Ok((path, file))
}

fn validate_file(file: &File) -> Result<()> {
    let metadata = file.metadata().map_err(location_error)?;
    if !metadata.is_file() {
        return Err(Fault::denied());
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        if metadata.nlink() != 1 || metadata.mode() & 0o022 != 0 {
            return Err(Fault::denied());
        }
    }
    Ok(())
}

impl Store {
    pub fn open(path: Option<&Path>) -> Result<Self> {
        let (mut conn, lease) = if let Some(path) = path {
            let (file, lease) = prepare_path(path)?;
            let flags = OpenFlags::SQLITE_OPEN_READ_WRITE
                | OpenFlags::SQLITE_OPEN_NO_MUTEX
                | OpenFlags::SQLITE_OPEN_NOFOLLOW;
            (
                Connection::open_with_flags(file, flags).map_err(database_error)?,
                Some(lease),
            )
        } else {
            (Connection::open_in_memory().map_err(database_error)?, None)
        };
        conn.busy_timeout(Duration::from_millis(1000))
            .map_err(database_error)?;
        conn.execute_batch("PRAGMA foreign_keys=ON; PRAGMA temp_store=MEMORY; PRAGMA trusted_schema=OFF;
            PRAGMA secure_delete=ON; PRAGMA synchronous=FULL; ATTACH DATABASE ':memory:' AS ephemeral;").map_err(database_error)?;
        let (id,version,tables):(i64,i64,i64)=conn.query_row(
            "SELECT (SELECT application_id FROM pragma_application_id),(SELECT user_version FROM pragma_user_version),count(*) FROM main.sqlite_schema",
            [],|r| Ok((r.get(0)?,r.get(1)?,r.get(2)?))).map_err(database_error)?;
        let empty = (id, version, tables) == (0, 0, 0);
        let checksum = Sha256::digest(SCHEMA.as_bytes());
        if !empty {
            if id != APPLICATION_ID || version != VERSION {
                return Err(incompatible());
            }
            let stored: Vec<u8> = conn
                .query_row(
                    "SELECT checksum FROM main.schema_migrations WHERE version=?1",
                    [VERSION],
                    |r| r.get(0),
                )
                .map_err(|_| incompatible())?;
            if stored != checksum.as_slice() {
                return Err(incompatible());
            }
        }
        conn.execute_batch("PRAGMA main.journal_mode=DELETE;")
            .map_err(database_error)?;
        let tx = conn
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .map_err(database_error)?;
        for schema in if empty {
            &["main", "ephemeral"][..]
        } else {
            &["ephemeral"][..]
        } {
            tx.execute_batch(&SCHEMA.replace("@schema", schema))
                .map_err(database_error)?;
            tx.execute(
                &format!("INSERT INTO {schema}.schema_migrations VALUES(?1,?2)"),
                params![VERSION, checksum.as_slice()],
            )
            .map_err(database_error)?;
            tx.execute_batch(&format!("PRAGMA {schema}.application_id={APPLICATION_ID};PRAGMA {schema}.user_version={VERSION};")).map_err(database_error)?;
        }
        tx.commit().map_err(database_error)?;
        Ok(Self {
            conn,
            _lease: lease,
        })
    }
    pub fn transact<T>(&mut self, apply: impl FnOnce(&View<'_>) -> Result<T>) -> Result<T> {
        let tx = self.conn.transaction().map_err(database_error)?;
        let result = apply(&View {
            conn: &tx,
            durable: Cell::new(false),
            private: Cell::new(false),
            owners: RefCell::default(),
        })?;
        tx.commit().map_err(database_error)?;
        Ok(result)
    }
}

impl View<'_> {
    fn changed(&self, zone: Zone) {
        match zone {
            Zone::Durable => self.durable.set(true),
            Zone::Private => self.private.set(true),
        }
    }
    pub fn has_durable_changes(&self) -> bool {
        self.durable.get()
    }

    pub fn has_changes(&self) -> bool {
        self.durable.get() || self.private.get()
    }
    pub fn configuration(&self) -> Result<Value> {
        let db = self.conn;
        let mode: String = db
            .pragma_query_value(None, "journal_mode", |r| r.get(0))
            .map_err(database_error)?;
        let sync: i64 = db
            .pragma_query_value(None, "synchronous", |r| r.get(0))
            .map_err(database_error)?;
        let fk: bool = db
            .pragma_query_value(None, "foreign_keys", |r| r.get(0))
            .map_err(database_error)?;
        Ok(
            json!({"schemaVersion":VERSION,"journalMode":mode,"synchronousLevel":sync,"foreignKeysEnabled":fk}),
        )
    }
    pub fn setting<T: serde::de::DeserializeOwned + Default>(&self, key: &str) -> Result<T> {
        let value: Option<String> = self
            .conn
            .query_row("SELECT value FROM main.settings WHERE key=?1", [key], |r| {
                r.get(0)
            })
            .optional()
            .map_err(database_error)?;
        Ok(value
            .map(|s| serde_json::from_str(&s))
            .transpose()?
            .unwrap_or_default())
    }
    pub fn set_setting(&self, key: &str, value: &impl serde::Serialize) -> Result<()> {
        self.conn.execute("INSERT INTO main.settings(key,value) VALUES(?1,?2) ON CONFLICT(key) DO UPDATE SET value=excluded.value",
            params![key,serde_json::to_string(value)?]).map_err(database_error)?;
        self.changed(Zone::Durable);
        Ok(())
    }
    pub fn find_operation(
        &self,
        id: Uuid,
        digest: Option<&[u8]>,
        now: u64,
    ) -> Result<Option<Value>> {
        for schema in ["main", "ephemeral"] {
            type Receipt = (Option<Vec<u8>>, Option<String>);
            let row: Option<Receipt> = self
                .conn
                .query_row(
                    &format!(
                        "SELECT digest,result FROM {schema}.operations WHERE id=?1 AND expires>?2"
                    ),
                    params![id.to_string(), now as i64],
                    |r| Ok((r.get(0)?, r.get(1)?)),
                )
                .optional()
                .map_err(database_error)?;
            if let Some(receipt) = row {
                let (Some(stored), Some(value)) = receipt else {
                    return if digest.is_some() {
                        Err(Fault::new(
                            "Retired",
                            "The operation's data has been erased.",
                        ))
                    } else {
                        Ok(None)
                    };
                };
                if digest.is_some_and(|d| d != stored) {
                    return Err(Fault::new(
                        "Conflict",
                        "The operation key already identifies another request.",
                    ));
                }
                return Ok(Some(serde_json::from_str(&value)?));
            }
        }
        Ok(None)
    }
    pub fn save_operation(&self, id: Uuid, digest: &[u8], result: &Value, now: u64) -> Result<()> {
        let schema = if self.private.get() || !self.durable.get() {
            "ephemeral"
        } else {
            "main"
        };
        self.conn
            .execute(
                &format!("DELETE FROM {schema}.operations WHERE expires<=?1"),
                [now as i64],
            )
            .map_err(database_error)?;
        self.conn
            .execute(
                &format!("INSERT INTO {schema}.operations VALUES(?1,?2,?3,?4)"),
                params![
                    id.to_string(),
                    digest,
                    serde_json::to_string(result)?,
                    (now + RECEIPT_TTL) as i64
                ],
            )
            .map_err(database_error)?;
        for (&profile, &history) in self.owners.borrow().iter() {
            self.conn
                .execute(
                    &format!("INSERT INTO {schema}.operation_profiles VALUES(?1,?2,?3)"),
                    params![id.to_string(), profile.to_string(), history],
                )
                .map_err(database_error)?;
        }
        Ok(())
    }
    fn retire_operations(&self, zone: Zone, profile: &str, only_history: bool) -> Result<()> {
        // A batch involving multiple profiles can have its receipt in memory.
        // A private operation must never issue a write on the durable database.
        for schema in ["ephemeral", "main"] {
            if zone == Zone::Private && schema == "main" {
                continue;
            }
            let retired = format!(
                "SELECT operation_id FROM {schema}.operation_profiles WHERE profile_id=?1 AND (NOT ?2 OR wrote_history)"
            );
            self.conn.execute(
                &format!("UPDATE {schema}.operations SET digest=NULL, result=NULL WHERE id IN ({retired})"),
                params![profile, only_history]
            ).map_err(database_error)?;
            self.conn
                .execute(
                    &format!(
                        "DELETE FROM {schema}.operation_profiles WHERE operation_id IN ({retired})"
                    ),
                    params![profile, only_history],
                )
                .map_err(database_error)?;
        }
        Ok(())
    }
}
