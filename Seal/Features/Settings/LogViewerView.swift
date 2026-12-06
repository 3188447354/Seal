import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// 续签完成通知：AppsViewModel 发出，AppContainer 监听并停止后台保活（省电）。
extension Notification.Name {
    static let sealRenewalCompleted = Notification.Name("sealRenewalCompleted")
    static let sealSelfRecordUpdated = Notification.Name("sealSelfRecordUpdated")
    /// 账号（重新）验证成功：SettingsViewModel 在账号落库后发出（userInfo 带
    /// `accountID`），AppsViewModel 据此自动续跑被双重认证中断的签名。
    static let sealAccountReverified = Notification.Name("sealAccountReverified")
}

private struct LogFailureDetail: Identifiable {
    let id = UUID()
    let title: String
    let reason: String
}

/// 仅显示签名、续签和更新的最终结果；完整诊断仍保留在导出日志中。
/// 日志结果筛选 chip（2026-10-24）：全部／成功／失败。
private enum LogResultFilter: String, CaseIterable {
    case all = "全部"
    case succeeded = "成功"
    case failed = "失败"
}

struct LogViewerView: View {
    @ObservedObject var viewModel: SettingsViewModel
    @State private var entries: [SealLogEntry]
    @State private var isLoading = true
    @State private var exportDocument: LogExportDocument?
    @State private var showClearConfirm = false
    @State private var selectedFailure: LogFailureDetail?
    @State private var exportFailure: ImportFailure?
    @State private var resultFilter: LogResultFilter = .all

    init(viewModel: SettingsViewModel) {
        self.viewModel = viewModel
        _entries = State(initialValue: LogViewerPolicy.visibleEntries(viewModel.logs))
    }

    private var filteredEntries: [SealLogEntry] {
        switch resultFilter {
        case .all: return entries
        case .succeeded: return entries.filter { isSuccessEntry($0) }
        case .failed: return entries.filter { isFailureEntry($0) }
        }
    }

    /// 有汇总的按汇总判（失败／待处理项＞0 即失败）；无汇总的按单条操作结果判。
    private func isFailureEntry(_ entry: SealLogEntry) -> Bool {
        if let summary = LogViewerPolicy.operationSummary(for: entry) {
            return summary.failedCount > 0 || summary.needsActionCount > 0
        }
        return LogViewerPolicy.operationResult(for: entry) == .failure
    }

    private func isSuccessEntry(_ entry: SealLogEntry) -> Bool {
        if let summary = LogViewerPolicy.operationSummary(for: entry) {
            return summary.succeededCount > 0 && summary.failedCount == 0 && summary.needsActionCount == 0 && summary.awaitingCount == 0
        }
        return LogViewerPolicy.operationResult(for: entry) == .success
    }

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                Text("最近 20 条操作结果 · 完整日志可从右上角导出")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .singleLine()
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 12)

                HStack(spacing: 8) {
                    ForEach(LogResultFilter.allCases, id: \.self) { filter in
                        Button { resultFilter = filter } label: {
                            Text(filter.rawValue)
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(
                                    resultFilter == filter ? Color.sealAccent : Color.sealTextSecondary
                                )
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(
                                    resultFilter == filter
                                        ? Color.sealAccent.opacity(0.12)
                                        : Color.sealSurface,
                                    in: Capsule()
                                )
                        }
                        .buttonStyle(.plain)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.bottom, 8)

                if entries.isEmpty && isLoading {
                    ProgressView("正在读取日志")
                        .font(.subheadline)
                        .frame(maxWidth: .infinity)
                        .padding(.top, 36)
                } else if filteredEntries.isEmpty {
                    ContentUnavailableView {
                        Label(
                            entries.isEmpty ? "暂无日志结果" : "没有符合筛选的结果",
                            systemImage: entries.isEmpty
                                ? "doc.text.magnifyingglass" : "line.3.horizontal.decrease.circle"
                        )
                    } description: {
                        Text(entries.isEmpty
                            ? "签名、续签与更新的结果会出现在这里。"
                            : "换个筛选条件试试。")
                            .font(.subheadline)
                            .singleLine()
                    }
                    .padding(.top, 24)
                } else {
                    ForEach(filteredEntries) { entry in
                        LogEntryRow(entry: entry) { title, reason in
                            selectedFailure = LogFailureDetail(title: title, reason: reason)
                        }
                        .padding(.vertical, 10)
                        Divider()
                    }
                }
            }
            .padding(.horizontal, 18)
            .padding(.top, 8)
            .padding(.bottom, 20)
        }
        .background(Color(.systemBackground))
        .refreshable { await loadEntries() }
        .navigationTitle("日志")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button { showClearConfirm = true } label: {
                    Image(systemName: "trash")
                        .sealNavigationActionLabel()
                        .foregroundStyle(Color.sealDanger)
                }
                Button(action: exportLogs) {
                    Image(systemName: "square.and.arrow.up")
                        .sealNavigationActionLabel()
                        .foregroundStyle(Color.sealAccent)
                }
            }
        }
        .alert("清空日志？", isPresented: $showClearConfirm) {
            Button("取消", role: .cancel) {}
            Button("清空", role: .destructive) { Task { await clearLogs() } }
        } message: {
            Text("将删除所有本地日志，此操作不可恢复。")
        }
        .alert(item: $exportFailure) { failure in
            Alert(
                title: Text(failure.title),
                message: Text("\(failure.reason)\n\n\(failure.recovery)"),
                dismissButton: .default(Text("好的"))
            )
        }
        .sheet(item: $selectedFailure) { detail in
            LogFailureReasonSheet(detail: detail)
        }
        .task { await loadEntries() }
        .onReceive(NotificationCenter.default.publisher(for: .sealRenewalCompleted)) { _ in
            Task { await loadEntries() }
        }
        .sheet(item: $exportDocument) { document in
            ShareSheet(activityItems: [document.url])
        }
    }

    private func loadEntries() async {
        entries = await viewModel.logEntriesForViewing()
        isLoading = false
    }

    private func exportLogs() {
        Task {
            do {
                let url = try await viewModel.materializeLogExport()
                guard let document = LogExportDocument(url: url) else {
                    exportFailure = ImportFailure(
                        title: "无法导出日志",
                        reason: "日志文件写入后未找到。",
                        recovery: "稍后重试",
                        code: "SEAL-LOG-002"
                    )
                    return
                }
                exportDocument = document
            } catch let failure as ImportFailure {
                exportFailure = failure
            } catch {
                exportFailure = ImportFailure(
                    title: "无法导出日志",
                    reason: error.localizedDescription,
                    recovery: "稍后重试",
                    code: "SEAL-LOG-002"
                )
            }
        }
    }

    private func clearLogs() async {
        await viewModel.clearLogs()
        await loadEntries()
    }
}

