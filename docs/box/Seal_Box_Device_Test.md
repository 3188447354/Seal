# Seal Box device test — not general IPA runtime

This explicitly separate test project embeds the existing independently compiled
native Guest and plugin fixtures inside Seal via ExtensionKit, exposes the Box
tab and routes a user-confirmed request for the exact running test extension PID
through the existing Seal JIT service. The service fails closed if device
ProcessControl does not report the same PID for that extension bundle identity.
No extra app group, keychain access, imported executable, or signing bypass is
introduced. The test extension may fail to register after a third-party signer
rewrites app identifiers: test on iOS 26.2+ using consistent authorized signing
identities and inspect ExtensionKit registration. Do not test against real
credentials; use a blank test environment and synthetic sentinel data.
The build deliberately has no public update manifest or Release publication.

Test the native module without JIT, plugin enabled/disabled on fresh process,
container A/B data, then request verified JIT through Seal and execute the return
value test in the same process. Distinguish debugger service success from actual
execution. The full arbitrary compatible IPA Guest Loader, runtime signing of
downloaded binaries and independent protection of long-lived Seal credentials
are still not established; the ordinary IPA launch action remains unavailable.

## Imported modular IPA (test only)

The extension can import a developer-owned IPA with an independently built
signed framework. Its Info.plist must contain integer SealBoxNativeGuestABI=1,
SealBoxNativeGuestModule (relative executable path inside Frameworks/) and,
optionally, SealBoxNativeGuestPlugin (a different embedded dynamic library).
The fixed C ABI is the existing fixture entry BoxProbeCreateGuest(const char *,
int32_t) returning a retained UIViewController pointer; the optional plugin
exports BoxProbePluginRun(void) returning int32_t. Sign all executable code
using authorized signing identities before import. The runtime makes a bounded
copy, runs the existing archive and Mach-O validators, and attempts ordinary
dlopen/dlsym in the test extension; it never disables signature checks. A
signature command is not proof of valid signing. Test A/B Documents directories
are keyed by the IPA SHA-256. No host credentials or host data directories are
passed to the extension. One loaded package and plugin choice per process;
loaded frameworks are never unloaded.

This path does not run the ordinary MH_EXECUTE entry, does not implement
runtime signing, and may be refused by iOS. It is NOT a general-purpose
Guest Loader or general JIT-Less implementation. Only test own source and
empty test data. Device execution and isolation still need validation.
