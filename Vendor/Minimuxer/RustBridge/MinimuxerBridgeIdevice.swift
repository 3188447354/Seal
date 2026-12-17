//
//  MinimuxerBridgeIdevice.swift
//  Minimuxer
//
//  Created by s s on 2026/4/3.
//

import Foundation

// MARK: - FFI Declarations

internal struct RustIdeviceFfiError {
	let code: Int32
	let message: UnsafePointer<Int8>?
}

internal struct RustPhonePairingResult {
	var error: UnsafeMutablePointer<CChar>?
	var deviceName: UnsafeMutablePointer<CChar>?
	var deviceModel: UnsafeMutablePointer<CChar>?
	var deviceUDID: UnsafeMutablePointer<CChar>?
	var pairingFilePath: UnsafeMutablePointer<CChar>?
	var hostAltIRKHex: UnsafeMutablePointer<CChar>?
}

internal typealias RustPhonePairingReadyCallback = @convention(c) (
	UnsafeMutableRawPointer?,
	UnsafePointer<CChar>?,
	UInt16,
	UnsafePointer<UnsafePointer<CChar>?>?,
	UnsafePointer<UnsafePointer<CChar>?>?,
	Int
) -> Void

internal typealias RustPhonePairingPINCallback = @convention(c) (
	UnsafePointer<CChar>?,
	UnsafeMutableRawPointer?
) -> Void

@_silgen_name("idevice_error_free")
internal func _idevice_error_free(_ err: UnsafeMutablePointer<RustIdeviceFfiError>?)

@_silgen_name("rust_bridge_location_set")
private func _rust_bridge_location_set(_ latitude: Double, _ longitude: Double, _ start: Bool) -> UnsafeMutablePointer<RustIdeviceFfiError>?

@_silgen_name("rust_bridge_location_stop")
private func _rust_bridge_location_stop() -> UnsafeMutablePointer<RustIdeviceFfiError>?

@_silgen_name("rust_bridge_location_is_active")
private func _rust_bridge_location_is_active() -> Bool

@_silgen_name("rust_bridge_idevice_test_device_connection")
internal func _rust_bridge_idevice_test_device_connection() -> Bool

@_silgen_name("rust_bridge_idevice_fetch_udid")
internal func _rust_bridge_idevice_fetch_udid(
	_ udidOut: UnsafeMutablePointer<UnsafeMutablePointer<Int8>?>?
) -> UnsafeMutablePointer<RustIdeviceFfiError>?

@_silgen_name("rust_bridge_idevice_verify_phone_identity")
private func _rust_bridge_idevice_verify_phone_identity(
	_ udidOut: UnsafeMutablePointer<UnsafeMutablePointer<Int8>?>?,
	_ budgetMs: UInt32
) -> UnsafeMutablePointer<RustIdeviceFfiError>?

@_silgen_name("rust_bridge_idevice_free_string")
internal func _rust_bridge_idevice_free_string(_ ptr: UnsafeMutablePointer<Int8>?)

@_silgen_name("rust_bridge_idevice_yeet_app_afc")
internal func _rust_bridge_idevice_yeet_app_afc(
	_ bundleId: UnsafePointer<Int8>?,
	_ ipaPtr: UnsafePointer<UInt8>?,
	_ ipaLen: UInt32
) -> UnsafeMutablePointer<RustIdeviceFfiError>?

@_silgen_name("rust_bridge_idevice_install_ipa")
internal func _rust_bridge_idevice_install_ipa(
	_ bundleId: UnsafePointer<Int8>?
) -> UnsafeMutablePointer<RustIdeviceFfiError>?

@_silgen_name("rust_bridge_idevice_stage_and_install")
internal func _rust_bridge_idevice_stage_and_install(
	_ bundleId: UnsafePointer<Int8>?,
	_ ipaPtr: UnsafePointer<UInt8>?,
	_ ipaLen: UInt32
) -> UnsafeMutablePointer<RustIdeviceFfiError>?

