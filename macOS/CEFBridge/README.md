# CEF bridge boundary

The Chromium adapter loads the pinned CEF binary distribution through a separately built Objective-C++ bridge. The checked-in development manifest still identifies an official upstream artifact; a release can identify a Gargantua custom artifact only after its private extension ABI passes the per-architecture runtime conformance gate. Swift talks to the bridge through the versioned C ABI in `include/GargantuaCEFBridge.h`; CEF owns its renderer/network/GPU subprocesses and embeds a native child `NSView` in the AppKit surface. There is no external Chromium or screenshot-stream fallback.

CEF is intentionally not fetched during a normal Swift build because the archive is large, architecture-specific and must be pinned, verified, signed and redistributed with its license files. `make app` and the Xcode post-build phase fetch the verified archive, normalize its flattened framework into the standard versioned macOS layout for Xcode validation, build the bridge and five Helper apps, brand CEF's macOS Keychain service as `Gargantua Browser Key`, and sign the complete nested bundle.

Normal profiles use one persistent `CefRequestContext` per Gargantua profile; dashboard revisions use in-memory contexts. External traffic is forced through the credentialed loopback proxy. A credentialless CEF proxy socket is accepted only after its TCP tuple, direct parent PID, exact bundled Helper path and designated code requirement all match.

`GargantuaCEFConformance` is a background AppKit host built from the same bridge and Helper targets.
It is not shipped in the application. `scripts/run-custom-cef-conformance.py` assembles it with one
exact custom framework and exercises extension load/execution, cross-profile isolation, disable,
re-enable and reset before producing the receipt required by the custom artifact packager.
The temporary host and Helpers keep Hardened Runtime enabled but disable library validation only
for that non-shipping test bundle, because ad-hoc-signed local test code has no common Team ID and
the Helpers load the separately signed CEF sandbox library. The Renderer Helper also retains CEF's
JIT entitlement. Production Gargantua entitlements continue to require same-Team library validation.
Set `GARGANTUA_CEF_CONFORMANCE_SIGNING_IDENTITY` to one available Apple Development or Developer
ID identity so the host, framework and Helpers have a common signing identity. The runner otherwise
uses ad-hoc signing for environments where that is supported. The runner always performs strict,
deep static signature verification. Chromium's Mach-rendezvous peer-validation rollout is disabled
only inside this temporary conformance host because its framework and Helpers are reassembled after
the bridge build; production Gargantua keeps Chromium's normal peer-validation policy.
With a common identity, the runner uses the production-style entitlement boundary (JIT only on
the Renderer Helper); the library-validation exceptions are limited to the ad-hoc fallback.
The host suppresses activation in code instead of declaring `LSUIElement`; Chromium uses that key
to distinguish Helper processes when resolving its macOS framework path.
