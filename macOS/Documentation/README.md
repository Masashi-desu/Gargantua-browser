# Gargantua macOS 設計文書

このディレクトリは、macOS 初期実装と将来の Windows / Linux / mobile 実装が共有する境界を定義する。コードが文書と異なる場合、未完了のロードマップ項目なのか、ADR を更新すべき設計変更なのかをレビューで明示する。

## 文書一覧

- [Architecture.md](Architecture.md): 全体構成、モジュール境界、主要フロー、データモデル
- [ADR-0001-platform.md](ADR-0001-platform.md): Swift / AppKit / SwiftUI と Browser Core の選定
- [ADR-0002-chromium.md](ADR-0002-chromium.md): Chromium 組み込み方式として CEF を選ぶ理由
- [ADR-0003-process-and-ipc.md](ADR-0003-process-and-ipc.md): プロセス分離、JSON-RPC、XPC への移行
- [ADR-0004-data-and-network.md](ADR-0004-data-and-network.md): SQLite、プロフィール分離、二層 HTTP キャッシュ
- [ADR-0005-workspace-extensions-servo.md](ADR-0005-workspace-extensions-servo.md): OpenVSCode Server、拡張機能、Servo plugin
- [Security.md](Security.md): 権限モデル、localhost API、脅威と対策
- [AutomationAPI.md](AutomationAPI.md): HTTP / WebSocket / CLI / MCP の利用方法
- [Roadmap.md](Roadmap.md): 実装段階と完了条件
- [ImplementationStatus.md](ImplementationStatus.md): 初期実装の要件対応とpreview/release境界

## ADR の状態

- `Accepted`: 実装の既定方針。変更には置換 ADR が必要。
- `Provisional`: feasibility / security spike 後に確定する方針。
- `Experimental`: 通常利用に公開せず、明示した開発用途に限る方針。

調査日は **2026-07-11**。外部ランタイムはバージョンを固定し、リリース時にリンク先の仕様とセキュリティサポート状況を再確認する。
