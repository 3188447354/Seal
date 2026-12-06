import Foundation

enum CertificateCapabilityText {
    private static let titles: [String: String] = [
        "application-identifier": "应用签名标识",
        "aps-environment": "接收远程推送通知",
        "beta-reports-active": "提交测试版反馈",
        "com.apple.CommCenter.fine-grained": "访问 CoreTelephony 服务",
        "com.apple.application-identifier": "应用签名标识",
        "com.apple.developer.ClassKit-environment": "接入课业 App",
        "com.apple.developer.accessibility.merchant-api-control": "商户无障碍接口控制",
        "com.apple.developer.accessory-access.usb": "申请控制 USB 配件",
        "com.apple.developer.accessory-data-provider": "通过扩展接收配件数据",
        "com.apple.developer.accessory-setup-discovery-extension": "通过扩展发现和设置配件",
        "com.apple.developer.accessory-transport-extension": "通过扩展向配件发送敏感数据",
        "com.apple.developer.accessory-transport-security": "通过扩展与配件交换加密密钥",
        "com.apple.developer.app-compute-category": "调整应用计算性能余量",
        "com.apple.developer.app-migration.data-container-access": "迁移应用数据",
        "com.apple.developer.applesignin": "使用 Apple 登录",
        "com.apple.developer.aps-environment": "接收远程推送通知",
        "com.apple.developer.arkit.barcode-detection.allow": "在空间中检测条码和二维码",
        "com.apple.developer.arkit.camera-region.allow": "访问 ARKit 相机区域",
        "com.apple.developer.arkit.main-camera-access.allow": "使用 Apple Vision Pro 主摄像头",
        "com.apple.developer.arkit.object-tracking-parameter-adjustment.allow": "调整空间物体追踪参数",
        "com.apple.developer.arkit.shared-coordinate-space.allow": "使用共享空间坐标",
        "com.apple.developer.arkit.visual-fidelity.allow": "读取空间画面的视觉质量",
        "com.apple.developer.associated-appclip-app-identifiers": "绑定轻 App",
        "com.apple.developer.associated-domains": "关联网站与通用链接",
        "com.apple.developer.associated-domains.applinks.read-write": "读写通用链接关联",
        "com.apple.developer.associated-domains.mdm-managed": "使用设备管理配置的关联域名",
        "com.apple.developer.authentication-services.account-creation-requires-phone-number": "在创建账户时要求提供电话号码",
        "com.apple.developer.authentication-services.autofill-credential-provider": "提供密码自动填充",
        "com.apple.developer.automated-device-enrollment.add-devices": "将设备添加到自动设备注册",
        "com.apple.developer.automatic-assessment-configuration": "提供考试模式",
        "com.apple.developer.avfoundation.multitasking-camera-access": "在多任务时继续使用相机",
        "com.apple.developer.avfoundation.uvc-device-access": "在 visionOS 访问 USB 摄像设备",
        "com.apple.developer.background-tasks.continued-processing.gpu": "在持续后台任务中使用图形处理器",
        "com.apple.developer.background-tasks.continued-processing.inference": "在持续后台任务中执行推理",
        "com.apple.developer.browser.app-installation": "浏览器安装应用",
        "com.apple.developer.calling-app": "可设为默认通话应用",
        "com.apple.developer.carplay-audio": "在 CarPlay 播放音频",
        "com.apple.developer.carplay-charging": "在 CarPlay 显示充电信息",
        "com.apple.developer.carplay-communication": "在 CarPlay 提供通信服务",
        "com.apple.developer.carplay-driving-task": "在 CarPlay 提供驾驶任务",
        "com.apple.developer.carplay-fueling": "在 CarPlay 提供加油服务",
        "com.apple.developer.carplay-maps": "在 CarPlay 提供导航",
        "com.apple.developer.carplay-messaging": "在 CarPlay 收发消息",
        "com.apple.developer.carplay-parking": "在 CarPlay 显示停车信息",
        "com.apple.developer.carplay-public-safety": "在 CarPlay 提供公共安全服务",
        "com.apple.developer.carplay-quick-ordering": "在 CarPlay 提供快速餐饮点单",
        "com.apple.developer.carplay-video": "在 CarPlay 播放视频",
        "com.apple.developer.carplay-voice-based-conversation": "在 CarPlay 提供语音对话",
        "com.apple.developer.carrier-messaging-app": "可设为默认运营商信息应用",
        "com.apple.developer.classkit-environment": "接入课业 App",
        "com.apple.developer.contacts.notes": "读取联系人备注",
        "com.apple.developer.conversation-accessibility": "在 FaceTime 通话中提供字幕或手语等实时辅助",
        "com.apple.developer.coremedia.hls.low-latency": "低延迟 HLS 播放（早期测试权限）",
        "com.apple.developer.coreml.neural-engine-access": "使用 Apple 神经网络引擎",
        "com.apple.developer.coremotion.head-pose": "用头部姿态调整空间音频方向",
        "com.apple.developer.declared-age-range": "请求用户年龄范围",
        "com.apple.developer.default-data-protection": "保护应用文件",
        "com.apple.developer.device-information.user-assigned-device-name": "读取用户设置的设备名称",
        "com.apple.developer.devicecheck.appattest-environment": "验证应用完整性",
        "com.apple.developer.dialing-app": "可设为默认拨号应用",
        "com.apple.developer.driverkit": "使用 DriverKit 驱动",
        "com.apple.developer.driverkit.transport.usb": "启用 USB 驱动通信",
        "com.apple.developer.driverkit.userclient-access": "连接指定 DriverKit 驱动",
        "com.apple.developer.embedded-web-browser-engine": "使用嵌入式浏览器引擎",
        "com.apple.developer.embedded-web-browser-engine.engine-association": "绑定嵌入式浏览器引擎",
        "com.apple.developer.energykit": "读取能源使用建议",
        "com.apple.developer.energykit.loadevents-experience": "使用能源负载事件",
        "com.apple.developer.enrollment-sso-capable": "在设备注册期间使用单点登录",
        "com.apple.developer.exposure-notification": "使用暴露通知",
        "com.apple.developer.family-controls": "提供家长控制",
        "com.apple.developer.family-controls.app-and-website-usage": "读取应用和网站使用情况",
        "com.apple.developer.fileprovider.testing-mode": "测试文件提供方的同步",
        "com.apple.developer.financekit": "访问财务数据",
        "com.apple.developer.foveated-streaming-provider": "在远程串流中使用注视点数据",
        "com.apple.developer.foveated-streaming-session": "参与注视点优化串流",
        "com.apple.developer.fskit.fsmodule": "提供 FSKit 文件系统模块",
        "com.apple.developer.game-center": "使用 Game Center",
        "com.apple.developer.group-session": "通过 SharePlay 共享活动",
        "com.apple.developer.health.fall-detection": "接收跌倒检测通知",
        "com.apple.developer.healthkit": "访问健康数据",
        "com.apple.developer.healthkit.access": "访问额外的健康数据类型",
        "com.apple.developer.healthkit.background-delivery": "在后台接收健康数据更新",
        "com.apple.developer.healthkit.recalibrate-estimates": "重新校准健康估算",
        "com.apple.developer.healthkit.research": "使用健康研究数据类型",
        "com.apple.developer.home": "使用家庭自动化",
        "com.apple.developer.homekit": "使用家庭控制",
        "com.apple.developer.icloud-container-development-container-identifiers": "访问开发环境的 iCloud 容器",
        "com.apple.developer.icloud-container-environment": "指定 iCloud 服务环境",
        "com.apple.developer.icloud-container-identifiers": "访问 iCloud 容器",
        "com.apple.developer.icloud-extended-share-access": "请求 CloudKit 共享信息",
        "com.apple.developer.icloud-services": "使用 iCloud 服务",
        "com.apple.developer.identity-document-services.document-provider.mobile-document-types": "提供指定类型的移动证件",
        "com.apple.developer.identity-document-services.document-provider.verifiable-credential-types": "提供指定类型的可验证凭证",
        "com.apple.developer.in-app-identity-presentment": "在应用内验证年龄或身份",
        "com.apple.developer.in-app-identity-presentment.merchant-identifiers": "指定应用内身份验证商户",
        "com.apple.developer.in-app-payments": "使用 Apple Pay",
        "com.apple.developer.journal.allow": "提供手记建议",
        "com.apple.developer.kernel.extended-virtual-addressing": "使用扩展虚拟地址空间",
        "com.apple.developer.kernel.increased-debugging-memory-limit": "提高调试内存上限",
        "com.apple.developer.kernel.increased-memory-limit": "使用更高的应用内存上限",
        "com.apple.developer.location.push": "使用位置推送服务扩展",
        "com.apple.developer.low-latency-streaming": "提供低延迟串流",
        "com.apple.developer.mail-client": "可设为默认邮件应用",
        "com.apple.developer.managed-app-distribution.install-ui": "显示受管理应用的安装界面",
        "com.apple.developer.maps": "提供地图路线",
        "com.apple.developer.marketplace.app-installation": "从应用市场安装应用",
        "com.apple.developer.matter.allow-setup-payload": "传递 Matter 配网信息",
        "com.apple.developer.media-device-discovery-extension": "通过扩展发现媒体设备",
        "com.apple.developer.media-device-extension": "通过扩展接入媒体设备",
        "com.apple.developer.memory.transfer_accept": "允许浏览器网页内容扩展增加内存",
        "com.apple.developer.memory.transfer_send": "允许浏览器渲染扩展转移内存",
        "com.apple.developer.messages.critical-messaging": "使用紧急信息能力",
        "com.apple.developer.messaging-app": "可设为默认信息应用",
        "com.apple.developer.navigation-app": "可设为默认导航应用",
        "com.apple.developer.networking.HotspotConfiguration": "配置 Wi-Fi 网络",
        "com.apple.developer.networking.HotspotHelper": "协助管理热点连接",
        "com.apple.developer.networking.carrier-constrained.app-optimized": "声明已为运营商卫星网络优化",
        "com.apple.developer.networking.carrier-constrained.appcategory": "指定访问运营商卫星网络的应用类别",
        "com.apple.developer.networking.manage-thread-network-credentials": "管理 Thread 网络凭据",
        "com.apple.developer.networking.multicast": "发送和接收局域网组播",
        "com.apple.developer.networking.multipath": "同时使用多个网络路径",
        "com.apple.developer.networking.networkextension": "使用网络扩展",
        "com.apple.developer.networking.slicing.appcategory": "指定 5G 网络切片的应用类别",
        "com.apple.developer.networking.slicing.trafficcategory": "指定 5G 网络切片的流量类别",
        "com.apple.developer.networking.vmnet": "管理虚拟机网络接口",
        "com.apple.developer.networking.vpn.api": "管理个人 VPN",
        "com.apple.developer.networking.wifi-info": "读取 Wi-Fi 网络信息",
        "com.apple.developer.nfc.hce": "使用 NFC 主机卡模拟",
        "com.apple.developer.nfc.hce.default-contactless-app": "可设为默认非接触式应用",
        "com.apple.developer.nfc.hce.iso7816.select-identifier-prefixes": "指定 NFC 卡模拟应用标识前缀",
        "com.apple.developer.nfc.readersession.felica.systemcodes": "限定 NFC 读取的 FeliCa 系统代码",
        "com.apple.developer.nfc.readersession.formats": "读取 NFC 标签",
        "com.apple.developer.nfc.readersession.iso7816.select-identifiers": "限定 NFC 读取的 ISO 7816 应用标识",
        "com.apple.developer.on-demand-install-capable": "使用轻 App",
        "com.apple.developer.parent-application-identifiers": "关联主应用",
        "com.apple.developer.pass-type-identifiers": "访问钱包凭证",
        "com.apple.developer.passkit.pass-presentation-suppression": "控制钱包凭证弹出",
        "com.apple.developer.persistent-content-capture": "持续捕捉内容",
        "com.apple.developer.playable-content": "接入车载媒体播放",
        "com.apple.developer.private-cloud-compute": "使用私有云计算",
        "com.apple.developer.protected-content": "阻止捕获应用内容",
        "com.apple.developer.proximity-reader.identity.display": "读取并仅显示身份信息",
        "com.apple.developer.proximity-reader.identity.read": "读取并接收身份验证数据",
        "com.apple.developer.push-to-talk": "提供按键对讲服务",
        "com.apple.developer.screen-capture.include-passthrough": "在录屏中包含现实透视画面",
        "com.apple.developer.secure-element-credential": "使用安全元件中的凭证",
        "com.apple.developer.secure-element-credential.default-contactless-app": "通过安全元件提供默认非接触式服务",
        "com.apple.developer.security.privileged-file-operations": "由系统授权执行特权文件操作",
        "com.apple.developer.sensitivecontentanalysis.client": "使用敏感内容分析",
        "com.apple.developer.sensorkit.reader.allow": "读取 SensorKit 传感器数据",
        "com.apple.developer.severe-vehicular-crash-event": "接收严重车祸事件",
        "com.apple.developer.side-button-access.allow": "接入设备侧边按钮",
        "com.apple.developer.siri": "使用 Siri 集成",
        "com.apple.developer.spatial-audio.profile-access": "使用个性化空间音频设置",
        "com.apple.developer.storekit.custom-purchase-link.allowed-regions": "指定 StoreKit 外部购买链接的适用地区",
        "com.apple.developer.storekit.external-link.account": "提供外部账户链接",
        "com.apple.developer.storekit.external-purchase": "使用外部购买方式",
        "com.apple.developer.storekit.external-purchase-link": "显示外部购买链接",
        "com.apple.developer.storekit.external-purchase-link-streaming": "音乐串流应用显示外部购买链接",
        "com.apple.developer.suggested-actions": "向系统提供建议操作",
        "com.apple.developer.superseded-application-identifiers": "替换旧应用并迁移数据",
        "com.apple.developer.sustained-execution": "维持稳定的图形处理性能",
        "com.apple.developer.system-extension.install": "启用或停用 macOS 系统扩展",
        "com.apple.developer.system-extension.redistributable": "允许其他团队分发 macOS 系统扩展",
        "com.apple.developer.team-identifier": "签名团队",
        "com.apple.developer.translation-app": "可设为默认翻译应用",
        "com.apple.developer.trustinsights.base": "指定 TrustInsights 使用的数据套件",
        "com.apple.developer.ubiquity-container-identifiers": "使用 iCloud 文档",
        "com.apple.developer.ubiquity-kvstore-identifier": "通过 iCloud 同步设置",
        "com.apple.developer.upi-device-validation": "为 UPI 金融交易注册设备",
        "com.apple.developer.user-fonts": "使用和安装自定义字体",
        "com.apple.developer.user-management": "识别设备上的用户",
        "com.apple.developer.usernotifications.communication": "发送通信通知",
        "com.apple.developer.usernotifications.critical-alerts": "发送重要警报",
        "com.apple.developer.usernotifications.filtering": "筛选远程通知",
        "com.apple.developer.usernotifications.time-sensitive": "发送时效性通知",
        "com.apple.developer.video-subscriber-single-sign-on": "使用电视服务商单点登录",
        "com.apple.developer.weatherkit": "获取 Apple 天气数据",
        "com.apple.developer.web-browser": "可设为默认浏览器",
        "com.apple.developer.web-browser-engine.host": "承载浏览器引擎",
        "com.apple.developer.web-browser-engine.networking": "运行浏览器引擎网络扩展",
        "com.apple.developer.web-browser-engine.rendering": "运行浏览器引擎渲染扩展",
        "com.apple.developer.web-browser-engine.restrict.notifyd": "限制浏览器访问系统通知服务",
        "com.apple.developer.web-browser-engine.webcontent": "运行浏览器引擎网页内容扩展",
        "com.apple.developer.web-browser.public-key-credential": "注册和验证通行密钥及安全密钥",
        "com.apple.developer.wifi-aware": "使用 Wi-Fi 感知发现和连接附近设备",
        "com.apple.developer.wifi-infrastructure": "接入 Wi-Fi 基础设施网络",
        "com.apple.developer.window-body-follow": "使窗口跟随用户移动",
        "com.apple.developer.wireless-insights.service-predictions": "读取无线服务预测",
        "com.apple.external-accessory.wireless-configuration": "配置无线配件",
        "com.apple.security.app-sandbox": "启用 macOS 应用沙盒",
        "com.apple.security.application-groups": "通过 App Groups 共享数据",
        "com.apple.security.assets.movies.read-only": "读取影片文件夹",
        "com.apple.security.assets.movies.read-write": "读写影片文件夹",
        "com.apple.security.assets.music.read-only": "读取音乐文件夹",
        "com.apple.security.assets.music.read-write": "读写音乐文件夹",
        "com.apple.security.assets.pictures.read-only": "读取图片文件夹",
        "com.apple.security.assets.pictures.read-write": "读写图片文件夹",
        "com.apple.security.automation.apple-events": "请求通过 Apple 事件自动控制其他应用",
        "com.apple.security.cs.allow-dyld-environment-variables": "允许动态链接器读取环境变量",
        "com.apple.security.cs.allow-jit": "允许运行即时编译的代码",
        "com.apple.security.cs.allow-unsigned-executable-memory": "允许使用未签名的可执行内存",
        "com.apple.security.cs.debugger": "允许调试工具连接符合条件的进程",
        "com.apple.security.cs.disable-executable-page-protection": "放宽可执行内存保护",
        "com.apple.security.cs.disable-library-validation": "放宽动态库签名校验",
        "com.apple.security.device.audio-input": "请求访问音频输入设备",
        "com.apple.security.device.bluetooth": "请求访问蓝牙设备",
        "com.apple.security.device.camera": "请求访问相机",
        "com.apple.security.device.microphone": "请求访问麦克风",
        "com.apple.security.device.usb": "访问 USB 设备",
        "com.apple.security.files.all": "访问全部文件",
        "com.apple.security.files.bookmarks.app-scope": "使用应用范围的安全书签",
        "com.apple.security.files.bookmarks.document-scope": "使用文档范围的安全书签",
        "com.apple.security.files.downloads.read-only": "读取下载文件夹",
        "com.apple.security.files.downloads.read-write": "读写下载文件夹",
        "com.apple.security.files.user-selected.executable": "向用户选择的位置写入可执行文件",
        "com.apple.security.files.user-selected.read-only": "读取用户选择的文件",
        "com.apple.security.files.user-selected.read-write": "读写用户选择的文件",
        "com.apple.security.get-task-allow": "允许调试应用",
        "com.apple.security.hardened-process": "启用进程安全加固",
        "com.apple.security.hardened-process.checked-allocations": "启用受检查的内存分配",
        "com.apple.security.hardened-process.checked-allocations.enable-pure-data": "启用纯数据内存分配",
        "com.apple.security.hardened-process.checked-allocations.enforce-checked-pointer-arithmetic-overflow": "检查指针运算是否溢出",
        "com.apple.security.hardened-process.checked-allocations.no-tagged-receive": "限制接收带标记的指针",
        "com.apple.security.hardened-process.checked-allocations.soft-mode": "使用内存分配检查的宽松模式",
        "com.apple.security.hardened-process.dyld-ro": "启用动态链接器只读保护",
        "com.apple.security.hardened-process.enhanced-security-version": "指定增强安全的版本",
        "com.apple.security.hardened-process.enhanced-security-version-string": "指定增强安全的版本字符串",
        "com.apple.security.hardened-process.hardened-heap": "启用堆内存加固",
        "com.apple.security.hardened-process.no-guard-objects": "配置防护对象限制",
        "com.apple.security.hardened-process.platform-restrictions": "指定平台限制",
        "com.apple.security.hardened-process.platform-restrictions-string": "指定平台限制字符串",
        "com.apple.security.hypervisor": "使用系统虚拟机监控程序",
        "com.apple.security.network.client": "发起网络连接",
        "com.apple.security.network.server": "接收网络连接",
        "com.apple.security.personal-information.addressbook": "请求访问通讯录",
        "com.apple.security.personal-information.calendars": "请求访问日历",
        "com.apple.security.personal-information.location": "请求访问位置",
        "com.apple.security.personal-information.photos-library": "请求访问照片图库",
        "com.apple.security.print": "使用打印服务",
        "com.apple.security.scripting-targets": "向指定应用的脚本功能发送 Apple 事件",
        "com.apple.security.smartcard": "访问智能卡",
        "com.apple.security.temporary-exception.apple-events": "向指定应用发送 Apple 事件的沙盒例外",
        "com.apple.security.temporary-exception.files.absolute-path.read-only": "读取指定绝对路径的沙盒例外",
        "com.apple.security.temporary-exception.files.absolute-path.read-write": "读写指定绝对路径的沙盒例外",
        "com.apple.security.temporary-exception.files.home-relative-path.read-only": "读取个人目录下指定路径的沙盒例外",
        "com.apple.security.temporary-exception.files.home-relative-path.read-write": "读写个人目录下指定路径的沙盒例外",
        "com.apple.security.temporary-exception.iokit-user-client-class": "访问指定 IOKit 客户端类的沙盒例外",
        "com.apple.security.temporary-exception.mach-lookup.global-name": "查找指定全局 Mach 服务的沙盒例外",
        "com.apple.security.temporary-exception.mach-register.global-name": "注册指定全局 Mach 服务的沙盒例外",
        "com.apple.security.virtualization": "使用系统虚拟化服务",
        "com.apple.smoot.subscriptionservice": "标识符合视频合作伙伴计划的应用",
        "com.apple.vm.device-access": "在虚拟机内使用主机 USB 设备",
        "com.apple.vm.hypervisor": "创建和管理虚拟机",
        "com.apple.vm.networking": "无需提升为管理员权限即可管理虚拟网络接口",
        "get-task-allow": "允许调试应用",
        "inter-app-audio": "在应用之间传输音频",
        "keychain-access-groups": "访问或共享钥匙串",
    ]

