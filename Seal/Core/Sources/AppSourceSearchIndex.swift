import Foundation

/// Built once for each catalog revision. Querying uses the cached title and pinyin
/// forms so typing does not run ICU transliteration across the catalog again.
struct AppSourceSearchIndex: Sendable {
    let revision: String
    private let entries: [Entry]

    init?(apps: [AppSourceApp], format: AppSourceFormat?, revision: String) {
        self.revision = revision
        var cachedFields: [String: Field] = [:]
        func field(_ value: String) -> Field {
            if let cached = cachedFields[value] { return cached }
            let result = Field(value)
            cachedFields[value] = result
            return result
        }

        var entries: [Entry] = []
        entries.reserveCapacity(apps.count)
        for (offset, app) in apps.enumerated() {
            if offset.isMultiple(of: 64), Task.isCancelled { return nil }
            let name = field(app.name)
            let category = appSourceCategoryDisplayName(app.category, sourceFormat: format)
            let context = [app.subtitle, category, app.category, app.developerName]
                .compactMap { $0 }
                .map(field)
            entries.append(Entry(app: app, name: name, context: context))
        }
        self.entries = entries
    }

    func matches(_ query: String) -> [AppSourceApp] {
        let term = Field.Query(query)
        let compact = term.compact
        let terms = Field.words(term.raw).map(String.init)
        let relatedGroups = Self.relatedTerms.filter { group in
            group.contains { field in
                field.compact == compact || field.pinyin == compact || field.initials == compact
            }
        }
        var ranked: [Int: [AppSourceApp]] = [:]
        for (offset, entry) in entries.enumerated() {
            if offset.isMultiple(of: 128), Task.isCancelled { return [] }
            if let rank = entry.rank(term, terms: terms, related: relatedGroups) {
                ranked[rank, default: []].append(entry.app)
            }
        }
        return ranked.keys.sorted().flatMap { ranked[$0, default: []] }
    }

    private struct Entry: Sendable {
        let app: AppSourceApp
        let name: Field
        let context: [Field]

        func rank(_ term: Field.Query, terms: [String], related: [[Field]]) -> Int? {
            let raw = term.raw
            let compact = term.compact
            if name.text == raw || (!compact.isEmpty && name.compact == compact) { return 0 }
            if name.text.hasPrefix(raw) || (!compact.isEmpty && name.compact.hasPrefix(compact))
                || name.pinyin == compact || name.initials == compact { return 1 }
            if name.hasPhoneticPrefix(compact) { return 2 }
            if term.matches(name) { return 3 }
            if context.contains(where: term.matches)
                || app.bundleIdentifier?.localizedStandardContains(raw) == true { return 4 }
            if terms.count > 1, terms.allSatisfy({ term in
                name.matches(term, term) || context.contains { $0.matches(term, term) }
            }) { return 5 }
            if related.contains(where: { group in
                group.contains { key in
                    name.text.contains(key.text) || context.contains { $0.text.contains(key.text) }
                }
            }) { return 6 }
            if app.localizedDescription?.localizedStandardContains(raw) == true
                || app.selectedVersion?.version?.localizedStandardContains(raw) == true
                || app.selectedVersion?.buildVersion?.localizedStandardContains(raw) == true { return 7 }
            return nil
        }
    }

    private typealias Field = PinyinSearchField

    private static let relatedTerms = [
        ["修图", "图片编辑", "照片编辑", "图像处理", "滤镜"],
        ["拍照", "相机", "摄影"],
        ["听歌", "音乐", "音乐播放器"],
        ["追剧", "影视", "电视剧", "视频播放器"],
        ["视频剪辑", "剪视频", "视频编辑"],
        ["导航", "地图", "路线规划"],
        ["记账", "账本", "账单管理"],
        ["笔记", "记事本", "备忘录"],
        ["天气", "气象", "天气预报"],
        ["阅读", "看书", "电子书"],
        ["健身", "运动", "锻炼"],
        ["输入法", "键盘"]
    ].map { $0.map(Field.init) }
}