@_silgen_name("rust_bridge_idevice_stage_and_install_with_callback")
internal func _rust_bridge_idevice_stage_and_install_with_callback(
	_ bundleId: UnsafePointer<Int8>?,
	_ ipaPtr: UnsafePointer<UInt8>?,
	_ ipaLen: UInt32,
	_ progressCb: (@convention(c) (UInt64, UnsafeMutableRawPointer?) -> Void)?,
	_ progressCtx: UInt
) -> UnsafeMutablePointer<RustIdeviceFfiError>?

@_silgen_name("rust_bridge_ota_identity_generate")
internal func _rust_bridge_ota_identity_generate() -> UnsafeMutablePointer<CChar>?

@_silgen_name("rust_bridge_ota_configure")
internal func _rust_bridge_ota_configure(
	_ caPem: UnsafePointer<CChar>?,
	_ certPem: UnsafePointer<CChar>?,
	_ keyPem: UnsafePointer<CChar>?,
	_ caProfilePath: UnsafePointer<CChar>?,
	_ manifestPath: UnsafePointer<CChar>?,
	_ ipaPath: UnsafePointer<CChar>?
) -> UnsafeMutablePointer<RustIdeviceFfiError>?

@_silgen_name("rust_bridge_ota_serve")
internal func _rust_bridge_ota_serve(
	_ portOut: UnsafeMutablePointer<UInt16>?
) -> UnsafeMutablePointer<RustIdeviceFfiError>?

@_silgen_name("rust_bridge_idevice_remove_app")
internal func _rust_bridge_idevice_remove_app(
	_ bundleId: UnsafePointer<Int8>?
) -> UnsafeMutablePointer<RustIdeviceFfiError>?

@_silgen_name("rust_bridge_idevice_invalidate_rsd_connection")
internal func _rust_bridge_idevice_invalidate_rsd_connection()

@_silgen_name("rust_bridge_idevice_set_remote_pairing_port")
internal func _rust_bridge_idevice_set_remote_pairing_port(_ port: UInt16)

@_silgen_name("rust_bridge_idevice_set_remote_pairing_host")
internal func _rust_bridge_idevice_set_remote_pairing_host(
	_ host: UnsafePointer<Int8>?
) -> UnsafeMutablePointer<RustIdeviceFfiError>?

@_silgen_name("rust_bridge_idevice_lookup_app")
internal func _rust_bridge_idevice_lookup_app(
	_ bundleId: UnsafePointer<Int8>?,
	_ resultOut: UnsafeMutablePointer<UnsafeMutablePointer<Int8>?>?
) -> UnsafeMutablePointer<RustIdeviceFfiError>?

@_silgen_name("rust_bridge_idevice_app_icons")
internal func _rust_bridge_idevice_app_icons(
    _ bundleIDs: UnsafePointer<Int8>?,
    _ resultOut: UnsafeMutablePointer<UnsafeMutablePointer<Int8>?>?
) -> UnsafeMutablePointer<RustIdeviceFfiError>?

@_silgen_name("rust_bridge_idevice_list_user_apps")
internal func _rust_bridge_idevice_list_user_apps(
    _ resultOut: UnsafeMutablePointer<UnsafeMutablePointer<Int8>?>?
) -> UnsafeMutablePointer<RustIdeviceFfiError>?

@_silgen_name("rust_bridge_idevice_list_jit_apps")
internal func _rust_bridge_idevice_list_jit_apps(
	_ resultOut: UnsafeMutablePointer<UnsafeMutablePointer<Int8>?>?
) -> UnsafeMutablePointer<RustIdeviceFfiError>?
@_silgen_name("rust_bridge_idevice_debug_app")
internal func _rust_bridge_idevice_debug_app(
	_ appId: UnsafePointer<Int8>?
) -> UnsafeMutablePointer<RustIdeviceFfiError>?

@_silgen_name("rust_bridge_idevice_launch_app_for_jit")
internal func _rust_bridge_idevice_launch_app_for_jit(
	_ appId: UnsafePointer<Int8>?,
	_ pidOut: UnsafeMutablePointer<UInt64>?
) -> UnsafeMutablePointer<RustIdeviceFfiError>?

@_silgen_name("rust_bridge_idevice_debug_process")
internal func _rust_bridge_idevice_debug_process(
    _ pid: UInt32
) -> UnsafeMutablePointer<RustIdeviceFfiError>?