    enum Group: String, CaseIterable {
        case notifications = "通知与后台"
        case sharing = "共享与数据"
        case connectivity = "网络与连接"
        case system = "系统与服务"
        case identity = "签名身份"
        case other = "其他描述文件权限"

        var icon: String {
            switch self {
            case .notifications: "bell"
            case .sharing: "person.2"
            case .connectivity: "network"
            case .system: "square.grid.2x2"
            case .identity: "checkmark.seal"
            case .other: "doc.text"
            }
        }
    }

    static func group(for key: String) -> Group {
        guard title(for: key) != nil else { return .other }
        let text = key.lowercased()
        if isSigningIdentifier(key) { return .identity }
        if text.contains("notifications") || text.contains("aps-environment") || text.contains("background") { return .notifications }
        if text.contains("icloud") || text.contains("keychain") || text.contains("ubiquity") || text.contains("application-groups") || text.contains("data-container") { return .sharing }
        if text.contains("networking") || text.contains(".nfc.") || text.contains("associated-domains") { return .connectivity }
        return .system
    }

    static func isSigningIdentifier(_ key: String) -> Bool {
        ["application-identifier", "com.apple.application-identifier", "com.apple.developer.team-identifier"].contains(key)
    }

    static func excludesAuthorization(_ value: ProvisioningEntitlementValue) -> Bool {
        switch value {
        case .bool(false): true
        case .array(let entries): entries.isEmpty
        case .string(let text): text.isEmpty
        case .dictionary(let entries): entries.isEmpty
        default: false
        }
    }

