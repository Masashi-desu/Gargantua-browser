.PHONY: universal-preview native-probe cef-lifecycle rust build test app development-app development-signing-config cef cef-fetch cef-manifest-verify cef-source-verify cef-custom cef-custom-conformance cef-custom-release cef-custom-promote xcodegen xcodegen-check xcode-generate xcode-check xcode-build xcode-development-build xcode-open quality clean

rust:
	./scripts/build-rust.sh

build: xcode-check rust
	swift build

test: xcode-check rust
	swift test

app: xcode-check
	./scripts/build-app.sh

UNIVERSAL_ZIP ?= .build/universal/Gargantua-macOS-universal-preview.zip

universal-preview: xcode-check
	python3 -B scripts/package-universal.py "$(UNIVERSAL_ZIP)"

development-signing-config:
	./scripts/configure-development-signing.sh

development-app: xcode-check development-signing-config
	./scripts/build-development-app.sh

cef-fetch:
	./scripts/fetch-cef.sh

cef-manifest-verify:
	./scripts/verify-cef-artifact-manifest.py

cef:
	./scripts/build-cef-bridge.sh

native-probe:
	GARGANTUA_CEF_CONFORMANCE_SIGNING_IDENTITY=- python3 -B scripts/test-apple-engines.py

cef-lifecycle:
	GARGANTUA_CEF_CONFORMANCE_SIGNING_IDENTITY=- python3 -B scripts/cef_lifecycle.py

cef-source-verify:
	./scripts/verify-custom-cef-source.py

cef-custom: cef-source-verify
	./scripts/build-custom-cef.sh

cef-custom-conformance: cef-source-verify
	@test -n "$(GARGANTUA_CUSTOM_CEF_DISTRIBUTION_ROOT)" || \
	  (echo "set GARGANTUA_CUSTOM_CEF_DISTRIBUTION_ROOT" >&2; exit 64)
	@test -n "$(GARGANTUA_CUSTOM_CEF_CONFORMANCE_RECEIPT)" || \
	  (echo "set GARGANTUA_CUSTOM_CEF_CONFORMANCE_RECEIPT" >&2; exit 64)
	./scripts/run-custom-cef-conformance.py \
	  "$(GARGANTUA_CUSTOM_CEF_DISTRIBUTION_ROOT)" \
	  --architecture "$(or $(ARCH),$(shell uname -m))" \
	  --receipt "$(GARGANTUA_CUSTOM_CEF_CONFORMANCE_RECEIPT)"

cef-custom-release: cef-source-verify
	@test -n "$(GARGANTUA_CUSTOM_CEF_WORK_ROOT)" || \
	  (echo "set GARGANTUA_CUSTOM_CEF_WORK_ROOT" >&2; exit 64)
	@test -n "$(GARGANTUA_CUSTOM_CEF_RELEASE_ROOT)" || \
	  (echo "set GARGANTUA_CUSTOM_CEF_RELEASE_ROOT" >&2; exit 64)
	@test -n "$(GARGANTUA_CUSTOM_CEF_ARTIFACT_BASE_URL)" || \
	  (echo "set GARGANTUA_CUSTOM_CEF_ARTIFACT_BASE_URL" >&2; exit 64)
	./scripts/prepare-custom-cef-release.py \
	  --work-root "$(GARGANTUA_CUSTOM_CEF_WORK_ROOT)" \
	  --output "$(GARGANTUA_CUSTOM_CEF_RELEASE_ROOT)" \
	  --base-url "$(GARGANTUA_CUSTOM_CEF_ARTIFACT_BASE_URL)"

cef-custom-promote: cef-source-verify
	@test -n "$(GARGANTUA_CUSTOM_CEF_CANDIDATE_MANIFEST)" || \
	  (echo "set GARGANTUA_CUSTOM_CEF_CANDIDATE_MANIFEST" >&2; exit 64)
	./scripts/promote-custom-cef-manifest.py \
	  "$(GARGANTUA_CUSTOM_CEF_CANDIDATE_MANIFEST)"

xcode-generate:
	./scripts/generate-xcode-project.sh

xcode-check:
	./scripts/check-xcode-project.sh

xcodegen: xcode-generate

xcodegen-check: xcode-check

xcode-build: xcode-check
	xcodebuild -project Gargantua.xcodeproj -scheme Gargantua -destination 'platform=macOS' -derivedDataPath DerivedData build

xcode-development-build: xcode-check development-signing-config
	./scripts/build-development-xcode-app.sh

xcode-open: xcode-check
	open Gargantua.xcodeproj

quality: xcode-check rust
	PATH="$$HOME/.cargo/bin:$$PATH" cargo fmt --manifest-path ../desktop/ui/Cargo.toml --check
	PATH="$$HOME/.cargo/bin:$$PATH" cargo test --manifest-path ../desktop/ui/Cargo.toml --locked
	PATH="$$HOME/.cargo/bin:$$PATH" cargo clippy --manifest-path ../desktop/ui/Cargo.toml --locked --all-targets -- -D warnings
	PATH="$$HOME/.cargo/bin:$$PATH" cargo test --locked --workspace
	PATH="$$HOME/.cargo/bin:$$PATH" cargo clippy --locked --workspace --all-targets -- -D warnings
	./scripts/verify-custom-cef-source.py
	./scripts/verify-cef-artifact-manifest.py
	./scripts/test-custom-cef-tooling.py
	$(MAKE) cef-lifecycle
	swift build -Xswiftc -warnings-as-errors
	swift test -Xswiftc -warnings-as-errors
	$(MAKE) native-probe
	xcodebuild -project Gargantua.xcodeproj -scheme Gargantua -destination 'platform=macOS' -derivedDataPath DerivedData build
	./scripts/verify-xcode-app.sh DerivedData/Build/Products/Debug/Gargantua.app
	GARGANTUA_CEF_CONFORMANCE_SIGNING_IDENTITY=- python3 -B scripts/test-apple-engines.py --desktop --app DerivedData/Build/Products/Debug/Gargantua.app

clean:
	swift package clean
	rm -rf DerivedData