@_silgen_name("rust_bridge_idevice_return_to_running_jit_app")
private func _rust_bridge_idevice_return_to_running_jit_app(
    _ appID: UnsafePointer<Int8>,
    _ expectedPID: UInt32,
    _ matchedOut: UnsafeMutablePointer<UInt8>
) -> UnsafeMutablePointer<RustIdeviceFfiError>?

@_silgen_name("rust_bridge_idevice_running_app_for_jit")
internal func _rust_bridge_idevice_running_app_for_jit(
    _ appId: UnsafePointer<Int8>?,
    _ pidOut: UnsafeMutablePointer<UInt32>?
) -> UnsafeMutablePointer<RustIdeviceFfiError>?

@_silgen_name("rust_bridge_idevice_verify_live_container_process")
internal func _rust_bridge_idevice_verify_live_container_process(
    _ appID: UnsafePointer<Int8>?,
    _ pid: UInt32,
    _ matchesOut: UnsafeMutablePointer<UInt8>?
) -> UnsafeMutablePointer<RustIdeviceFfiError>?

@_silgen_name("rust_bridge_idevice_install_provisioning_profile")
internal func _rust_bridge_idevice_install_provisioning_profile(
	_ profilePtr: UnsafePointer<UInt8>?,
	_ profileLen: UInt32
) -> UnsafeMutablePointer<RustIdeviceFfiError>?

@_silgen_name("rust_bridge_idevice_remove_provisioning_profile")
internal func _rust_bridge_idevice_remove_provisioning_profile(
	_ id: UnsafePointer<Int8>?
) -> UnsafeMutablePointer<RustIdeviceFfiError>?

@_silgen_name("rust_bridge_idevice_dump_provisioning_profile")
internal func _rust_bridge_idevice_dump_provisioning_profile(
	_ docsPath: UnsafePointer<Int8>?
) -> UnsafeMutablePointer<RustIdeviceFfiError>?

@_silgen_name("rust_bridge_idevice_set_rppairing_file")
internal func _rust_bridge_idevice_set_rppairing_file(
	_ pairingFile: UnsafePointer<Int8>?
) -> UnsafeMutablePointer<RustIdeviceFfiError>?

@_silgen_name("rust_bridge_idevice_mount_personalized_ddi")
internal func _rust_bridge_idevice_mount_personalized_ddi(
    _ image_ptr: UnsafePointer<UInt8>?, _ image_len: UInt32,
    _ trustcache_ptr: UnsafePointer<UInt8>?, _ trustcache_len: UInt32,
    _ manifest_ptr: UnsafePointer<UInt8>?, _ manifest_len: UInt32,
) -> Int32

@_silgen_name("rust_bridge_phone_pairing_run_host")
internal func _rust_bridge_phone_pairing_run_host(
	_ bindAddress: UnsafePointer<CChar>?,
	_ port: UInt16,
	_ name: UnsafePointer<CChar>?,
	_ model: UnsafePointer<CChar>?,
	_ outputPath: UnsafePointer<CChar>?,
	_ cancelToken: UInt64,
	_ hostAltIRKHex: UnsafePointer<CChar>?,
	_ readyCallback: RustPhonePairingReadyCallback?,
	_ pinCallback: RustPhonePairingPINCallback?,
	_ context: UnsafeMutableRawPointer?,
	_ result: UnsafeMutablePointer<RustPhonePairingResult>?
) -> Int32

@_silgen_name("rust_bridge_phone_pairing_cancel_token_create")
internal func _rust_bridge_phone_pairing_cancel_token_create() -> UInt64

@_silgen_name("rust_bridge_phone_pairing_cancel")
internal func _rust_bridge_phone_pairing_cancel(_ token: UInt64)

@_silgen_name("rust_bridge_phone_pairing_cancel_token_free")
internal func _rust_bridge_phone_pairing_cancel_token_free(_ token: UInt64)

@_silgen_name("rust_bridge_phone_pairing_result_free")
internal func _rust_bridge_phone_pairing_result_free(
	_ result: UnsafeMutablePointer<RustPhonePairingResult>?
)


// MARK: - Error Handling

