# Box Runtime Lab — pinned upstream and actual test fixtures

This is a **development-only** tool. Nothing in this directory or `upstream/LiveContainer` is built into Seal. It neither installs apps nor accesses Seal's certificates, passwords, accounts, pairing records or storage. It is not a finished Box Runtime.

## Provenance and build status

The supplied LiveContainer archive is commit `5e25b29094b47cce3112de078d5cf63ac363bb8d`; its 251 original files remain byte-identical. Both supplied submodule archives are now installed under their declared paths, with original licenses and hash manifests:

- litehook: `a7e9f599d7f0b3d77008ad62bf10cb10dab6eca9` (11 files, excluding `.DS_Store`).
- fishhook: `c9e910db5a56dafc7e8e05798dfcb783f5329567` (7 files).

These revisions are read from the supplied ZIP comments, not independently verified gitlinks from the parent commit. API name availability was checked, but ABI, compiler and device compatibility remain unverified. `swift-asn1` remains locked in the original `Package.resolved` (1.6.0, revision `9f542610331815e29cc3821d3b6f488db8715517`); Xcode may need network access to resolve it.

From the Seal root, the archive integrity check requires no Mac or network:

```sh
python3 Tools/BoxRuntimeLab/runtime_lab.py check
python3 Tools/BoxRuntimeLab/test_source.py
bash Tools/BoxRuntimeLab/test_host.sh
```

On a Mac with Xcode (the supplied upstream CI specifies 27.2), an experimental unsigned reference build can be attempted directly from the supplied archives:

```sh
python3 Tools/BoxRuntimeLab/runtime_lab.py build --archive-snapshot --source upstream/LiveContainer
```

This explicitly permits the hash-verified archives despite their unverified gitlinks, stages a disposable source copy, and checks for actual build products. Use a fresh `--output` path for another attempt if the staged directory exists. The Xcode project's own Git version stamp may not reflect the archive commit; the manifests are the provenance record. A strict build instead requires the exact recursive checkout:

```sh
python3 Tools/BoxRuntimeLab/runtime_lab.py hydrate
python3 Tools/BoxRuntimeLab/runtime_lab.py build
bash Tools/BoxGuestFixtures/build.sh
```

No Xcode build or device test occurred in the Linux environment. This builds a separate reference runtime, not Seal; do not import real Seal credentials into it. Use a disposable test identity and follow upstream licensing and normal signing requirements.

## Actual end-to-end evidence required

`Tools/BoxGuestFixtures/build.sh` now creates two self-owned test IPAs and a separate `BoxExternalTweak.dylib` (not bundled in either IPA). The UIKit fixture contains a test for its embedded Framework, an external plugin marker test, and a fixed-function executable-memory test. The latter is an ordinary W→X mapping test, not a general JIT entitlement check; no system restriction is changed if the operation is denied. On iOS a denial or crash is a test result, not permission to assume JIT works. Run the executable-memory test last, on a disposable session.

| Test | Required evidence |
| --- | --- |
| Guest Loader | Import the self-owned UIKit and SwiftUI IPAs in the separately signed reference runtime; observe the real guest UI, correct bundled resources and persistent data, and return to the management UI. |
| JIT-Less | In an independent session with no JIT enabled for that process, verify an appropriately signed guest launches and its embedded framework returns the expected value. Record actual process state and signing method. |
| JIT | Identify the real runtime PID; enable using the authorized JIT service for that exact target. In the guest, request the fixed-function test. Record return 42 or the observed failure. Compare against no-JIT control; test result alone does not establish all JIT workloads work. |
| External dylib | In a fresh process with plugin disabled, marker must be absent. Import the separate test dylib, enable it, start a fresh guest process, verify constructor marker includes current PID. Disable it, start another fresh process, verify marker absent. |
| Isolation | Before any production integration, test the runtime cannot read the synthetic host secrets used by `Tools/BoxRuntimeProbe`. Also test access to nonselected guest data and app/keychain groups. An upstream baseline alone cannot establish Seal's security boundary. |

Record results for each system/signing combination over at least three rounds. The Linux C host checks execute a real test shared library and a small local generated function; these checks verify the fixture behavior, **not** iOS or Seal's runtime. `test_source.py` verifies the supplied reference and rejects missing/changed source. No production launcher is enabled.
