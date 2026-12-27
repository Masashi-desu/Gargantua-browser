# ADR-0004: SQLite data partition と二層 HTTP cache

状態: Accepted
決定日: 2026-07-11

> 2026 年 12 月 27 日にSQLite の所有者とスキーマの扱いを [ADR-0006](ADR-0006-rust-core-and-native-hosts.md) で更新しました。以下は当初の判断です。

## Context

profile metadata、browser data、dashboard / extension / agent の任意構造化データ、audit、shared HTTP cache metadata を local に永続化する必要がある。profile isolation、migration、crash safety を保ちながら dependency と supply-chain を増やしすぎないことも要件である。

また各 engine の cache を維持したまま、その背後に shared Network Service を置く。ただし WebKit と HTTPS の公開 API 制約を無視できない。

## Decision: SQLite

初期版は macOS system `libsqlite3` を使い、Swift actor が C API を薄く包む。GRDB / Core Data / custom ORM は初期 dependency にしない。SQL は repository ごとに明示し、migration に checksum を持たせる。

初期 primary DB は `browser.sqlite` 一つとし、profile 関連 table の `profile_id` foreign key、repository の必須 query parameter、Permission Broker で論理分離する。Network cache body / metadata と engine native store は別 store にする。外部 caller に database handle や SQL file path を渡さない。

### Connection policy

- application-support root はowner-only `.runtime.lock`を`O_NOFOLLOW`/`fstat`検証して
  `flock(LOCK_EX|LOCK_NB)`し、process内外を問わず同時に一つのCore/Data ownerだけが開く。
  lock取得はSQLite open、download orphan recovery、cache初期化より先に行う。
- 既存rootを起動時に`chmod`して安全化しない。symlink、owner不一致、group/world accessは
  targetを変更せずfail-closedとし、存在しないrootだけmode `0700`で作成する。