@inline(__always)
private func rustIdeviceThrowIfNeeded(_ error: UnsafeMutablePointer<RustIdeviceFfiError>?) throws {
	guard let error else {
		return
	}

	let swiftError = NSError(domain: "minimuxer", code: Int(error.pointee.code), userInfo: [
        NSLocalizedDescriptionKey: error.pointee.message.map { String(cString: $0) } ?? "unknown error"
    ])

	_idevice_error_free(error)
	throw swiftError
}

@inline(__always)
private func rustIdeviceCheckedLength(_ count: Int) throws -> UInt32 {
	guard let length = UInt32(exactly: count) else {
		throw NSError(
			domain: "minimuxer",
			code: -1,
			userInfo: [NSLocalizedDescriptionKey: "RustBridge payload exceeds UInt32 length limit"]
		)
	}
	return length
}

// MARK: - Swift Wrappers
public class RustIdevice {
	public enum PhonePairingHostError: Error, Equatable {
		case cancelled
		case timedOut
	}

	public static func makePhonePairingCancellationToken() -> UInt64 {
		_rust_bridge_phone_pairing_cancel_token_create()
	}

	public static func cancelPhonePairingHost(token: UInt64) {
		_rust_bridge_phone_pairing_cancel(token)
	}

	public struct PhonePairingAdvertisement: Sendable, Equatable {
		public let serviceIdentifier: String
		public let port: UInt16
		public let txtRecords: [String: String]
	}

	public struct PhonePairingResult: Sendable, Equatable {
		public let deviceName: String
		public let deviceModel: String
		public let deviceUDID: String
		public let pairingFilePath: String
		public let hostAltIRKHex: String
	}

	public static func testDeviceConnection() -> Bool {
		_rust_bridge_idevice_test_device_connection()
	}

	/// 废弃缓存的 RSD 连接（隧道可能已断）。下一次服务调用会重建连接。
	public static func invalidateConnection() {
		_rust_bridge_idevice_invalidate_rsd_connection()
	}

	/// 写入 Bonjour 发现的 RemotePairing 服务端口。
	/// 端口变化会连 RSD 连接缓存一起作废（Rust 侧按配对代次校验）。
	public static func setRemotePairingPort(_ port: UInt16) {
		_rust_bridge_idevice_set_remote_pairing_port(port)
	}

	/// 写入任意隧道 IP；主机变化会作废已缓存的 RSD 连接。
	@discardableResult
	public static func setRemotePairingHost(_ host: String) -> Bool {
		let error = host.withCString { _rust_bridge_idevice_set_remote_pairing_host($0) }
		do { try rustIdeviceThrowIfNeeded(error); return true }
		catch { return false }
	}

	public static func fetchUDID() -> String? {
		var pointer: UnsafeMutablePointer<Int8>?
		let error = withUnsafeMutablePointer(to: &pointer) {
			_rust_bridge_idevice_fetch_udid($0)
		}

		do {
			try rustIdeviceThrowIfNeeded(error)
		} catch {
			return nil
		}

		guard let pointer else {
			return nil
		}

		defer { _rust_bridge_idevice_free_string(pointer) }
		return String(cString: pointer)
	}

