# Seal Box native module ABI 2

This optional runtime path is for trusted developer-owned IPA packages that expose a signed iOS dynamic library. It is not an arbitrary application's LC_MAIN launcher. The normal iOS loader is authoritative; the presence of a signature command does not imply the OS will allow loading.

The main application's Info.plist must declare:
- SealBoxNativeGuestABI (integer): 2
- SealBoxNativeGuestModule (string): relative path under Frameworks/ to a Mach-O dylib or framework executable.

The module exports the following C ABI symbol with default visibility:

    void *SealBoxCreateViewController(const char *resourceRoot, const char *dataDirectory);

Both arguments are borrowed UTF-8 C strings valid for the duration of the call; copy them if retained. Return a +1 retained UIViewController or UIHostingController (or NULL on failure). The entry runs on the main actor. The module can use Objective-C and Swift code compiled normally, including categories, ARC, blocks and SwiftUI. iOS dyld must accept the module and all dependencies under the device's actual signing policy. No JIT or signature bypass is performed. The main IPA executable is not launched; the module should have no UIApplicationMain or @main application entry.

The extension cannot safely unload a native module with registered classes or Swift metadata. One attempt is allowed per extension process, even if dlopen fails. Reopen the extension process to switch modules. Do not run untrusted modules or enter real account credentials. The data directory is a convenience path, not a security boundary; native modules run with the extension's privileges, not a separate guest-specific OS sandbox.

This is a real native ABI, not a simulated UI. Building the Seal extension does not establish successful on-device code loading or compatibility with ordinary third-party IPA files.

## Persistent container exchange

The dataDirectory is now a validated per-session copy of the selected Seal container, not a digest-keyed extension data directory. Write persistent files under Documents, Library/Preferences or Library/Application Support inside that directory. Export the updated data only after closing the view. To support round-trip synchronization the module must export int32_t SealBoxFlushContainer(void), returning 0 only after all asynchronous writers, transactions and persistence queues have been quiesced. No automatic background restart of writes is permitted after successful flush. The host rejects a returned archive if its original persistent-file inventory no longer matches the host container. Caches and tmp are excluded. File exchange is explicit; it does not grant the guest access to the host sandbox.

## Shared group mode

The opt-in Box build requests group.com.mjorb.seal.box. If both installed targets have a profile that authorizes it, Seal publishes a short-lived launch request and the extension acquires an exclusive cooperative lock, verifies the selected IPA, and passes the actual shared Box data directory to the ABI 2 entry. No ZIP transfer is needed in this mode. Guest code must use the provided data directory; system APIs such as Bundle.main and UserDefaults are not redirected. Native modules can access the whole Box group, so only trusted modules are allowed. The lock is retained until extension process exit; closing a view is not proof that the native module has unloaded.

## Explicit native plugins

Shared-group ABI 2 launch with host re-signing includes only enabled, verified plugin records. The host copies them into the private preparation bundle using reserved UUID filenames, signs them with the matched runtime identity, verifies each image, and round-trips the archive. The authenticated device loader remains authoritative. The extension validates requested plugin IDs against the extracted signed bundle and calls system dlopen after the Guest module and before the controller entry. Handles are kept for the process lifetime. This initial path supports trusted dylibs whose dependency layout is compatible with the resulting bundle; no general tweak framework or arbitrary ordinary-IPA injection is implemented. A plugin load failure terminates this launch attempt, with no retry in the same process. Plugin background work must be quiesced by the ABI 2 module's flush contract.
