# Gargantua repository instructions

- PC 版の画面や遷移先を改修・追加するときは、[UI の共通化規約](docs/02-bridges/03-ui/README.md#pc-版-ui-の共通化規約)と[レビュー項目](CONTRIBUTING.md#pc-版-ui-の変更とレビュー)に従う。役割と見た目、共通処理と OS 固有処理を分け、Overlay・Controls・Content の前後関係を保つ。
- 仕様を追加・変更・廃止したら、実装と同じ変更で該当する `docs/**/README.md` を更新する。導線・初期値・対応端末・権限・保存先・失敗時の挙動・公開する操作のうち影響する事項を記載し、関連する図、リンク、適合試験、各 README も照合する。
- 新しい設計ページは [CONTRIBUTING.md の規約](CONTRIBUTING.md#仕様とドキュメントの更新)に沿って作る。仕様変更時はルートで `npm run test:doc` を実行し、変更した仕様と資料、検証結果を報告する。仕様に影響しない実装整理ではその理由を説明し、形式だけの文書変更は行わない。
- `macOS/project.yml` is the source of truth for `macOS/Gargantua.xcodeproj`. Do not edit generated Xcode project files by hand.
- After changing app sources, resources, package products, build settings, Info.plist, entitlements, or XcodeGen inputs, run `cd macOS && make xcodegen`.
- Before ending any task, run `cd macOS && make xcodegen-check`. For code changes, run `make quality` as the final quality gate.
- Commit `project.yml`, the generated `Gargantua.xcodeproj`, and their shared scheme together. Never commit `xcuserdata`, DerivedData, or the downloaded XcodeGen tool cache.
- XcodeGen upgrades must update `.xcodegen-version`, `.xcodegen-sha256`, and the generated project in the same change.
