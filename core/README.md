# Gargantua Core

全端末のブラウザ状態を管理する Rust ワークスペースです。1 つのデータディレクトリにつき 1 つのランタイムが更新を確定します。描画、Cookie、OS のファイル選択、カメラなどの実デバイスはランタイムの外側にあります。

| クレート | 責務 | 最初に読むファイル |
|---|---|---|
| `gargantua-contracts` | バージョン、要求・応答、識別子、エラー | [lib.rs](contracts/src/lib.rs)・[model.rs](contracts/src/model.rs) |
| `gargantua-domain` | URL 入力・振り分け、タブの再開と切り替え、権限の判定 | [routing.rs](domain/src/routing.rs)・[tabs.rs](domain/src/tabs.rs)・[policy.rs](domain/src/policy.rs) |
| `gargantua-store` | SQLite の所有、制約、冪等性、削除 | [lib.rs](store/src/lib.rs)・[schema.sql](store/src/schema.sql) |
| `gargantua-runtime` | 接続ごとの状態、操作の順序、保存と失効の調停 | [lib.rs](runtime/src/lib.rs)・[セッション](runtime/src/sessions.rs)・[メディア](runtime/src/media.rs) |
| `gargantua-bridge` | モバイル向け C ABI と macOS 向けサービス | [C ヘッダー](bridge/include/gargantua_core.h)・[フレーム](bridge/src/transport.rs) |

Windows と Linux では [Rust の親プロセス](../desktop/supervisor/src/core.rs) がランタイムを直接所有し、子ホストごとに操作と参照範囲を絞ります。CEF の子ホストや Web コンテンツにコアの全メソッドを公開しないでください。

## ビルドとテスト

Rust 1.90 以上の stable、Cargo、ホストの C コンパイラを用意し、リポジトリのルートで実行します。すべての OS で `rusqlite` の `bundled` 機能を使い、`Cargo.lock` で固定した SQLite をコアに静的リンクします。macOS と iOS のパッケージ検査は、実行ファイルにシステム SQLite への未解決参照がある場合に失敗します。

```sh
cargo build --locked -p gargantua-bridge
cargo fmt --all --check
cargo test --locked --workspace
cargo clippy --locked --workspace --all-targets -- -D warnings
```

[入出力の比較テスト](bridge/tests/transport.rs) は同じ操作列を C ABI とサービスに流します。さらに、同じ DB を C ABI → 子プロセス → C ABI の順で開き、要求 ID を変えて再試行しても、履歴やブックマーク、プロフィールが増えないことを検査します。[結合テスト](runtime/tests/acceptance.rs) は通常・プライベートの分離、切り替え競合、遅れて届く通知、権限、障害復帰を検査します。[永続化テスト](store/tests/persistence.rs) は保存先の取り違えと同時起動も扱います。専用の一時ディレクトリかメモリを用い、利用中の DB に接続しません。

## 1 件の操作を追う

1. サービスは `gargantua-core --database 絶対パス` または `--memory` で起動します。親が所有する標準入出力に、4 バイトのビッグエンディアン長と UTF-8 の JSON を送ります。端末に直接書く用途や公開 HTTP サーバーとしては使えません。FFI では長さ付きバッファで JSON 本体だけを渡します。
2. `system.hello` でバージョン 1、毎回新しい `nonce`、必要な機能を合意します。応答の `nonce`、`connectionId` と上限を検査します。1 接続に 1 回です。コールドスタートで `runtime.recover` を実行し、現在のエンジンを `engine.register` で登録します。
3. `state.snapshot` から通常プロフィールを読みます。初回は `profile.create`、続いて `tab.open` で論理タブを作ります。外部 URL は `route.open` を通し、選択待ちになった場合だけ本人が決めます。
4. `session.bind` でタブとエンジンを結び、`session.begin` で遷移を開始します。`session.event` はセッション・表示面・遷移がすべて一致する場合だけ反映します。`state.changes` は変更された操作の一覧です。欠落時はスナップショットを読み直します。
5. 同じ更新を通信断のあとに照会するには `meta.idempotencyKey` に設定した UUID を `operation.get` の `operationId` に渡します。同じキーで要求内容を変えると競合します。保存済みの結果には最長 24 時間の有効期間があります。データ削除時には関連する結果を無効化します。`Unknown` は未実行の証明になりません。承認や `switch.commitLive` は再利用できません。

