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
