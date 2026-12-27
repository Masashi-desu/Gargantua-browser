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
- 認証情報、セッションの Cookie、ファイルの内容、描画フレーム、OS ハンドルは JSON に入れません。操作結果を丸ごとログに出さないでください。
