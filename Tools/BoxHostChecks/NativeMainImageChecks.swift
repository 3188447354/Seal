import Foundation

struct ImportFailure: Error, Sendable {
    let title: String
    let reason: String
    let recovery: String
    let code: String
}
enum IPAPluginEdit {
    static func failure(_ reason: String) -> ImportFailure {
        ImportFailure(title: "Mach-O", reason: reason, recovery: "", code: "TEST")
    }
}
@main
struct NativeMainImageChecks {
    static func main() throws {
        let original = URL(fileURLWithPath: CommandLine.arguments[1])
        let prepared = URL(fileURLWithPath: CommandLine.arguments[2])
        let before = try IPAPluginMachO.read(original, fileType: 2)
        let originalBytes = try Data(contentsOf: original)
        let entry = try BoxNativeMainImage.prepare(prepared)
        let after = try IPAPluginMachO.read(prepared, fileType: 6)
        try BoxNativeMainImage.validatePrepared(prepared, entry: entry, requireSignature: false)
        let invalid = BoxNativeMainImage.Entry(revision: 1, fileOffset: 0, stackSize: entry.stackSize, architecture: "arm64")
        do {
            try BoxNativeMainImage.validatePrepared(prepared, entry: invalid, requireSignature: false)
            fatalError("Accepted a non-code entry offset")
        } catch is ImportFailure {}
        let convertedBytes = try Data(contentsOf: prepared)
        guard before.count == 1, after.count == 1,
              entry.fileOffset <= UInt64(originalBytes.count - 4),
              originalBytes.count == convertedBytes.count else {
            fatalError("Invalid converted file length or entry")
        }
        let offset = Int(entry.fileOffset)
        guard originalBytes[offset...] == convertedBytes[offset...],
              before[0].commands.compactMap(IPAPluginMachO.libraryPath) ==
                after[0].commands.compactMap(IPAPluginMachO.libraryPath),
              after[0].commands.compactMap(IPAPluginMachO.libraryInstallName) == ["@rpath/BoxGuestMain"],
              try Data(contentsOf: original) == originalBytes else {
            fatalError("Code bytes, dependency order or source changed")
        }
        do {
            _ = try BoxNativeMainImage.prepare(prepared)
            fatalError("Accepted already converted dylib")
        } catch is ImportFailure {}
        print("Verified actual ARM64 executable conversion; entry file offset \(entry.fileOffset)")
    }
}