	/// Runs the iOS Remote Pairing host on the caller's background thread. The
	/// callbacks are synchronous and must return quickly; UI work belongs on the
	/// main actor in the caller.
	public static func runPhonePairingHost(
		name: String,
		model: String,
		outputPath: String,
		cancellationToken: UInt64,
		hostAltIRKHex: String,
		onReady: @escaping (PhonePairingAdvertisement) -> Void,
		onPIN: @escaping (String) -> Void
	) throws -> PhonePairingResult {
		defer { _rust_bridge_phone_pairing_cancel_token_free(cancellationToken) }
		let box = PhonePairingCallbackBox(onReady: onReady, onPIN: onPIN)
		let context = Unmanaged.passRetained(box).toOpaque()
		defer { Unmanaged<PhonePairingCallbackBox>.fromOpaque(context).release() }

		var rawResult = RustPhonePairingResult(
			error: nil,
			deviceName: nil,
			deviceModel: nil,
			deviceUDID: nil,
			pairingFilePath: nil,
			hostAltIRKHex: nil
		)
		defer { _rust_bridge_phone_pairing_result_free(&rawResult) }

		let status = "0.0.0.0".withCString { bindAddress in
			name.withCString { name in
				model.withCString { model in
					outputPath.withCString { outputPath in
						hostAltIRKHex.withCString { hostAltIRKHex in
							_rust_bridge_phone_pairing_run_host(
								bindAddress,
								0,
								name,
								model,
								outputPath,
								cancellationToken,
								hostAltIRKHex,
								phonePairingReadyTrampoline,
								phonePairingPINTrampoline,
								context,
								&rawResult
							)
						}
					}
				}
			}
		}

		if status != 0 {
			if status == 2 { throw PhonePairingHostError.cancelled }
			if status == 3 { throw PhonePairingHostError.timedOut }
			let message = rawResult.error.map { String(cString: $0) }
				?? "Remote Pairing host stopped before producing a result."
			throw NSError(domain: "minimuxer.phone-pairing", code: Int(status), userInfo: [
				NSLocalizedDescriptionKey: message
			])
		}

		guard let deviceName = rawResult.deviceName.map({ String(cString: $0) }),
			  let deviceModel = rawResult.deviceModel.map({ String(cString: $0) }),
			  let deviceUDID = rawResult.deviceUDID.map({ String(cString: $0) }),
			  let pairingFilePath = rawResult.pairingFilePath.map({ String(cString: $0) }),
			  let hostAltIRKHex = rawResult.hostAltIRKHex.map({ String(cString: $0) }) else {
			throw NSError(domain: "minimuxer.phone-pairing", code: -1, userInfo: [
				NSLocalizedDescriptionKey: "Remote Pairing completed without a complete result."
			])
		}

		return PhonePairingResult(
			deviceName: deviceName,
			deviceModel: deviceModel,
			deviceUDID: deviceUDID,
			pairingFilePath: pairingFilePath,
			hostAltIRKHex: hostAltIRKHex
		)
	}

	private static let phonePairingReadyTrampoline: RustPhonePairingReadyCallback = {
		context, serviceIdentifier, port, keys, values, count in
		guard let context, let serviceIdentifier else { return }
		let box = Unmanaged<PhonePairingCallbackBox>.fromOpaque(context).takeUnretainedValue()
		var records: [String: String] = [:]
		if let keys, let values, count > 0 {
			for index in 0..<count {
				guard let key = keys[index], let value = values[index] else { continue }
				records[String(cString: key)] = String(cString: value)
			}
		}
		box.onReady(.init(
			serviceIdentifier: String(cString: serviceIdentifier),
			port: port,
			txtRecords: records
		))
	}

	private static let phonePairingPINTrampoline: RustPhonePairingPINCallback = { pin, context in
		guard let context, let pin else { return }
		let box = Unmanaged<PhonePairingCallbackBox>.fromOpaque(context).takeUnretainedValue()
		box.onPIN(String(cString: pin))
	}

	/// Rust calls these closures only while `runPhonePairingHost` retains the
	/// context. The host invokes them serially, so no mutable state is shared.
	private final class PhonePairingCallbackBox {
		let onReady: (PhonePairingAdvertisement) -> Void
		let onPIN: (String) -> Void

		init(
			onReady: @escaping (PhonePairingAdvertisement) -> Void,
			onPIN: @escaping (String) -> Void
		) {
			self.onReady = onReady
			self.onPIN = onPIN
		}
	}

	/// 不吞掉底层错误的 UDID 获取：把 Rust 侧 IdeviceError 的 Debug 文本（PairVerifyFailed /
	/// PairingRejected / UserDeniedPairing / Socket / TLS-RSD handshake 等）原样抛出，
	/// 让上层能据此给出精准引导，而不是把所有失败都笼统显示成“设备未响应/连接失败”。
	public static func fetchUDIDDetailed(phoneProbeMilliseconds: UInt32? = nil) throws -> String {
		var pointer: UnsafeMutablePointer<Int8>?
		let error = withUnsafeMutablePointer(to: &pointer) {
			if let phoneProbeMilliseconds {
				return _rust_bridge_idevice_verify_phone_identity($0, phoneProbeMilliseconds)
			}
			return _rust_bridge_idevice_fetch_udid($0)
		}

		try rustIdeviceThrowIfNeeded(error)

		guard let pointer else {
			throw NSError(
				domain: "minimuxer",
				code: -1,
				userInfo: [NSLocalizedDescriptionKey: "fetch_udid returned no device identifier and no error"]
			)
		}

		defer { _rust_bridge_idevice_free_string(pointer) }
		return String(cString: pointer)
	}