private struct LogEntryRow: View {
    let entry: SealLogEntry
    let onSelectFailure: (String, String) -> Void

    private var summary: RenewalRoundSummary? {
        LogViewerPolicy.operationSummary(for: entry)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if let summary {
                HStack(spacing: 8) {
                    // 标题行里的日期段同样等宽，与单条行的时间戳成列。
                    (Text(headingDate(summary))
                        .font(.system(size: 14, weight: .semibold, design: .monospaced))
                        + Text(" · \(headingTitle(summary))")
                        .font(.system(size: 14, weight: .semibold)))
                        .foregroundStyle(.primary)
                        .singleLine()
                    Spacer(minLength: 2)
                    Text(statusTitle(summary))
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(statusColor(summary))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(statusColor(summary).opacity(0.12), in: Capsule())
                }

                ForEach(summary.items.indices, id: \.self) { index in
                    itemRow(summary.items[index])
                }

                Text(footer(summary))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                    .singleLine()
                    .padding(.top, 1)
            } else {
                fallbackRow
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func itemRow(_ item: RenewalRoundItem) -> some View {
        HStack(spacing: 7) {
            Text(item.isSignedPendingInstallation ? "·" : marker(item.outcome))
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(item.isSignedPendingInstallation ? Color.sealWarning : outcomeColor(item.outcome))
                .frame(width: 14, alignment: .leading)

            Text(item.appName)
                .font(.system(size: 14))
                .foregroundStyle(.primary)
                .singleLine()

            Spacer(minLength: 2)

            switch item.outcome {
            case _ where item.isSignedPendingInstallation:
                Button("已签名·待安装") {
                    onSelectFailure("\(item.appName) 安装未完成", item.failureReason ?? entry.message)
                }
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Color.sealWarning)
                .singleLine()
            case .succeeded:
                Text(item.profileOnly == true ? "描述文件已更新" : item.profileExpirationDate.map {
                    "有效期至 \(RenewalRoundSummary.formatExpirationDate($0))"
                } ?? "成功")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .singleLine()
            case .failed:
                Button("查看失败原因") {
                    let reason = item.failureReason?.trimmingCharacters(in: .whitespacesAndNewlines)
                    onSelectFailure(
                        "\(item.appName) 失败原因",
                        reason?.isEmpty == false ? reason! : entry.message
                    )
                }
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Color.sealAccent)
                .lineLimit(1)
                .fixedSize()
            case .needsAction:
                Button("查看原因") {
                    let reason = item.failureReason?.trimmingCharacters(in: .whitespacesAndNewlines)
                    onSelectFailure(
                        "\(item.appName) 未执行原因",
                        reason?.isEmpty == false ? reason! : entry.message
                    )
                }
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Color.sealAccent)
                .lineLimit(1)
                .fixedSize()
            case .awaitingConfirmation:
                Text("等待确认")
                    .font(.system(size: 12))
                    .foregroundStyle(Color.sealWarning)
                    .singleLine()
            }
        }
        .frame(minHeight: 23)
    }

    private var fallbackRow: some View {
        HStack(spacing: 7) {
            // 时间戳等宽成列（2026-10-24）：比例字体下各行时间起止参差，列对不齐。
            Text(SealSettingsDateFormatter.string(from: entry.timestamp))
                .font(.system(size: 13, weight: .semibold, design: .monospaced))
                .singleLine()
            Text("· \(categoryTitle(entry.category))")
                .font(.system(size: 13, weight: .semibold))
                .singleLine()
            Spacer(minLength: 2)
            if LogViewerPolicy.operationResult(for: entry) == .failure {
                Text("×")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Color.sealDanger)
                Button("查看失败原因") {
                    onSelectFailure("失败原因", entry.message)
                }
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Color.sealAccent)
                .lineLimit(1)
                .fixedSize()
            } else {
                Text(entry.category == .ipaImport ? entry.message : "✓ 成功")
                    .font(.system(size: 12))
                    .foregroundStyle(Color.sealSuccess)
                    .singleLine()
            }
        }
        .frame(minHeight: 23)
    }

    private func headingDate(_ summary: RenewalRoundSummary) -> String {
        SealSettingsDateFormatter.string(from: entry.timestamp)
    }

    private func headingTitle(_ summary: RenewalRoundSummary) -> String {
        let title = summary.operationTitle
        if summary.operation == .batchRenewal {
            return "\(title) · \(summary.items.count)个App"
        }
        return title
    }

    private func categoryTitle(_ category: SealLogEntry.Category) -> String {
        switch category {
        case .signing: "签名"
        case .renewal: "续签"
        case .installation: "安装"
        case .ipaImport: "导入 IPA"
        case .account, .pairing, .system: "操作"
        }
    }

    private func statusTitle(_ summary: RenewalRoundSummary) -> String {
        if summary.items.count == 1, summary.items[0].isSignedPendingInstallation { return "待安装" }
        if summary.awaitingCount > 0 { return "待确认" }
        if summary.failedCount > 0 {
            return summary.succeededCount > 0 ? "部分失败" : "失败"
        }
        if summary.needsActionCount > 0 {
            return summary.succeededCount > 0 ? "部分未执行" : "未执行"
        }
        if summary.items.isEmpty == false, summary.items.allSatisfy({ $0.profileOnly == true }) {
            return "描述文件已更新"
        }
        return "成功"
    }

    private func statusColor(_ summary: RenewalRoundSummary) -> Color {
        if summary.items.count == 1, summary.items[0].isSignedPendingInstallation { return .sealWarning }
        if summary.failedCount > 0 { return .sealDanger }
        if summary.needsActionCount > 0 || summary.awaitingCount > 0 { return .sealWarning }
        return .sealSuccess
    }

    private func footer(_ summary: RenewalRoundSummary) -> String {
        let duration = RenewalRoundSummary.formatDuration(summary.totalDuration)
        if summary.items.count == 1, summary.items[0].isSignedPendingInstallation { return "共计 \(duration) · 待安装" }
        if summary.items.isEmpty == false, summary.items.allSatisfy({ $0.profileOnly == true }) { return "共计 \(duration)" }
        if summary.awaitingCount > 0 { return "共计 \(duration) · 待确认" }
        if summary.operation == .singleSigning
            || summary.operation == .certificateSigning
            || summary.operation == .singleRenewal
            || summary.operation == .singleUpdate {
            let failed = summary.failedCount + summary.needsActionCount > 0
            return "共计 \(duration) · \(failed ? "失败" : "成功")"
        }
        if summary.failedCount + summary.needsActionCount == 0 {
            return "共计 \(duration) · \(summary.succeededCount)/\(summary.items.count) 成功"
        }
        return "完成 · 共计 \(duration) · \(summary.succeededCount) 成功 · \(summary.failedCount + summary.needsActionCount)失败"
    }

    private func marker(_ outcome: RenewalRoundItem.Outcome) -> String {
        switch outcome {
        case .succeeded: "✓"
        case .failed: "×"
        case .needsAction: "!"
        case .awaitingConfirmation: "·"
        }
    }

    private func outcomeColor(_ outcome: RenewalRoundItem.Outcome) -> Color {
        switch outcome {
        case .succeeded: .sealSuccess
        case .failed: .sealDanger
        case .needsAction: .sealWarning
        case .awaitingConfirmation: .sealWarning
        }
    }
}

private struct LogFailureReasonSheet: View {
    let detail: LogFailureDetail
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                Text(detail.reason)
                    .font(.body)
                    .foregroundStyle(.primary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(20)
            }
            .background(Color(.systemBackground))
            .navigationTitle(detail.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        UIPasteboard.general.string = detail.reason
                    } label: {
                        Label("复制", systemImage: "doc.on.doc")
                            .labelStyle(.iconOnly)
                            .sealNavigationActionLabel()
                    }
                }
            }
        }
        .sealFixedDrawerHeight(.standard)
    }
}

struct ShareSheet: UIViewControllerRepresentable {
    let activityItems: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: activityItems, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
