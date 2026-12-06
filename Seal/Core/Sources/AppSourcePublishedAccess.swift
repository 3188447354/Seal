import Foundation

/// Presentation and links published by a feed. An advertised web page does not
/// imply that the source supports Seal's in-app card submission protocol.
struct AppSourcePublishedAccess {
    let notice: String?
    let purchase: String?
    let redemption: String?
    let unlock: String?
    let redemptionUsesQuery: Bool?
    let deviceLookupUsesQuery: Bool?
    let echoedDeviceIdentifier: String?
    let explicitlyAnonymousDevice: Bool
    let membership: String?

    static func isSameHTTPSCatalog(_ requested: URL?, _ received: URL?) -> Bool {
        guard let requested, let received,
              let a = URLComponents(url: requested, resolvingAgainstBaseURL: false),
              let b = URLComponents(url: received, resolvingAgainstBaseURL: false),
              a.scheme?.lowercased() == "https", b.scheme?.lowercased() == "https",
              let host = a.host, host.caseInsensitiveCompare(b.host ?? "") == .orderedSame,
              (a.port ?? 443) == (b.port ?? 443),
              a.user == nil, a.password == nil, b.user == nil, b.password == nil,
              a.fragment == nil, b.fragment == nil,
              a.percentEncodedQuery == b.percentEncodedQuery else { return false }
        let path = a.percentEncodedPath
        let target = b.percentEncodedPath
        return path == target || (!path.hasSuffix("/") && !path.isEmpty && target == path + "/")
            || (!target.hasSuffix("/") && !target.isEmpty && path == target + "/")
    }

