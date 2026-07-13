# Gargantua custom CEF source boundary

`source.json` pins the upstream CEF commit, Chromium tag and verified CEF automation tool used
to produce a Gargantua-owned binary distribution. Chromium source is never committed here and
must remain a clean upstream checkout plus the ordered files declared by
`patches/series.json`.

Patch entries have this shape:

```json
{
  "id": "chrome-extension-loader",
  "target": "chromium",
  "file": "chrome-extension-loader.patch",
  "sha256": "<64 lowercase hex characters>"
}
```

`target` is either `cef` or `chromium`. Keep policy, profile ownership, permission prompts and
package validation in Gargantua. Chromium patches should expose only the smallest mechanism that
cannot be implemented through the supported CEF API.

The first patch adds a deliberately small private ABI to CEF's Chrome-backed profile:

- `gargantua_cef_extension_api_version()` identifies the private ABI.
- `gargantua_cef_load_unpacked_extension(...)` loads a previously validated unpacked extension into
  the initialized profile selected by its exact CEF cache path.
- `gargantua_cef_set_unpacked_extension_enabled(...)` enables or disables that extension in the
  same profile; disabling an extension persists Chromium's user-action disable reason.
- `gargantua_cef_disable_all_unpacked_extensions(...)` resets every command-line/unpacked
  extension before Gargantua reapplies the profile's enabled set, so removed bindings cannot stay
  active in Chromium's persisted profile.

This keeps Chromium internals out of the Swift/Objective-C++ bridge and confines update-sensitive
code to one CEF translation unit. It does not claim Chrome Web Store compatibility; Gargantua still
owns package validation, permission grants, enablement and the profile-to-path mapping. The result
must not be published as a Gargantua custom artifact until the custom build and conformance gates
pass; `cef.version.json` therefore continues to identify the official upstream binary for now.

Run:

```sh
make cef-source-verify
make cef-custom
```

`cef-custom` downloads a very large Chromium checkout and performs a Release build. It writes only
under `.build/custom-cef` unless `GARGANTUA_CUSTOM_CEF_WORK_ROOT` is set. Set
`GARGANTUA_CUSTOM_CEF_FORCE_CLEAN=1` to discard an existing source checkout before updating.
The pinned tag is checked out with CEF automation's `--no-chromium-history`; Gargantua never
downloads Chromium's multi-year Git history merely to build one exact release. The source manifest
also records the resolved 40-character Chromium commit, and the build rejects a shallow checkout
whose `HEAD` differs from that commit instead of relying on a local tag ref after checkout.
An initial checkout/build requires at least 200 GiB free in that work root by default; subsequent
architecture builds in an existing checkout require 60 GiB free. These are conservative project
preflight values, not upstream CEF guarantees; set `GARGANTUA_CUSTOM_CEF_MIN_FREE_GIB` explicitly
when a measured build environment uses a different limit.
The build wrapper explicitly enables CEF's non-host macOS architecture and limits project
generation to the requested Release output, so an Apple silicon builder produces a real
`Release_GN_x64` distribution instead of silently regenerating the host `arm64` configuration.
It also sets Chromium, Blink and V8 `symbol_level=0`: the minimal distribution does not publish
intermediary symbols, and retaining DWARF for both x86_64 target objects and arm64 host tools can
otherwise more than double the measured cross-build working-space requirement.

For a release candidate, prefer the all-in-one driver. It reuses one pinned Chromium checkout,
builds `arm64` and `x86_64` sequentially, runs each native conformance suite immediately after its
build, packages both archives, and emits a manifest only after the two-architecture gate passes:

```sh
make cef-custom-release \
  GARGANTUA_CUSTOM_CEF_WORK_ROOT=/Volumes/Build/gargantua-cef \
  GARGANTUA_CUSTOM_CEF_RELEASE_ROOT=/Volumes/Build/gargantua-release \
  GARGANTUA_CUSTOM_CEF_ARTIFACT_BASE_URL=https://artifacts.example/cef/150
```

The release root is resumable only when its existing manifest is already `gargantua-custom`.
The driver never modifies the checked-in `cef.version.json`; promotion remains a separate reviewed
step after the two generated archives are uploaded at their declared HTTPS URLs.

Promotion downloads both declared archives, verifies their SHA-256 values, revalidates both
embedded conformance receipts and only then atomically replaces the checked-in manifest:

```sh
make cef-custom-promote \
  GARGANTUA_CUSTOM_CEF_CANDIDATE_MANIFEST=/Volumes/Build/gargantua-release/cef.version.json
```

The build output is not promotable merely because it compiled or exports the expected symbols.
Run the native conformance app against each architecture. It loads an MV3 content script in one
real CEF profile, proves that it executes, proves that it is absent in a second profile, and then
proves individual disable, re-enable and profile reset behavior:

```sh
make cef-custom-conformance \
  GARGANTUA_CUSTOM_CEF_DISTRIBUTION_ROOT=/path/to/binary_distrib \
  GARGANTUA_CUSTOM_CEF_CONFORMANCE_RECEIPT=/path/to/release/arm64.conformance.json \
  ARCH=arm64
```

The runner verifies the Mach-O architecture and all private ABI exports before launching an
isolated background AppKit/CEF host. A successful receipt is bound to the exact framework binary,
source manifest, patch series, CEF commit and Chromium checkout. Run the same gate for `x86_64`.

After both architecture builds pass, archive each minimal distribution and build a promotable
manifest with its matching receipt:

```sh
./scripts/package-custom-cef.py /path/to/binary_distrib \
  --architecture arm64 \
  --url https://artifacts.example/cef_binary_<version>_macosarm64_minimal.tar.bz2 \
  --conformance-receipt /path/to/release/arm64.conformance.json \
  --output /path/to/release/cef.version.json
```

Run the command again for `x86_64` with the same output manifest and its own receipt. The packager
records the exact source-manifest and patch-series digests, embeds both runtime receipts and
declares `profile-unpacked-extension-v1`. A one-architecture custom manifest is rejected. Promote
that manifest to `cef.version.json` only after both archives are uploaded and
`scripts/verify-cef-artifact-manifest.py` passes. The adapter advertises Chrome extension loading
only when the embedded manifest has that custom distribution provenance.

For a local app preview, keep the checked-in upstream manifest unchanged and pass the verified
distribution together with the two-architecture candidate manifest. The embed step rejects a
one-sided override and verifies that the selected architecture's conformance receipt is bound to
the exact local framework before copying either artifact into the app:

```sh
GARGANTUA_CEF_ROOT=/path/to/cef_binary_<version>_macosarm64_minimal \
GARGANTUA_CEF_MANIFEST_PATH=/path/to/release/cef.version.json \
make app
```
