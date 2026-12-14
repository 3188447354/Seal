#import <Foundation/Foundation.h>
NS_ASSUME_NONNULL_BEGIN
FOUNDATION_EXPORT NSDictionary<NSString *, id> *SealLCReadAppMetadata(NSDictionary<NSString *, id> *infoPlist);
/// 1 = kernel accepted, 0 = rejected, -1 = unavailable on this platform.
FOUNDATION_EXPORT int SealLCCheckCodeSignature(int fd, uint64_t sliceOffset, uint64_t sliceSize,
                                              uint64_t signatureOffset, uint64_t signatureSize);
/// Convert only an unencrypted staged ARM64 executable; the output must be re-signed.
FOUNDATION_EXPORT BOOL SealLCConvertGuestExecutable(NSURL *url);
#define SealLCGuestConversionNoSpaceForTweakLoader (1 << 0)
#define SealLCGuestConversionSegCountMismatch (1 << 1)
#define SealLCGuestConversionMisalignedLinkedit (1 << 2)
/// Convert + optionally inject TweakLoader. Returns flag bits >= 0, or -1 on failure.
FOUNDATION_EXPORT int SealLCConvertGuestExecutableWithInjection(NSURL *url, BOOL injectTweakLoader);
/// arm64e slice cpusubtype |= CPU_SUBTYPE_LIB64 (fat header synced). Best effort, YES if file parsed.
FOUNDATION_EXPORT BOOL SealLCFixupARM64eSlice(NSURL *url);
NS_ASSUME_NONNULL_END