/// Shared, immutable search keys for source names and guide content.
struct PinyinSearchField: Sendable {
    let text: String
    let compact: String
    let pinyin: String?
    let initials: String?

    init(_ value: String) {
        text = Self.normalize(value)
        compact = Self.compact(text)
        guard text.unicodeScalars.contains(where: Self.isHan) else {
            pinyin = nil
            initials = nil
            return
        }
        // Chinese runs are transliterated together for context. Latin words
        // stay intact in the initials, so 微信Pro also matches wxpro.
        var runs: [(text: String, isHan: Bool)] = []
        for scalar in text.unicodeScalars {
            let isHan = Self.isHan(scalar)
            if runs.last?.isHan != isHan { runs.append(("", isHan)) }
            runs[runs.count - 1].text.unicodeScalars.append(scalar)
        }
        var full = ""
        var abbreviated = ""
        for run in runs {
            let latin: String
            if run.isHan {
                // ICU can choose the wrong reading even for a complete Han run.
                let phraseAware = Self.phrasePronunciations.reduce(run.text) { text, phrase in
                    text.replacingOccurrences(of: phrase.word, with: " " + phrase.pinyin + " ")
                }
                latin = phraseAware.applyingTransform(.mandarinToLatin, reverse: false) ?? phraseAware
            } else {
                latin = run.text
            }
            let syllables = Self.words(Self.normalize(latin))
            let joined = syllables.joined()
            full += joined
            abbreviated += run.isHan ? String(syllables.compactMap(\.first)) : joined
        }
        pinyin = full
        initials = abbreviated
    }

    /// Normalize mixed input once per search, never once per catalog entry.
    struct Query: Sendable {
        let raw: String
        let compact: String
        private let mixed: PinyinSearchField?

        init(_ query: String) {
            raw = PinyinSearchField.normalize(query.trimmingCharacters(in: .whitespacesAndNewlines))
            compact = PinyinSearchField.compact(raw)
            mixed = raw.contains { $0.isASCII && $0.isLetter }
                && raw.unicodeScalars.contains(where: PinyinSearchField.isHan)
                ? PinyinSearchField(raw) : nil
        }

        func matches(_ field: PinyinSearchField) -> Bool {
            if field.matches(raw, compact) { return true }
            guard let mixed else { return false }
            if let full = mixed.pinyin, field.pinyin?.contains(full) == true { return true }
            // For 抖y or wx助手 keep the typed characters as a constraint.
            guard let initials = mixed.initials, field.initials?.contains(initials) == true else { return false }
            return raw.unicodeScalars.filter(PinyinSearchField.isHan).allSatisfy {
                field.text.unicodeScalars.contains($0)
            }
        }
    }

    func hasPhoneticPrefix(_ query: String) -> Bool {
        guard !query.isEmpty else { return false }
        return pinyin?.hasPrefix(query) == true || initials?.hasPrefix(query) == true
    }

    func matches(_ query: String, _ compactQuery: String) -> Bool {
        if text.contains(query) { return true }
        guard !compactQuery.isEmpty else { return false }
        return compact.contains(compactQuery) || pinyin?.contains(compactQuery) == true
            || (compactQuery.count >= 2 && initials?.contains(compactQuery) == true)
    }

    private static let phrasePronunciations = [
        (word: "地图", pinyin: "di tu"),
        (word: "地区", pinyin: "di qu"),
        (word: "音乐", pinyin: "yin yue")
    ]

    static func normalize(_ value: String) -> String {
        value.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
    }

    static func words(_ value: String) -> [Substring] {
        value.split { !$0.isLetter && !$0.isNumber }
    }

    static func compact(_ value: String) -> String {
        words(value).joined()
    }

    private static func isHan(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x3400...0x9FFF, 0xF900...0xFAFF, 0x20000...0x323AF: true
        default: false
        }
    }
}
