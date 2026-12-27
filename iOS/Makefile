PROJECT = GargantuaMobile.xcodeproj
XCODE = xcodebuild -project $(PROJECT) -scheme GargantuaMobile -derivedDataPath .build/DerivedData
XCODEGEN = ../macOS/scripts/xcodegen-tool.sh
SIMULATOR_ARCHS ?= arm64 x86_64
.PHONY: generate simulator device packages test test-devices check

generate:
	LC_ALL=C LANG=C TZ=UTC $(XCODEGEN) generate --no-env --spec project.yml

simulator: generate
	$(XCODE) -destination 'generic/platform=iOS Simulator' ARCHS=$$(uname -m) ONLY_ACTIVE_ARCH=NO build

device: generate
	$(XCODE) -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO build

# Distribution signing uses an Apple development team outside this build.
packages: generate
	$(XCODE) -configuration Release -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO build
	$(XCODE) -configuration Release -destination 'generic/platform=iOS Simulator' ARCHS="$(SIMULATOR_ARCHS)" ONLY_ACTIVE_ARCH=NO build
	./scripts/package-preview.sh

test: generate
	@test -n "$(UDID)" || { echo "Pass the dedicated simulator UDID" >&2; exit 64; }
	$(XCODE) -destination 'platform=iOS Simulator,id=$(UDID)' test

test-devices:
	python3 scripts/test-devices.py

check:
	./scripts/check-xcode-project.sh
