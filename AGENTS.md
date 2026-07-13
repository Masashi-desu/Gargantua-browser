# Gargantua repository instructions

- `macOS/project.yml` is the source of truth for `macOS/Gargantua.xcodeproj`. Do not edit generated Xcode project files by hand.
- After changing app sources, resources, package products, build settings, Info.plist, entitlements, or XcodeGen inputs, run `cd macOS && make xcodegen`.
- Before ending any task, run `cd macOS && make xcodegen-check`. For code changes, run `make quality` as the final quality gate.
- Commit `project.yml`, the generated `Gargantua.xcodeproj`, and their shared scheme together. Never commit `xcuserdata`, DerivedData, or the downloaded XcodeGen tool cache.
- XcodeGen upgrades must update `.xcodegen-version`, `.xcodegen-sha256`, and the generated project in the same change.
