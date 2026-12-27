CREATE TABLE @schema.schema_migrations (
    version INTEGER PRIMARY KEY, checksum BLOB NOT NULL
);
CREATE TABLE @schema.settings (
    key TEXT PRIMARY KEY NOT NULL, value TEXT NOT NULL
);
CREATE TABLE @schema.profiles (
    id TEXT PRIMARY KEY NOT NULL, name TEXT NOT NULL, payload TEXT NOT NULL
);
CREATE TABLE @schema.windows (
    id TEXT PRIMARY KEY NOT NULL, profile_id TEXT NOT NULL REFERENCES profiles(id) ON DELETE CASCADE,
    updated_at REAL NOT NULL, payload TEXT NOT NULL, UNIQUE (id, profile_id)
);
CREATE TABLE @schema.tabs (
    id TEXT PRIMARY KEY NOT NULL, profile_id TEXT NOT NULL REFERENCES profiles(id) ON DELETE CASCADE,
    window_id TEXT NOT NULL REFERENCES windows(id) ON DELETE CASCADE,
    updated_at REAL NOT NULL, payload TEXT NOT NULL,
    FOREIGN KEY (window_id, profile_id) REFERENCES windows(id, profile_id) ON DELETE CASCADE
);
CREATE TABLE @schema.bookmarks (
    id TEXT PRIMARY KEY NOT NULL, profile_id TEXT NOT NULL REFERENCES profiles(id) ON DELETE CASCADE,
    parent_id TEXT REFERENCES bookmarks(id) ON DELETE SET NULL DEFERRABLE INITIALLY DEFERRED,
    sort_order INTEGER NOT NULL, payload TEXT NOT NULL
);
CREATE TABLE @schema.launcher_items (
    id TEXT PRIMARY KEY NOT NULL, profile_id TEXT NOT NULL REFERENCES profiles(id) ON DELETE CASCADE,
    sort_order INTEGER NOT NULL, payload TEXT NOT NULL
);
CREATE TABLE @schema.history (
    id TEXT PRIMARY KEY NOT NULL, profile_id TEXT NOT NULL REFERENCES profiles(id) ON DELETE CASCADE,
    visited_at REAL NOT NULL, payload TEXT NOT NULL
);
CREATE TABLE @schema.downloads (
    id TEXT PRIMARY KEY NOT NULL, profile_id TEXT NOT NULL REFERENCES profiles(id) ON DELETE CASCADE,
    updated_at REAL NOT NULL, payload TEXT NOT NULL
);
CREATE TABLE @schema.dashboards (
    id TEXT PRIMARY KEY NOT NULL, profile_id TEXT NOT NULL UNIQUE REFERENCES profiles(id) ON DELETE CASCADE,
    payload TEXT NOT NULL
);
CREATE TABLE @schema.permission_grants (
    id TEXT PRIMARY KEY NOT NULL, profile_id TEXT REFERENCES profiles(id) ON DELETE CASCADE,
    subject_key TEXT NOT NULL, scope TEXT NOT NULL, payload TEXT NOT NULL
);
CREATE TABLE @schema.url_rules (
    id TEXT PRIMARY KEY NOT NULL, profile_id TEXT REFERENCES profiles(id) ON DELETE CASCADE,
    priority INTEGER NOT NULL, updated_at REAL NOT NULL, payload TEXT NOT NULL
);
CREATE TABLE @schema.extensions (
    id TEXT PRIMARY KEY NOT NULL, name TEXT NOT NULL, payload TEXT NOT NULL
);
CREATE TABLE @schema.arbitrary_data (
    id TEXT PRIMARY KEY NOT NULL, profile_id TEXT NOT NULL REFERENCES profiles(id) ON DELETE CASCADE,
    namespace TEXT NOT NULL, owner_kind TEXT NOT NULL, owner_id TEXT NOT NULL,
    record_key TEXT NOT NULL, schema_version INTEGER NOT NULL CHECK(schema_version > 0),
    updated_at REAL NOT NULL, payload TEXT NOT NULL,
    UNIQUE (profile_id,namespace,owner_kind,owner_id,record_key)
);
CREATE TABLE @schema.audit_log (
    sequence INTEGER PRIMARY KEY AUTOINCREMENT, id TEXT NOT NULL UNIQUE, profile_id TEXT,
    timestamp REAL NOT NULL, payload TEXT NOT NULL
);
CREATE TABLE @schema.operations (
    id TEXT PRIMARY KEY NOT NULL, digest BLOB, result TEXT, expires INTEGER NOT NULL,
    CHECK ((digest IS NULL) = (result IS NULL))
);
-- Retired receipts contain only the random operation ID and expiry.
CREATE TABLE @schema.operation_profiles (
    operation_id TEXT NOT NULL REFERENCES operations(id) ON DELETE CASCADE,
    profile_id TEXT NOT NULL, wrote_history INTEGER NOT NULL,
    PRIMARY KEY(operation_id, profile_id)
);
CREATE INDEX @schema.operation_profile ON operation_profiles(profile_id, wrote_history);
CREATE INDEX @schema.operation_expiry ON operations(expires);
CREATE INDEX @schema.history_profile ON history(profile_id, visited_at DESC, id);
CREATE INDEX @schema.download_profile ON downloads(profile_id, updated_at DESC, id);
CREATE INDEX @schema.bookmark_profile ON bookmarks(profile_id, parent_id, sort_order, id);
CREATE INDEX @schema.tab_window ON tabs(window_id, updated_at, id);
CREATE INDEX @schema.window_profile ON windows(profile_id, updated_at, id);
CREATE INDEX @schema.launcher_order ON launcher_items(profile_id, sort_order, id);
CREATE INDEX @schema.event_profile ON audit_log(profile_id, timestamp DESC, sequence DESC);