    static func title(for key: String) -> String? { titles[key] }

    static func detail(for key: String, value: ProvisioningEntitlementValue) -> String {
        switch (key, value) {
        case ("com.apple.developer.applesignin", .array([.string("Default")])):
            return "可使用系统的 Apple 登录"
        case ("com.apple.developer.associated-domains", .array(let domains)):
            return domains.map { domain in
                guard case .string(let value) = domain,
                      let separator = value.firstIndex(of: ":") else { return displayValue(domain) }
                let service = String(value[..<separator])
                let host = value[value.index(after: separator)...]
                switch service {
                case "applinks": return "通用链接 · \(host)"
                case "webcredentials": return "网站共享登录凭据 · \(host)"
                case "activitycontinuation": return "接力 · \(host)"
                case "appclips": return "轻 App · \(host)"
                default: return value
                }
            }.joined(separator: "\n")
        case ("com.apple.developer.networking.networkextension", .array(let entries)):
            let names = [
                "packet-tunnel-provider": "数据包隧道",
                "app-proxy-provider": "应用代理",
                "content-filter-provider": "网络内容过滤",
                "dns-proxy": "DNS 代理",
                "dns-settings": "DNS 设置",
                "app-push-provider": "本地推送"
            ]
            if entries.isEmpty { return "空列表" }
            return entries.map { entry in
                guard case .string(let option) = entry else { return displayValue(entry) }
                return names[option] ?? option
            }.joined(separator: "\n")
        case ("com.apple.developer.user-fonts", .array(let entries)):
            if entries.isEmpty { return "未列出字体权限" }
            return entries.map { entry in
                switch entry {
                case .string("app-usage"): "使用系统中已安装的自定义字体"
                case .string("system-installation"): "经用户同意安装字体，供系统和其他应用使用"
                default: displayValue(entry, raw: true)
                }
            }.joined(separator: "\n")
        case ("com.apple.developer.coremedia.hls.low-latency", .bool(true)):
            return "用于低延迟 HLS 测试。自 iOS 14 起，原生播放端使用正式版低延迟 HLS 无需此权限。"
        case ("com.apple.developer.system-extension.install", .bool(true)):
            return "用于 macOS。在 iPhone 或 iPad 上无法启用 macOS 系统扩展。"
        case (_, _) where titles[key] == nil:
            return displayValue(value, raw: true)
        default:
            return displayValue(value)
        }
    }

