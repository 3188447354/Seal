// Adapted from LiveContainer/LiveContainer/LCMachOUtils.m: checkCodeSignature.
// Original LiveContainer contributors retain copyright. AGPL-3.0.
// The kernel's original signature registration and Library Validation calls
// are preserved; no verification settings or process flags are changed.
#import "SealLCMetadata.h"
#include <fcntl.h>
#include <sys/stat.h>
#include <stdint.h>
#include <unistd.h>
#include <TargetConditionals.h>

int SealLCCheckCodeSignature(int fd, uint64_t sliceOffset, uint64_t sliceSize,
                             uint64_t signatureOffset, uint64_t signatureSize) {
#if TARGET_OS_IOS && !TARGET_OS_SIMULATOR && defined(F_ADDFILESIGS_RETURN) && defined(F_CHECK_LV)
    struct stat st = {0};
    int flags = fcntl(fd, F_GETFL);
    if (flags < 0 || (flags & O_ACCMODE) != O_RDONLY ||
        fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) || st.st_size < 0 ||
        sliceOffset > (uint64_t)st.st_size ||
        sliceSize > (uint64_t)st.st_size - sliceOffset ||
        signatureOffset > sliceSize || signatureSize == 0 ||
        signatureSize > sliceSize - signatureOffset) {
        return 0;
    }
        fsignatures_t siginfo;
        siginfo.fs_file_start = sliceOffset;
        siginfo.fs_blob_start = (void*)(uintptr_t)signatureOffset;
        siginfo.fs_blob_size  = signatureSize;
        int addFileSigsReault = fcntl(fd, F_ADDFILESIGS_RETURN, &siginfo);
        if ( addFileSigsReault == -1 ) {
            return 0;
        }
        
        fchecklv_t checkInfo;
        char     messageBuffer[512];
        messageBuffer[0]                = '\0';
        checkInfo.lv_error_message_size = sizeof(messageBuffer);
        checkInfo.lv_error_message      = messageBuffer;
        checkInfo.lv_file_start= sliceOffset;
        int checkLVresult = fcntl(fd, F_CHECK_LV, &checkInfo);
        
        if (checkLVresult == 0) {
            return 1;
        } else {
            return 0;
        }
#else
    return -1;
#endif
}
