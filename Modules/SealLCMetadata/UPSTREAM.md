# LiveContainer source reuse
Upstream: https://github.com/LiveContainer/LiveContainer
Original file: upstream/LiveContainer/LiveContainerSwiftUI/Models/LCAppInfo.m
Seal snapshot: e1615d13d8b0d24e2950a5cb95d9e634c939a61f
License: AGPL-3.0 (LICENSE).

The four accessor implementations urlSchemes, displayName, version and
bundleIdentifier are copied verbatim. The wrapper, type checks, and build
integration are modifications by Seal. Product-facing names belong to Seal;
original LC method names and licensing remain intact. No patching or loading
code is included. Distributors must comply with the license for the combined
work and provide corresponding source.

`SealLCCodeSignature.m` adapts the `checkCodeSignature` kernel calls from
`upstream/LiveContainer/LiveContainer/LCMachOUtils.m` (snapshot f5f62432ea01332bf56550873800e4260f9fd465).
The caller supplies bounds-checked LC_CODE_SIGNATURE ranges; unsupported
platforms fail closed. No changes to verification state or process identity.

`SealLCExecutableConversion.m` uses the upstream `rnd32`, `insertDylibCommand`,
`replaceDylinkerWithIDDylibCommand` and the initial `LCPatchExecSlice` conversion
logic. Bounds checks are Seal adaptations. No TweakLoader injection or system
validation overrides; only the temporary authorized signing workspace is modified.
