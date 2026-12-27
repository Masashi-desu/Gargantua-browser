# FFI とメモリ所有権

FFI は同一プロセスで Rust とネイティブ言語を接続する境界です。iOS は Swift から、Android は Kotlin と JNI を介して呼びます。デスクトップ上でも単体試験で同じ境界を利用できます。別プロセスに必要な権限分離は [IPC](../02-ipc/README.md) が担います。

## アーキテクチャ図

![「同一プロセス内での所有権」のアーキテクチャ図](architecture.svg)

[画面側](../03-ui/README.md)がランタイムのハンドルを保持し、Rust が結果バッファを確保します。同じプロセスで障害も共有するため、別の権限で実行する場合は [IPC](../02-ipc/README.md) を使います。

## シーケンス図

![「要求の送信からバッファ解放まで」のシーケンス図](sequence.svg)

ABI の一致を確認した後の例です。`submit` が戻った後は入力を再利用できます。結果は `drain` で受け取り、発行側の `release` を一度だけ呼びます。

## 接続と所有者

定義は `core/bridge/include/gargantua_core.h`、実装は `core/bridge/src/lib.rs` と `mailbox.rs` です。C ABI の版は 1 です。iOS の `RustCoreConnection` と Android の `CoreBridge` が結果とチケットの一致を検証します。

| 関数 | 入力と出力 | 実行条件 |
|---|---|---|
| `ga_core_abi_version` / `ga_core_buffer_size` | ABI 番号、構造体サイズ | 初回の接続前に照合 |
| `ga_core_open` | ABI、UTF-8 絶対パス → ハンドル | NULL と長さ 0 はメモリ上だけで動作 |
| `ga_core_submit` | 借用した JSON → チケット | 返るまでに入力をコピー。完了は別に取得 |
| `ga_core_drain` | ハンドルと待機時間 → `ga_core_buffer` | 0 ms は待機せず、結果がなければ `GA_CORE_EMPTY` |
| `ga_core_release` | 結果のトークン | 読み取り完了後に 1 回だけ解放 |
| `ga_core_cancel` | ハンドルとチケット | 未実行なら取消。実行中の結果は残す |
| `ga_core_abandon` | ハンドルとチケット | 未実行なら取消、実行中なら返信のみ破棄 |
| `ga_core_close` | ハンドル | 受付停止とワーカー終了。受取済みのバッファは解放まで有効 |

## スレッドと停止

コアのワーカーが要求を順番に実行します。最大 32 件のチケットとバイト数の上限を持ち、容量を使い切ると `GA_CORE_BUSY` になります。UI スレッドを止めず、Swift の専用キューまたは Kotlin の IO ディスパッチャーから結果を取り出します。ワーカーから UI を直接呼ぶ経路はありません。

応答待ちを打ち切った場合は `abandon` で遅延応答が次の要求に混ざることを防ぎます。確定した操作は取り消されません。冪等性キーを付けた変更の結果は [IPC と共通の照会方法](../02-ipc/README.md) で確認します。

## 異常系

ハンドル、入力サイズ、UTF-8、二重解放、二重終了、キューの飽和を検査します。FFI を呼ぶプロセスの異常終了ではコアも終了します。再起動時には新しいハンドルで `runtime.recover` を呼び、通常タブだけを再構成します。

macOS の `GargantuaCEFBridge.h` は CEF 専用の別 ABI です。Rust 側の ABI 番号と独立に扱います。