	// Prevent truncation before Rust checks the complete path component.
	private static func validateStagingBundle(_ bundleId: String) throws {
		if bundleId.utf8.contains(0) {
			throw NSError(domain: "minimuxer", code: -911,
			              userInfo: [NSLocalizedDescriptionKey: "AFCUnsafeStaging"])
		}
	}

	public static func yeetAppAfc(bundleId: String, ipaBytes: Data) throws {
		try validateStagingBundle(bundleId)
		let ipaLength = try rustIdeviceCheckedLength(ipaBytes.count)
		let error = ipaBytes.withUnsafeBytes { buffer in
			_rust_bridge_idevice_yeet_app_afc(
				bundleId,
				buffer.bindMemory(to: UInt8.self).baseAddress,
				ipaLength
			)
		}

		try rustIdeviceThrowIfNeeded(error)
	}

	public static func installIpa(bundleId: String) throws {
		try validateStagingBundle(bundleId)
		try rustIdeviceThrowIfNeeded(_rust_bridge_idevice_install_ipa(bundleId))
	}

	/// 上传 + 安装合并调用：**安装主链路**。
	/// 上传与安装必须共用同一条缓存的隧道会话（shim afcd 暂存视图绑定会话，
	/// 跨会话暂存包对 installd 不可见 → MissingPackagePath）。
	public static func stageAndInstall(bundleId: String, ipaBytes: Data) throws {
		try validateStagingBundle(bundleId)
		let ipaLength = try rustIdeviceCheckedLength(ipaBytes.count)
		let error = ipaBytes.withUnsafeBytes { buffer in
			_rust_bridge_idevice_stage_and_install(
				bundleId,
				buffer.bindMemory(to: UInt8.self).baseAddress,
				ipaLength
			)
		}

		try rustIdeviceThrowIfNeeded(error)
	}

	/// 带 AFC 上传进度的合并安装（0-1）。回调在 Rust 上传线程触发，Swift 负责换算与持有。
	public static func stageAndInstall(
		bundleId: String,
		ipaBytes: Data,
		progress: @escaping (Double) -> Void
	) throws {
		try validateStagingBundle(bundleId)
		let ipaLength = try rustIdeviceCheckedLength(ipaBytes.count)
		let box = ProgressCallbackBox(handler: progress)
		let ctx = Unmanaged.passRetained(box).toOpaque()
		defer { Unmanaged<ProgressCallbackBox>.fromOpaque(ctx).release() }

		let error = ipaBytes.withUnsafeBytes { buffer in
			_rust_bridge_idevice_stage_and_install_with_callback(
				bundleId,
				buffer.bindMemory(to: UInt8.self).baseAddress,
				ipaLength,
				progressTrampoline,
				UInt(bitPattern: ctx)
			)
		}

		try rustIdeviceThrowIfNeeded(error)
	}

	/// 承接 Rust 上传线程回传的 0-100，统一换算为 0-1 后回调上层。
	private static let progressTrampoline: @convention(c) (UInt64, UnsafeMutableRawPointer?) -> Void = { pct, ctx in
		guard let ctx else { return }
		let box = Unmanaged<ProgressCallbackBox>.fromOpaque(ctx).takeUnretainedValue()
		box.handler(Double(pct) / 100.0)
	}

	/// 作为不透明上下文传给 Rust 的回调容器，持有上层进度闭包。
	private final class ProgressCallbackBox {
		let handler: (Double) -> Void
		init(handler: @escaping (Double) -> Void) { self.handler = handler }
	}

