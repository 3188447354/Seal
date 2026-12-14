// Seal Box runtime: ported from LiveContainer upstream
// (upstream/LiveContainer, AGPL-3.0; see upstream/LiveContainer/LICENSE).
// Only the parts the bootstrap/hooks need live here; the guest executable
// converter (SealLCConvertGuestExecutable) and signature check
// (SealLCCheckCodeSignature) stay in Modules/SealLCMetadata to avoid
// duplicate symbols.
@import Foundation;
@import MachO;

typedef void (^LCParseMachOCallback)(const char *path, struct mach_header_64 *header, int fd, void *filePtr);

NSString *_Nullable LCParseMachO(const char *path, bool readOnly, NS_NOESCAPE LCParseMachOCallback callback);
const uint8_t *_Nullable LCGetMachOUUID(struct mach_header_64 *header);
uint64_t LCFindSymbolOffset(const char *basePath, const char *symbol);
struct mach_header_64 *_Nullable LCGetLoadedImageHeader(int i0, const char *name);