    static func hasAdditionalDetail(for key: String) -> Bool {
        key == "com.apple.developer.coremedia.hls.low-latency" || key == "com.apple.developer.system-extension.install"
    }

    static func rawDetail(for value: ProvisioningEntitlementValue) -> String {
        displayValue(value, raw: true)
    }

    private static func displayValue(_ value: ProvisioningEntitlementValue, raw: Bool = false) -> String {
        switch value {
        case .bool(let enabled): enabled ? "开启（true）" : "关闭（false）"
        case .string("development") where !raw: "开发环境"
        case .string("production") where !raw: "生产环境"
        case .string(""): "空文字"
        case .string(let value): raw ? String(reflecting: value) : value
        case .integer(let value): String(value)
        case .real(let value): String(value)
        case .date(let value): value.ISO8601Format(.iso8601(timeZone: .gmt, includingFractionalSeconds: true))
        case .data(let data): "二进制设置（\(data.count) 字节，Base64）\n\(data.base64EncodedString())"
        case .array(let values):
            values.isEmpty ? "空列表" : values.map { child in
                let detail = displayValue(child, raw: raw)
                return raw ? "• " + detail.replacingOccurrences(of: "\n", with: "\n  ") : detail
            }.joined(separator: "\n")
        case .dictionary(let values):
            values.isEmpty ? "空字典" : values.sorted { $0.key < $1.key }
                .map { key, child in
                    let detail = displayValue(child, raw: raw)
                    return "\(key)  " + detail.replacingOccurrences(of: "\n", with: "\n  ")
                }.joined(separator: "\n")
        }
    }
}
