# Native runtime boundary validation

This development-only target actually invokes an entry point in an independently
compiled, signed native framework using ordinary dyld validation. It loads a
second framework and calls its plugin entry point, presents the Guest's own UIKit
controller, stores markers in two separate fixture directories, and runs the
ordinary JIT page-protection/return-value check from the Guest process.

The frameworks are embedded in the test host and are NOT linked into the
extension. No imported arbitrary IPA or external dylib is loaded. There is no
code-signing bypass, no borrowed host signing key and no additional shared
entitlements. The unmodified upstream snapshot remains a separate reference.

**Not production integration.** This tests only the OS-sanctioned subset of
native loading. The full IPA Mach-O entry point, imported dylib authorization,
Seal JIT attachment, Guest lifecycle and actual Seal credential isolation
remain unverified. A successful unsigned CI build is not proof of any on-device
loading or code execution.

After signing this test app and extension with their own development identities,
on iOS 26.2+ run the native test in the extension. Check that Guest PID differs
from host PID; plugin enabled yields 73; on a fresh extension process, disabled
yields 0. Save distinct A/B markers and reopen both. Explicitly run the JIT test
with and without authorized debugging and record denial/return value. Repeat
the synthetic credential isolation checks in the existing probe before any
production integration.