	/// OTA：生成本地 HTTPS 证书（自签根 + 服务器叶子），返回 JSON（ca_pem/cert_pem/key_pem）
	public static func otaIdentityGenerate() throws -> String {
		guard let ptr = _rust_bridge_ota_identity_generate() else {
			throw NSError(domain: "minimuxer", code: -910, userInfo: [NSLocalizedDescriptionKey: "OTA 证书生成失败"])
		}
		let json = String(cString: ptr)
		_rust_bridge_idevice_free_string(ptr)
		return json
	}

	/// OTA：配置服务器资源（证书/清单/IPA 路径）
	public static func otaConfigure(
		caPem: String, certPem: String, keyPem: String,
		caProfilePath: String, manifestPath: String, ipaPath: String
	) throws {
		let err = _rust_bridge_ota_configure(caPem, certPem, keyPem, caProfilePath, manifestPath, ipaPath)
		try rustIdeviceThrowIfNeeded(err)
	}

	/// OTA：启动 HTTPS 服务器，返回端口
	public static func otaServe() throws -> UInt16 {
		var port: UInt16 = 0
		try withUnsafeMutablePointer(to: &port) { portPtr in
			let err = _rust_bridge_ota_serve(portPtr)
			try rustIdeviceThrowIfNeeded(err)
		}
		return port
	}

	public static func removeApp(bundleId: String) throws {
		try rustIdeviceThrowIfNeeded(_rust_bridge_idevice_remove_app(bundleId))
	}

	public static func lookupApp(bundleId: String) throws -> String? {
		var pointer: UnsafeMutablePointer<Int8>?
		let error = withUnsafeMutablePointer(to: &pointer) {
			_rust_bridge_idevice_lookup_app(bundleId, $0)
		}
		try rustIdeviceThrowIfNeeded(error)

		guard let pointer else {
			return nil
		}
		defer { _rust_bridge_idevice_free_string(pointer) }
		return String(cString: pointer)
	}

    public static func appIcons(bundleIDsJSON: String) throws -> String {
        var pointer: UnsafeMutablePointer<Int8>?
        let error = bundleIDsJSON.withCString { ids in
            _rust_bridge_idevice_app_icons(ids, &pointer)
        }
        try rustIdeviceThrowIfNeeded(error)
        guard let pointer else { return "{}" }
        defer { _rust_bridge_idevice_free_string(pointer) }
        return String(cString: pointer)
    }

	public static func listUserApps() throws -> String {
		var pointer: UnsafeMutablePointer<Int8>?
		let error = withUnsafeMutablePointer(to: &pointer) {
			_rust_bridge_idevice_list_user_apps($0)
		}
		try rustIdeviceThrowIfNeeded(error)
		guard let pointer else {
			throw NSError(
				domain: "Minimuxer.InstalledApps",
				code: 1,
				userInfo: [NSLocalizedDescriptionKey: "设备没有返回已安装应用清单"]
			)
		}
		defer { _rust_bridge_idevice_free_string(pointer) }
		return String(cString: pointer)
	}

	public static func listJITApps() throws -> String {
		var pointer: UnsafeMutablePointer<Int8>?
		let error = withUnsafeMutablePointer(to: &pointer) {
			_rust_bridge_idevice_list_jit_apps($0)
		}
		try rustIdeviceThrowIfNeeded(error)
		guard let pointer else {
			throw NSError(
				domain: "Minimuxer.JITApps",
				code: 1,
				userInfo: [NSLocalizedDescriptionKey: "设备没有返回 JIT 应用清单"]
			)
		}
		defer { _rust_bridge_idevice_free_string(pointer) }
		return String(cString: pointer)
	}
    public static func simulateLocation(latitude: Double, longitude: Double, start: Bool) throws {
        try rustIdeviceThrowIfNeeded(_rust_bridge_location_set(latitude, longitude, start))
    }

    public static func stopLocationSimulation() throws {
        try rustIdeviceThrowIfNeeded(_rust_bridge_location_stop())
    }

    public static func hasLocationSimulationSession() -> Bool {
        _rust_bridge_location_is_active()
    }

	public static func debugApp(appId: String) throws {
		try rustIdeviceThrowIfNeeded(_rust_bridge_idevice_debug_app(appId))
	}