日付は Unix ミリ秒、コマンド引数は `profileId`、エンティティのフィールドは `profileID` です。`meta.requestId` は `id` と一致させ、`meta.traceId` もゼロ以外の UUID にします。最大フレームは 32 MiB、受付後の実行予算は要求期限までの残り時間と 30 秒の短い方です。[ブリッジの詳細](../docs/02-bridges/README.md) も参照してください。

## データ境界

- 新規 DB はスキーマ v4 です。アプリケーション ID、版、スキーマのチェックサムが異なる DB は開きません。旧版を自動変換・削除しません。
- SQLite の `main` に通常のレコードを置き、プライベートの同形テーブルをメモリ内に接続します。通常の DB と別に永続的なプライベート DB を作る処理はありません。
- `runtime.recover` は指定範囲の未完了ダウンロードを失敗にし、使えなくなった参照を破棄します。OS 側で保存済みか分からないファイルに対して自動で再書き込みしません。
- プロバイダの認証情報、セッションの Cookie、描画フレーム、OS ハンドルは渡しません。操作結果を丸ごとログに出さないでください。

## 任意のクラウド同期

Mac・iOS・Android のプロフィール編集では、`profile.update` に編集開始時の `original` と保存時の `value` を渡します。コアは書き込み時点のプロフィールを読み、変更した名前・外観・設定項目だけを同じトランザクション内で反映します。編集中に受信した別の項目は維持します。

[専用の内部操作](runtime/src/sync/mod.rs) は `sync.v1` を使います。信頼した親プロセス・アプリとコアの間だけで同期キーと共有データを扱います。`sync.*` には `meta.idempotencyKey` を指定できません。キー、本文、応答を操作結果のキャッシュに残さないためです。WebDAV の認証情報やクラウドのアカウントはこの経路を通りません。

| メソッド | 入力と結果 |
|---|---|
| `sync.key` | OS の乱数で 256 ビットのキーを発行します。`G1-` で始まる文字列には入力ミスの検出用に 4 バイトのチェックサムが付きます。 |
| `sync.identity` | `key` を検査して端末 ID、グループを示す `prefix` と `fileName` を返します。 |
| `sync.import` | `key`、`deviceName`、`sections`、`fileName`、`payload` から認証・検証・統合を行い、`version` と通常データの変更有無 `changed` を返します。 |
| `sync.export` | 同じ共通引数から `fileName`、`payload`、`version` を返します。毎回暗号文が変わるため、内容の一致判定には `version` を使います。 |
| `sync.library` | 端末・プロフィール別のタブ、ホームの概要、ほかの端末で削除したプロフィール ID を返します。 |
| `sync.home.stage` / `sync.home` | 選択したプロフィールに公開用の静的ファイルを登録します。取得はプロフィール ID と版が両方一致するときに限ります。適用後は `installedVersion` を付けて登録し、処理中に届いた新版を上書きしません。 |

[共有可能なデータ](runtime/src/sync/model.rs)と [URL の除外規則](domain/src/sync.rs)を検証し、[変更の抽出](runtime/src/sync/project.rs)と[統合](runtime/src/sync/merge.rs)をローカルのトランザクション内で行います。項目の版と削除の記録、別端末のタブとホームは暗号化した同期管理用データに保存します。通常のテーブルにある履歴は管理用データに本文を複製しません。各クラウドからの読み書きはトランザクションの外です。

[ファイル形式](runtime/src/sync/crypto.rs) は `GCS1.` に続く Base64URL の中に 24 バイトのランダムな nonce と暗号文を持ちます。JSON を zlib で圧縮し、[XChaCha20-Poly1305](https://docs.rs/chacha20poly1305/latest/chacha20poly1305/) で認証付き暗号化します。ファイル名全体を追加認証データにします。クラウド事業者からはグループと端末を区別するランダム由来の識別子、サイズ、更新時刻は見えます。参加した端末はすべて同じキーを持つため、個々の端末の署名を保証する方式ではありません。

[複数端末テスト](runtime/tests/sync.rs)は `cargo test --locked --test sync` で実行します。[利用手順と図](../docs/04-data/04-handoff/README.md)も参照してください。