    private struct Field: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }
        init?(intValue: Int) { return nil }
        init(stringValue: String) { self.stringValue = stringValue }
    }

    private static let noticeFields = ["subtitle", "message", "notice", "announcement", "announcements", "bulletin"]
    private static let accessGroups: Set<String> = [
        "links", "urls", "actions", "access", "payment", "membership", "authorization", "auth",
        "device", "deviceinfo", "data", "source", "profile", "userinfo", "user", "license", "vip"
    ]
    private static let purchaseKeys = [
        "renewalurl", "renewurl", "purchaseurl", "purchaselink", "buyurl", "payurl",
        "checkouturl", "membershipurl", "subscriptionurl", "subscribeurl",
        "cardpurchaseurl", "cardshopurl", "shopurl", "storeurl", "buycardurl", "paymenturl",
        "购买地址", "卡密购买", "获取卡密", "续费地址",
        "renewal", "renew", "purchase", "buy", "shop", "pay", "checkout"
    ]
    private static let redemptionKeys = [
        "redeemurl", "redemptionurl", "activationurl", "activateurl", "cardredeemurl",
        "redeemlink", "activationlink", "exchangeurl", "cardactivationurl", "cardredemptionurl",
        "兑换地址", "卡密兑换", "激活地址", "兑换入口",
        "redeem", "redemption", "activate", "activation"
    ]
    private static let deviceTitles = [
        "udid": "设备 UDID", "deviceudid": "设备 UDID", "deviceuid": "设备 UID",
        "deviceid": "设备标识", "设备标识": "设备标识", "设备id": "设备标识",
        "deviceidentifier": "设备标识", "uniqueid": "设备标识", "currentudid": "设备 UDID", "当前设备udid": "设备 UDID", "本机udid": "设备 UDID",
        "ip": "当前 IP", "clientip": "当前 IP", "currentip": "当前 IP", "当前ip": "当前 IP", "deviceip": "当前 IP",
        "expire": "会员到期时间", "expires": "会员到期时间", "expiresat": "会员到期时间",
        "expiry": "会员到期时间", "expirydate": "会员到期时间", "expiretime": "会员到期时间",
        "memberexpiresat": "会员到期时间", "vipexpire": "会员到期时间",
        "vipexpiresat": "会员到期时间", "expiredate": "会员到期时间", "expiredat": "会员到期时间",
        "vipendtime": "会员到期时间", "expiration": "会员到期时间", "会员到期时间": "会员到期时间", "会员到期": "会员到期时间", "到期时间": "会员到期时间"
    ]

    init(from decoder: Decoder, description: String?) throws {
        let root = try decoder.container(keyedBy: Field.self)
        var entries: [String: String] = [:]
        var nestedMethods: [String: String] = [:]
        var structured: [String] = []
        var membershipValues = Set<String>()
        var nestedNotices: [String] = []
        func collect(_ container: KeyedDecodingContainer<Field>, depth: Int) {
            for key in container.allKeys.sorted(by: { $0.stringValue < $1.stringValue }) {
                let name = Self.normalized(key.stringValue)
                if let value = try? container.decode(String.self, forKey: key) {
                    if !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                       entries[name] == nil || depth == 0 { entries[name] = value }
                    if Self.deviceTitles[name] != nil { structured.append("\(key.stringValue): \(value)") }
                    if Self.deviceTitles[name] == "会员到期时间", let term = Self.cardMembershipText(value) {
                        membershipValues.insert(term)
                    }
                } else if Self.deviceTitles[name] != nil, let number = try? container.decode(Int64.self, forKey: key) {
                    structured.append("\(key.stringValue): \(number)")
                    if Self.deviceTitles[name] == "会员到期时间", let term = Self.cardMembershipText(String(number)) {
                        membershipValues.insert(term)
                    }
                } else if depth < 2, Self.accessGroups.contains(name) || Self.noticeFields.contains(name)
                            || Self.purchaseKeys.contains(name) || Self.redemptionKeys.contains(name)
                            || name == "unlockurl" || name == "unlocklink",
                          let child = try? container.nestedContainer(keyedBy: Field.self, forKey: key) {
                    if let link = ["url", "href", "link"].compactMap({ try? child.decode(String.self, forKey: Field(stringValue: $0)) }).first,
                       entries[name] == nil {
                        entries[name] = link
                    }
                    if let method = try? child.decode(String.self, forKey: Field(stringValue: "method")), depth == 0 {
                        nestedMethods[name] = method
                    }
                    if Self.noticeFields.contains(name) {
                        for field in ["title", "text", "message", "content", "body", "description"] {
                            nestedNotices += Self.textParts(in: child, for: Field(stringValue: field))
                        }
                    }
                    collect(child, depth: depth + 1)
                }
            }
        }
        collect(root, depth: 0)
        let texts = Self.noticeFields.flatMap { field in
            root.allKeys.filter { Self.normalized($0.stringValue) == field }.flatMap {
                Self.textParts(in: root, for: $0)
            }
        } + nestedNotices
        var seen = Set<Data>()
        let publishable = (texts + [description].compactMap { $0 }).filter { text in
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
            let blocks = Self.announcementBlocks(text)
            if !blocks.isEmpty, blocks.allSatisfy({ $0 == .horizontalRule }) { return true }
            return seen.insert(Data(text.utf8)).inserted
        }
        let readableText = publishable.joined(separator: "\n")
        notice = publishable.isEmpty ? (structured.isEmpty ? nil : structured.joined(separator: "\n")) : readableText
        let announcementMembership = Self.membershipTerm(in: readableText)
        membership = membershipValues.isEmpty
            ? nil : Self.resolvedMembershipTerm(Array(membershipValues) + [announcementMembership].compactMap { $0 })
        unlock = [entries["unlockurl"], entries["unlocklink"]].compactMap { $0 }.first(where: Self.looksLikeLink)
        func queryMethod(_ candidates: [String?]) -> Bool? {
            candidates.compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .first { $0 == "get" || $0 == "post" }
                .map { $0 == "get" }
        }
        redemptionUsesQuery = queryMethod(
            ["redemptionmethod", "unlockmethod", "cardmethod"].map { entries[$0] }
                + ["unlockurl", "unlocklink", "redemptionurl", "redeemurl", "redeem", "redemption"].map { nestedMethods[$0] }
        )
        deviceLookupUsesQuery = queryMethod(
            ["devicelookupmethod", "catalogmethod", "authorizationmethod"].map { entries[$0] }
                + ["device", "authorization"].map { nestedMethods[$0] }
        )
        let deviceKeys = ["udid", "deviceudid", "deviceuid", "deviceid", "currentudid",
                          "当前设备udid", "设备udid", "设备uid", "设备id"]
        let noticeDeviceValues = Self.displayText(readableText).split(whereSeparator: \.isNewline).compactMap { (line: Substring) -> String? in
            let parts = line.split(maxSplits: 1, omittingEmptySubsequences: false) { $0 == ":" || $0 == "：" }
            guard parts.count == 2, deviceKeys.contains(Self.normalized(String(parts[0]))) else { return nil }
            return String(parts[1])
        }
        let anonymousMarkers = ["未提供udid", "未提供", "未传入udid", "未传入", "未检测到udid"]
        let structuredDeviceValues = deviceKeys.compactMap { entries[$0] }
        let deviceValues = (structuredDeviceValues + noticeDeviceValues)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        let identifiers = Set(deviceValues.filter { Self.maskingDeviceIdentifiers(in: $0) == "••••••••" })
        let structuredIdentifiers = Set(structuredDeviceValues.map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }.filter { !$0.isEmpty && !anonymousMarkers.contains(Self.normalized($0)) })
        let candidates = identifiers.union(structuredIdentifiers)
        echoedDeviceIdentifier = candidates.count == 1 ? candidates.first : nil
        explicitlyAnonymousDevice = candidates.isEmpty && deviceValues.contains {
            anonymousMarkers.contains(Self.normalized($0))
        }
        purchase = Self.purchaseKeys.compactMap { entries[$0] }.first {
            Self.looksLikeLink($0) || AppSourceExternalAction.resolve($0) != nil
        }
            ?? Self.announcedPurchase(in: readableText)
        redemption = Self.redemptionKeys.compactMap { entries[$0] }.first(where: Self.looksLikeLink)
            ?? Self.announcedRedemption(in: readableText)
    }

    private static func textParts(in container: KeyedDecodingContainer<Field>, for key: Field) -> [String] {
        if let value = try? container.decode(String.self, forKey: key) { return [value] }
        return (try? container.decode([String].self, forKey: key)) ?? []
    }

    /// Keep the original line breaks and separators; remove only membership fields from the visible copy.
    static func announcementWithoutMembership(_ text: String) -> String {
        var result = ""
        var start = text.startIndex
        for end in text.indices where text[end].isNewline {
            let next = text.index(after: end)
            if membershipValue(in: text[start..<end]) == nil {
                result += text[start..<next]
            }
            start = next
        }
        if membershipValue(in: text[start...]) == nil { result += text[start...] }
        return result
    }

    private static let htmlRulePattern = #"(?i:<hr\b[^>]*>)"#
    private static let separatorRun = #"(?:[\-—–‑‐−─━═┄┅┈┉╌╍_*=·•][^\S\r\n]*){3,}"#

    static func isAnnouncementSeparatorLine(_ line: String) -> Bool {
        let normalized = announcementMarkup(line).trimmingCharacters(in: .whitespacesAndNewlines)
        return normalized.range(of: "^(?:" + htmlRulePattern + "|" + separatorRun + ")$", options: .regularExpression) != nil
    }

    private static func announcementMarkup(_ raw: String) -> String {
        var text = raw.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(
                of: #"(?i)<\s*(?:br\s*/?|/?p\b[^>]*|/?div\b[^>]*|/?li\b[^>]*)>"#,
                with: "\n", options: .regularExpression
            )
        for (entity, value) in [
            "&nbsp;": " ", "&#160;": " ", "&#45;": "-", "&#x2d;": "-",
            "&mdash;": "—", "&#8212;": "—", "&ndash;": "–", "&#8211;": "–"
        ] {
            text = text.replacingOccurrences(of: entity, with: value, options: .caseInsensitive)
        }
        return text
    }

    enum AnnouncementBlock: Equatable {
        case text(String)
        case horizontalRule
    }

    static func fillingBlankDeviceIdentifier(in raw: String, with identifier: String?) -> String {
        guard let identifier, !identifier.isEmpty,
              maskingDeviceIdentifiers(in: identifier) == "••••••••",
              raw.range(of: identifier, options: .caseInsensitive) == nil else { return raw }
        let text = announcementMarkup(raw)
        let blankDeviceLine = #"(?im)^[^\S\r\n]*(?:设备[^\S\r\n]*(?:U(?:D)?)?ID|UDID)[^\S\r\n]*[:：][^\S\r\n]*$"#
        guard let line = text.range(of: blankDeviceLine, options: .regularExpression) else { return raw }
        var filled = text
        filled.replaceSubrange(line, with: String(text[line]).trimmingCharacters(in: .whitespaces) + " " + identifier)
        return filled
    }

    static func announcementBlocks(_ raw: String) -> [AnnouncementBlock] {
        let normalizingBreaks = announcementMarkup(raw)
        let dividerLine = #"(?m:^[^\S\r\n]*"# + separatorRun + "$)"
        let rules = try? NSRegularExpression(pattern: htmlRulePattern + "|" + dividerLine)
        let matches = rules?.matches(in: normalizingBreaks, range: NSRange(normalizingBreaks.startIndex..., in: normalizingBreaks)) ?? []
        var blocks: [AnnouncementBlock] = []
        var start = normalizingBreaks.startIndex
        for rule in matches {
            guard let range = Range(rule.range, in: normalizingBreaks) else { continue }
            let text = announcementWithoutMembership(String(normalizingBreaks[start..<range.lowerBound]))
                .trimmingCharacters(in: .newlines)
            if !text.isEmpty { blocks.append(.text(text)) }
            blocks.append(.horizontalRule)
            start = range.upperBound
        }
        let tail = announcementWithoutMembership(String(normalizingBreaks[start...]))
        let finalText = matches.isEmpty ? tail : tail.trimmingCharacters(in: .newlines)
        if !finalText.isEmpty { blocks.append(.text(finalText)) }
        return blocks
    }

    static func membershipTerm(in notice: String?) -> String? {
        guard let notice else { return nil }
        return resolvedMembershipTerm(displayText(notice).split(whereSeparator: \.isNewline).compactMap(membershipValue))
    }

    static func resolvedMembershipTerm(_ values: [String]) -> String? {
        let terms = Set(values.map { cardMembershipText($0) ?? $0 }.filter { !$0.isEmpty })
        if terms.count == 1 {
            return values.first(where: { !$0.isEmpty })
        }
        if terms.contains("已到期") { return "已到期" }
        if values.contains(where: { cardMembershipText($0) == "未解锁" && !isAnonymousMembershipStatus($0) }) {
            return "未解锁"
        }
        let specific = Set(values.compactMap { value -> String? in
            guard !isAnonymousMembershipStatus(value), let term = cardMembershipText(value),
                  term != "已解锁" else { return nil }
            return term
        })
        if specific.count == 1 { return specific.first }
        if specific.isEmpty, terms.contains("已解锁") { return "已解锁" }
        return nil
    }

    private static func membershipValue(in line: Substring) -> String? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        if let bracket = trimmed.range(of: #"^【\s*(?:解锁码状态|解锁状态|卡密状态|授权状态)\s*】\s*[:：]?\s*"#,
                                      options: .regularExpression) {
            return trimmed[bracket.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let colon = trimmed.firstIndex(where: { $0 == ":" || $0 == "：" }) {
            let key = normalized(String(trimmed[..<colon]))
            if deviceTitles[key] == "会员到期时间"
                || ["到期", "会员有效期", "会员有效期至", "有效期至", "会员到期日期", "解锁码到期时间", "解锁码有效期", "解锁到期时间", "授权时常", "授权时长", "授权到期", "授权有效期", "解锁码状态", "解锁状态", "卡密状态", "授权状态"].contains(key) {
                return trimmed[trimmed.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            }
        }
        let labels = ["当前设备到期时间", "设备到期时间", "会员到期时间", "会员到期日期", "会员有效期至", "会员有效期", "会员到期", "有效期至", "到期时间"]
        for label in labels where trimmed.hasPrefix(label) {
            let value = trimmed.dropFirst(label.count)
                .trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: ":：")))
            if cardMembershipText(value) != nil { return value }
        }
        return nil
    }

    static func cardMembershipText(_ raw: String?) -> String? {
        guard let raw else { return nil }
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "。.!！"))
        if let label = value.range(of: #"^(?:(?:已解锁|已授权|已激活|已开通)[，,；;。\s]*)?(?:解锁码有效期至|解锁码到期时间|解锁到期时间|卡密有效期至|会员有效期至|会员到期时间|有效期至|有效至|到期时间|到期日期|有效期|到期)\s*[:：]?\s*"#,
                                   options: .regularExpression) {
            value.removeSubrange(label)
            value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !value.isEmpty else { return nil }
        switch value.lowercased() {
        case "永久", "永久有效", "有效期永久", "已解锁，永久有效", "已解锁,永久有效", "lifetime", "permanent": return "永久有效"
        case "已解锁", "已授权", "已激活", "已开通", "解锁成功", "unlocked", "authorized": return "已解锁"
        case "未解锁", "未开通", "未授权", "未激活", "超过有效期或未解锁源", "已到期或未解锁",
            "已过期或未解锁", "locked", "unauthorized": return "未解锁"
        case "已到期", "已过期", "expired": return "已到期"
        default: break
        }
        if let number = Double(value), number.isFinite, number >= 946_684_800, number < 4_102_444_800_000 {
            let seconds = number >= 1_000_000_000_000 ? number / 1_000 : number
            guard seconds < 4_102_444_800 else { return nil }
            return Date(timeIntervalSince1970: seconds).formatted(
                .dateTime.year().month(.twoDigits).day(.twoDigits).hour().minute()
            )
        }
        let publishedDate = #"^\d{4}[-/.年]\d{1,2}[-/.月]\d{1,2}(?:日)?(?:[ T]\d{1,2}:\d{2}(?::\d{2}(?:\.\d+)?)?(?:Z|[+-]\d{2}:?\d{2})?)?$"#
        return value.range(of: publishedDate, options: .regularExpression) == nil ? nil : value
    }

    static func membershipWasExtended(from old: String, to new: String) -> Bool {
        let oldState = cardMembershipText(old)
        let newState = cardMembershipText(new)
        if newState == "永久有效" { return oldState != "永久有效" }
        guard let newExpiry = membershipExpiry(new) ?? newState.flatMap(membershipExpiry),
              newExpiry > .now else { return false }
        if oldState == "未解锁" || oldState == "已到期" { return true }
        return (membershipExpiry(old) ?? oldState.flatMap(membershipExpiry)).map { newExpiry > $0 } ?? false
    }

    static func membershipIsActive(_ value: String, now: Date = .now) -> Bool {
        let state = cardMembershipText(value)
        return state == "永久有效" || state == "已解锁"
            || (membershipExpiry(value) ?? state.flatMap(membershipExpiry)).map { $0 > now } == true
    }

    /// Some sources display a combined public status and a distinct device-bound status.
    static func isAnonymousMembershipStatus(_ value: String?) -> Bool {
        guard let value else { return false }
        let key = normalized(value)
        return key.contains("或未解锁") || key.contains("或未授权")
    }

    private static func membershipExpiry(_ value: String) -> Date? {
        if let seconds = Int64(value), seconds > 0 {
            let interval = Double(seconds)
            return Date(timeIntervalSince1970: seconds >= 1_000_000_000_000 ? interval / 1_000 : interval)
        }
        if let date = ISO8601DateFormatter().date(from: value) { return date }
        let normalized = value.replacingOccurrences(of: #"年|月|/|(?<=^\d{4})\.|(?<=^\d{4}[-.]\d)\.|(?<=^\d{4}[-.]\d{2})\."#, with: "-", options: .regularExpression)
            .replacingOccurrences(of: "日", with: "")
            .replacingOccurrences(of: "T", with: " ")
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "Asia/Shanghai")
        formatter.isLenient = false
        for format in ["yyyy-MM-dd HH:mm:ss.SSSXXXXX", "yyyy-MM-dd HH:mm:ssXXXXX",
                       "yyyy-MM-dd HH:mm:ss.SSS", "yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd HH:mm", "yyyy-MM-dd"] {
            formatter.dateFormat = format
            if let date = formatter.date(from: normalized) { return date }
        }
        return nil
    }

    static func redemptionAlerts(in html: String) -> [(kind: String, text: String)] {
        let alertPattern = #"(?is)<div\b[^>]*class\s*=\s*["'][^"']*\bfp-alert--(error|success)\b[^"']*["'][^>]*>(.*?)</div>"#
        guard let alert = try? NSRegularExpression(pattern: alertPattern) else { return [] }
        let alerts = alert.matches(in: html, range: NSRange(html.startIndex..., in: html))
        return alerts.compactMap { match in
            guard let kind = Range(match.range(at: 1), in: html), let body = Range(match.range(at: 2), in: html) else { return nil }
            let plaintext = String(html[body]).replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
            return (html[kind].lowercased(), displayText(plaintext))
        }
    }

    static func reportsAlreadyRedeemed(_ message: String) -> Bool {
        let compact = message.lowercased().filter { !$0.isWhitespace }
        return [
            "已兑换", "已经兑换", "已被兑换", "已使用", "已经使用", "已被使用",
            "重复兑换", "已绑定此设备", "已在此设备使用", "已在此设备兑换", "已在当前设备兑换",
            "alreadyredeemed", "alreadyused"
        ].contains(where: { compact.contains($0) })
    }

    static func maskingDeviceIdentifiers(in value: String) -> String {
        value.replacingOccurrences(
            of: #"(?i)\b(?:[0-9a-f]{8}-[0-9a-f]{16}|[0-9a-f]{40})\b"#,
            with: "••••••••", options: .regularExpression
        )
    }

    static func displayText(_ value: String) -> String {
        value.replacingOccurrences(of: #"(?i)<\s*(?:br\s*/?|/p|/div|/li)\s*>"#, with: "\n", options: .regularExpression)
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&#58;", with: "：")
            .replacingOccurrences(of: "&amp;", with: "&")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func normalized(_ key: String) -> String {
        key.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    private static func looksLikeLink(_ value: String) -> Bool {
        guard let components = URLComponents(string: value) else { return false }
        if let scheme = components.scheme?.lowercased() { return scheme == "https" || scheme == "http" }
        return value.hasPrefix("/") && !value.hasPrefix("//")
    }

    static func looksLikeRedemption(_ value: String) -> Bool {
        guard looksLikeLink(value), let url = URL(string: value) else { return false }
        let parts = url.pathComponents.map { normalized($0) }
        let actions = ["redeem", "activate", "activation", "redemption", "unlock", "redeemphp", "exchange"]
        if parts.contains(where: { actions.contains($0) }) { return true }
        return URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.contains {
            ["action", "route", "page"].contains($0.name.lowercased())
                && actions.contains(normalized($0.value ?? ""))
        } == true
    }

    static func announcedPurchase(in text: String) -> String? {
        labeledURL(in: text, label: #"购买|续费|获取卡密|买卡|卡密商城|purchase|renew|buy"#)
    }

    static func announcedRedemption(in text: String) -> String? {
        labeledURL(in: text, label: #"兑换|激活|验证卡密|redeem|activate"#)
    }

    private static func labeledURL(in text: String, label: String) -> String? {
        let anchorPattern = #"(?i)<a\b[^>]*\bhref\s*=\s*["']((?:https?://|/(?!/))[^"']+)["'][^>]*>(?:(?!</a>).){0,96}?(?:"# + label + #")(?:(?!</a>).)*</a>"#
        let pattern = "(?i)(?:\(label))[^\\r\\n]{0,48}?(https?://[^\\s<>\\\"')\\]，。；、]+)"
        let markdownPattern = #"(?i)\[[^\]\r\n]{0,64}(?:"# + label
            + #")[^\]\r\n]*\]\(\s*((?:https?://|/(?!/))[^\s)]+)"#
        for pattern in [anchorPattern, markdownPattern, pattern] {
            guard let expression = try? NSRegularExpression(pattern: pattern),
                  let match = expression.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
                  let range = Range(match.range(at: 1), in: text) else { continue }
            return displayText(String(text[range]))
        }
        return nil
    }
}
