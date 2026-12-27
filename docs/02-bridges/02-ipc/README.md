# IPC とバージョン管理

異なる権限を持つプロセスを接続するための設計です。制御メッセージは既存の ADR-0003 に合わせてバージョン付き JSON-RPC 2.0 とし、接続相手の検証を先に行います。

## アーキテクチャ図

![「サービスに接続する前の検証」のアーキテクチャ図](architecture.svg)

同じ[制御メッセージ](../README.md)を使っても、シェルとエンジンホストで実行できる操作は異なります。受信側が検証した接続元に応じて許可範囲を決めます。

## シーケンス図

![「切断後に接続を復旧して結果を照会する」のシーケンス図](sequence.svg)

接続し直したら、結果が不明な操作を ID で照会します。版の共通範囲がなければ `Incompatible` で終了し、操作を受け付けません。

## プロセスの配置

| 対象 | 制御の経路 | 相手の確認 |
|---|---|---|
| macOS | Swift が `Contents/Helpers/gargantua-core` を起動。継承した標準入出力のパイプを使用 | ヘルパーの署名・識別子、アプリとの署名関係、実行中プロセスを照合 |
| Windows | Rust がプロフィールごとに CEF bootstrap を起動。専用パイプで接続 | 生成した子にプロフィールを固定し、CEF 版・API・nonce を照合 |
| Linux | Rust がプロフィールごとに `gargantua-host` を起動。専用パイプで接続 | 実行ファイルと同梱ライブラリを固定し、接続ごとに許可する操作を限定 |
| モバイル | アプリ内の [FFI](../01-ffi/README.md) | C ABI、構造体サイズ、コアの版と必須機能 |

macOS は `GargantuaBridge/RustCoreConnection.swift`、Windows・Linux は `desktop/supervisor/src/process.rs` と `desktop/host/connection.cc` が接続を持ちます。デスクトップのコア制御に公開 HTTP ポートは使いません。別インスタンスから外部リンクを引き渡すときは、Windows・Linux の `activation.rs` がローカル IPC と起動ごとのトークンを使います。

## モジュール間の経路

- macOS はアプリ内の Swift が WebKit と CEF を操作します。Rust サービスにネイティブビューやファイルハンドルを移しません。サービスの終了を検出すると古い参照を破棄して新しい接続で通常タブを読み直します。
- Windows・Linux は Rust 親プロセスが DB を所有します。ホストからの `window.state` は割り当て済みのプロフィールの状態に限定されます。別のプロフィールのタブ ID を送っても権限が移ることはありません。あるホストの復旧で別のホストのダウンロードを失敗扱いにしません。
- 描画と入力は [ネイティブビュー](../05-surface/README.md) が直接処理します。ファイル選択は [OS 側](../06-platform/README.md) で完結し、状態だけがコアへ戻ります。

## 接続開始

1. 起動側が実行先と役割を決め、専用の読み書き経路を作ります。
2. コアに `system.hello` で `minVersion`、`maxVersion`、一度限りの `nonce` を送り、必要に応じて `requiredFeatures` と `maxFrameBytes` を指定します。コアは `connectionId`、`features`、`buildId`、現在の版と上限を返します。
3. 必須機能が欠けている場合や 1 つの接続で再度交渉した場合は `Incompatible` を返します。Windows・Linux の CEF ホストは別途 `cefVersion`、`apiVersion` を親と照合します。
4. 新しい接続では以前のセッションや承認を破棄します。異常終了後の復帰は [データと保存](../../04-data/README.md) を参照してください。

バイトストリームでは 4 バイトのビッグエンディアン長と UTF-8 の JSON 本文を運びます。最大 32 MiB で、合意した上限を超えるフレームを拒否します。C ABI の引数にはこの 4 バイトを付けません。

## 応答なしと再接続

書き込み時に `meta.idempotencyKey` を設定した場合は、その UUID を `operation.get` の `operationId` に渡します。`Committed` は確定済みの結果、`Unknown` は有効な記録がないことを示します。同じキーと同じ入力なら元の結果を返し、異なる内容なら `Conflict` です。保存期間は最長 24 時間で、データの消去によっても無効化されます。未確認の書き込みや POST を自動で再送しません。

## 検証条件

版の不一致、途中で切れたフレーム、サイズ超過、期限切れ、同じ要求の再送とホスト再起動を試します。`core/bridge/tests/transport.rs`、`macOS/Tests/NativeProbe/BrowserProbe.swift` と `desktop/tests/smoke.py` が入口です。
