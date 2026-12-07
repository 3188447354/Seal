// Simulator-only API-compatible adapter. Never reports a successful device
// JIT operation and must not be used in an iPhoneOS build.
#if !targetEnvironment(simulator)
#error("StikJIT simulator adapter may not be built for a device")
#endif
import Foundation

public enum StikJIT {

    public enum Script: Sendable {

        case universal

        case legacy

        case custom(URL)

        case customBase64(String)

        var name: String {
            switch self {
            case .universal: return "universal"
            case .legacy: return "legacy"
            case .custom(let url): return url.lastPathComponent
            case .customBase64: return "custom"
            }
        }
    }

    public struct DeviceSecurityState: Sendable {

        public let isTXMPresent: Bool?

        public init(isTXMPresent: Bool?) {
            self.isTXMPresent = isTXMPresent
        }
    }

    public enum PreparationStage: Sendable {

        case checkingReachability

        case checkingDDI

        case downloadingDDI(fraction: Double, status: String)

        case mountingDDI(fraction: Double)

        case verifyingDDI

        case ready
    }

    public enum JITReadiness: Sendable {

        case unreachable(reason: String)

        case preparationFailed(reason: String)

        case ready(DeviceSecurityState)

        public var isReady: Bool {
            if case .ready = self { return true }
            return false
        }
    }

    public struct Configuration: Sendable {

        public var deviceAddress: String

        public var rsdPort: UInt16

        public var automaticallyDiscoverRSDPort: Bool

        public var connectionTimeout: TimeInterval

        public init(deviceAddress: String = "10.7.0.1",
                    rsdPort: UInt16 = 49152,
                    automaticallyDiscoverRSDPort: Bool? = nil,
                    connectionTimeout: TimeInterval = 5) {
            self.deviceAddress = deviceAddress
            self.rsdPort = rsdPort
            self.automaticallyDiscoverRSDPort = automaticallyDiscoverRSDPort ?? (rsdPort == 49152)
            self.connectionTimeout = connectionTimeout
        }

        public static var `default`: Configuration { Configuration() }

    }

    private static var unsupported: StikJITError {
        .deviceNotReady("JIT requires an authorized physical iOS device.")
    }

    @available(*, deprecated, message: "Use enableJIT with ddiPaths to prepare the device before enabling JIT.")
    public static func enableJIT(targetPID: Int32, pairingFile: URL,
        configuration: Configuration = .default, script: Script = .universal,
        forceScript: Bool = false, progress: @escaping (String) -> Void = { _ in }) throws {
        throw unsupported
    }

    public static func enableJIT(targetPID: Int32, pairingFile: URL, ddiPaths: DDIPaths,
        configuration: Configuration = .default, script: Script = .universal,
        forceScript: Bool = false, preparationProgress: @escaping (PreparationStage) -> Void = { _ in },
        progress: @escaping (String) -> Void = { _ in }) throws {
        throw unsupported
    }

    public static var isTXMPresent: Bool? { nil }
    public static func prepareDevice(pairingFile: URL, paths: DDIPaths,
        configuration: Configuration = .default,
        progress: @escaping (PreparationStage) -> Void = { _ in }) -> JITReadiness {
        .preparationFailed(reason: "Simulator does not provide device JIT.")
    }
    public static func resetCachedDDI(at paths: DDIPaths) throws { throw unsupported }
    public static func isDDIMounted(pairingFile: URL, configuration: Configuration = .default) throws -> Bool {
        throw unsupported
    }
    @available(iOS 17.4, tvOS 17.4, *)
    public static func downloadDDIIfNeeded(to paths: DDIPaths,
        progress: @escaping (Double, String) -> Void = { _, _ in }) async throws { throw unsupported }
    public static func mountDDI(pairingFile: URL, configuration: Configuration = .default,
        paths: DDIPaths, progress: @escaping (Double) -> Void = { _ in }) throws { throw unsupported }
}

public struct DDIPaths: Sendable {
    public var imagePath: String
    public var trustcachePath: String
    public var manifestPath: String
    public var cryptexInfoPath: String
    public var rootHashPath: String
    public init(imagePath: String, trustcachePath: String, manifestPath: String,
                cryptexInfoPath: String? = nil, rootHashPath: String? = nil) {
        self.imagePath = imagePath
        self.trustcachePath = trustcachePath
        self.manifestPath = manifestPath
        self.cryptexInfoPath = cryptexInfoPath ?? imagePath + ".cryptex_info"
        self.rootHashPath = rootHashPath ?? imagePath + ".root_hash"
    }
    public static func `default`(in directory: URL) -> DDIPaths {
        .init(imagePath: directory.appendingPathComponent("DDI/Image.dmg").path,
              trustcachePath: directory.appendingPathComponent("DDI/Image.dmg.trustcache").path,
              manifestPath: directory.appendingPathComponent("DDI/BuildManifest.plist").path)
    }
}

@available(iOS 17.4, tvOS 17.4, *)
public actor DeveloperDiskImageService {
    public static let shared = DeveloperDiskImageService()
    public init(session: URLSession = .shared) {}
    public func downloadIfNeeded(to paths: DDIPaths,
        progress: @escaping (Double, String) -> Void = { _, _ in }) async throws {
        throw StikJITError.deviceNotReady("DDI requires a physical device.")
    }
    public func download(to paths: DDIPaths,
        progress: @escaping (Double, String) -> Void = { _, _ in }) async throws {
        throw StikJITError.deviceNotReady("DDI requires a physical device.")
    }
}