- DB file ごとに actor-owned single read/write connection を既定にする。
- open flags は read-write/create と serialized mode、busy timeout は 5 秒にする。
- `PRAGMA foreign_keys=ON` を connection ごとに必ず設定する。SQLite は foreign key enforcement が runtime 既定 off で、connection ごとの有効化が必要と説明している（[SQLite foreign keys](https://www.sqlite.org/foreignkeys.html)）。
- `PRAGMA synchronous=FULL` を検証し、durability を throughput より優先する。
- write は明示 transaction、migration は `BEGIN IMMEDIATE`、失敗時 rollback。
- statement は必ず bind parameter を使い、identifier の動的挿入を許可しない。
- schema / integrity check failure は DB を上書きせず read-only recovery に移る。

SQLiteのfile lockはtransactionの衝突を直列化できても、別々に起動したBrowser Core snapshotの
整合性を保証しない。特に二つ目のRuntimeが起動時recoveryを走らせると、一つ目のprocessが所有する
download stagingをorphanと誤認できる。このため複数Runtimeによる同一root共有はread/writeとも許可せず、
外部processはauthoritative app instanceのAutomation Gatewayへ接続する。

### Journal mode

初期既定は **rollback journal (`journal_mode=DELETE`)** とする。WAL は patched SQLite と concurrency test を確認するまで有効にしない。

SQLite project は 2026-03 に、複数 connection が別 thread/process で同時 write/checkpoint する WAL database に rare corruption を起こし得る WAL-reset bug を公表した。影響範囲は 3.7.0–3.51.2、修正版は 3.51.3、backport は 3.44.6 / 3.50.7 とされている（[SQLite WAL-reset bug](https://sqlite.org/wal.html#the_wal_reset_bug)）。OS bundled library の patch provenance を app が制御できないため、system SQLite + WAL を無条件に採用しない。

single connection actor は同時 writer を防ぐが、将来別 process reader / checkpoint を増やす前に bundled patched SQLite または OS version matrix を確認する。WAL を採用する場合も SQLite が「同時 write transaction は一つ」とする制約を前提に single writer を維持する（[SQLite transactions](https://www.sqlite.org/lang_transaction.html)）。

## Primary DB model

browser standard data と arbitrary data は同じ primary file に置くが table / repository を分ける。profile-scoped table は `profile_id REFERENCES profiles(id) ON DELETE CASCADE` を持ち、profile 削除を transaction にする。route / permission の nullable profile は global policy を表す場合だけ許可する。

```text
profiles(...)
windows(profile_id, ...)
tabs(window_id, profile_id, ...)
history(profile_id, ...)
bookmarks(...)
downloads(...)
permission_grants(...)
dashboards(...)
extensions(...)
url_rules(...)
arbitrary_data(profile_id, namespace, owner_kind, owner_id, record_key, schema_version, ...)
settings(...)
audit_log(...)
schema_migrations(version, name, applied_at)
```

`arbitrary_data` は `(profile_id, namespace, owner_kind, owner_id, record_key)` unique。namespace は 128 UTF-8 bytes 以下の `[A-Za-z0-9._-]`。初期 payload は versioned `Codable` BLOB とし、stable schema では media type、etag、record / namespace quota を追加する。large file は content-addressed blob broker に逃がす。

owner と grant は別である。extension を disable / uninstall しても user が明示削除するまで data retention policy に従い保留できるが、principal は access できない。schema upgrade は namespace owner の migration version と backup / rollback 手順を通す。profile 別 DB sharding は export/delete latency、DB size、separate-key encryption 等の測定値が必要性を示した場合に置換 ADR で導入する。

### Secret

Bearer token、private key、client certificate、workspace bookmark encryption key、cookie canonical value を SQLite に平文保存しない。小さな secret は Keychain に置き DB には opaque reference を保存する（[Keychain Services](https://developer.apple.com/documentation/security/keychain-services)）。SQLite file の機密性は App container / FileVault に依存するため、portable encrypted profile が必要になった時点で SQLCipher 等を別 ADR で評価する。

## External data API

通常 API は namespace-scoped operation だけ提供する。

- `data.get/list/put/delete`
- compare-and-swap (`etag`)
- bounded query DSL（key prefix、updated range、limit、cursor）
- namespace export/import（schema version と digest 付き）

`sqlite.execute(sql)` は提供しない。developer mode の read-only SQL を追加する場合も専用 snapshot、SQLite authorizer、statement timeout、progress handler、row/byte limit を用い、write、DDL、PRAGMA、ATTACH、extension loading、Core secret table を拒否する。

## Decision: two-level cache

L1 は WebKit / CEF native cache、L2 は Network Service の profile-partitioned HTTP cache とする。L2 metadata は SQLite、body は SHA-256 content-addressed file。metadata commit 前に temporary body を fsync / rename し、orphan body は GC できるようにする。

### Cache key / partition

key material:

- profile cache partition ID（raw ProfileID とは別の random value）
- top-frame site partition
- normalized URL
- method（初期は GET / HEAD のみ）
- `Vary` で選ばれた request header digest
- representation coding / range identity

private profile は memory-only L2。profile をまたぐ dedup は body hash file の storage optimization に限り、authorization check は metadata partition で行う。他 profile が同 hash を持つ事実を API / timing から観測できないようにする。

### RFC behavior

[RFC 9111](https://www.rfc-editor.org/rfc/rfc9111.html) に従い、`no-store`、`private`、Authorization、freshness、validators、age、Vary、partial content を扱う。未実装 directive を見たときに permissive に cache しない。Set-Cookie を cache identity として保存せず、Cookie 処理は engine native store に任せる。

resource lease は tab switch 中の body eviction を防ぐ一時 pin で、期限と総量上限を持つ。switch 完了 / cancel / timeout で release する。

### Engine connection

- WebKit: macOS 14+ `WKWebsiteDataStore.proxyConfigurations` に loopback HTTP CONNECT proxy を load 前に設定する（[WKWebsiteDataStore proxy](https://developer.apple.com/documentation/webkit/wkwebsitedatastore/proxyconfigurations-6g21z)、[Network ProxyConfiguration](https://developer.apple.com/documentation/network/proxyconfiguration)）。
- CEF: `--proxy-server` / context preference。加えて request interception で cache hit response を返せる capability を持つ（[CEF network layer](https://chromiumembedded.github.io/cef/general_usage#network-layer)）。
- Network Service 自身の `URLSession`: prefetch、revalidate、API page fetch に利用する。engine Cookie を勝手に複製しない。

### HTTPS limitation

通常の HTTPS proxy は CONNECT tunnel 内の TLS representation を見ない。従って L2 はその body を cache できない。WebKit custom scheme は HTTP(S) の drop-in interception ではない。この制約を隠す TLS MITM を通常機能にしない。

engine switch result は各 resource を `reused`, `revalidated`, `refetched`, `not-observable`, `policy-forbidden` に分類する。同じ URL は常に target に渡すが、同じ bytes を保証できないケースを UI / automation result に返す。

test-only TLS capture/replay を検討する場合の gate:

1. ephemeral per-session CA。system Keychain の global trust storeへ install しない。
2. adapter がその session / proxy / hostname にだけ certificate exception を許す。
3. `ignore_certificate_errors` の global flag を使わない。
4. client certificate、pinning、auth/private/no-store、banking 等の deny policy。
5. visible indicator、explicit consent、automatic teardown、audit。
6. independent security review と regression suite。

この gate を通るまで roadmap 上 `Experimental` のままとする。

## Failure / recovery

- Network Service crash: L1 は残る。proxy connection は fail-closed し、再起動か user-approved direct mode を選ぶ。
- cache DB corruption: body filesを配信せず metadata rebuild。origin data として扱わない。
- disk pressure: expired/unleased/public body から profile-fair LRU。private profile memory cache は即時破棄可能。
- profile deletion: engine session close -> L1 native store delete -> L2 metadata delete -> unreferenced body GC -> DB/Keychain delete。
- migration failure: original DB を保持し、新 binary で destructive auto-repair しない。

## Consequences

- 初期 dependency と supply-chain が小さい。
- ORM convenience はなく repository / migration test を自前で保守する。
- rollback journal + single connection は write throughput より correctness を優先する。
- HTTPS resource の完全共有は public WebKit API / end-to-end TLS のため限定的である。
- cache reuse の正確な report が engine compatibility test の有用な証跡になる。