	public static func launchAppForJIT(appId: String) throws -> UInt64 {
		var pid: UInt64 = 0
		let error = appId.withCString { appId in
			_rust_bridge_idevice_launch_app_for_jit(appId, &pid)
		}
		try rustIdeviceThrowIfNeeded(error)
		guard pid > 0 else {
			throw NSError(
				domain: "Minimuxer.JIT",
				code: 1,
				userInfo: [NSLocalizedDescriptionKey: "设备没有返回目标应用的进程 ID"]
			)
		}
		return pid
	}
    
    public static func returnToRunningJITApp(appID: String, expectedPID: UInt32) throws -> Bool {
        var matched: UInt8 = 0
        let error = appID.withCString {
            _rust_bridge_idevice_return_to_running_jit_app($0, expectedPID, &matched)
        }
        try rustIdeviceThrowIfNeeded(error)
        return matched != 0
    }

    public static func runningAppForJIT(appId: String) throws -> Int32? {
        var pid: UInt32 = 0
        let error = appId.withCString { appId in
            _rust_bridge_idevice_running_app_for_jit(appId, &pid)
        }
        try rustIdeviceThrowIfNeeded(error)
        return pid == 0 ? nil : Int32(exactly: pid)
    }

    public static func verifyLiveContainerProcess(appID: String, pid: UInt32) throws -> Bool {
        var matches: UInt8 = 0
        let error = appID.withCString {
            _rust_bridge_idevice_verify_live_container_process($0, pid, &matches)
        }
        try rustIdeviceThrowIfNeeded(error)
        return matches != 0
    }

    public static func debugApp(pid: UInt32) throws {
        try rustIdeviceThrowIfNeeded(_rust_bridge_idevice_debug_process(pid))
    }

	public static func installProvisioningProfile(_ profile: Data) throws {
		let profileLength = try rustIdeviceCheckedLength(profile.count)
		let error = profile.withUnsafeBytes { buffer in
			_rust_bridge_idevice_install_provisioning_profile(
				buffer.bindMemory(to: UInt8.self).baseAddress,
				profileLength
			)
		}

		try rustIdeviceThrowIfNeeded(error)
	}
    
    public static func dumpProfiles(_ docPath: String) throws {
		try rustIdeviceThrowIfNeeded(_rust_bridge_idevice_dump_provisioning_profile(docPath))
    }

	public static func removeProvisioningProfile(id: String) throws {
		try rustIdeviceThrowIfNeeded(_rust_bridge_idevice_remove_provisioning_profile(id))
	}

	public static func setRpPairingFile(_ pairingFile: String) throws {
		try rustIdeviceThrowIfNeeded(_rust_bridge_idevice_set_rppairing_file(pairingFile))
	}

    public static func mountPersonalizedDDI(image: Data, trustcache: Data, manifest: Data) -> Int32 {
        guard let imageLength = UInt32(exactly: image.count),
              let trustcacheLength = UInt32(exactly: trustcache.count),
              let manifestLength = UInt32(exactly: manifest.count) else { return 1 }
        return image.withUnsafeBytes { imgBuf in
            trustcache.withUnsafeBytes { tcBuf in
                manifest.withUnsafeBytes { manBuf in
                    _rust_bridge_idevice_mount_personalized_ddi(
                        imgBuf.bindMemory(to: UInt8.self).baseAddress, imageLength,
                        tcBuf.bindMemory(to: UInt8.self).baseAddress, trustcacheLength,
                        manBuf.bindMemory(to: UInt8.self).baseAddress, manifestLength,
                    )
                }
            }
        }
    }

}

@_silgen_name("rust_bridge_connection_log_initialize")
private func _rust_bridge_connection_log_initialize()
@_silgen_name("rust_bridge_connection_log_drain")
private func _rust_bridge_connection_log_drain() -> UnsafeMutablePointer<CChar>?

public enum MinimuxerConnectionDiagnostics {
    public static func initialize() { _rust_bridge_connection_log_initialize() }
    public static func drain() -> String? {
        guard let pointer = _rust_bridge_connection_log_drain() else { return nil }
        defer { _rust_bridge_idevice_free_string(pointer) }
        return String(cString: pointer)
    }
}
