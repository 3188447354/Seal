import SwiftUI

struct StorageMaintenanceView: View {
    @ObservedObject var viewModel: SettingsViewModel
    @State private var isCleaning = false

    var body: some View {
        ScrollView(showsIndicators: false) {
            VStack(spacing: 20) {
                if viewModel.hasStorageUsageSnapshot {
                    SealAdaptivePair {
                        summaryCard
                    } secondary: {
                        usageCard
                    }
                    if hasCleanableFiles {
                        cleanupButton
                    }
                } else {
                    ContentUnavailableView("暂时无法读取存储用量", systemImage: "internaldrive")
                }
            }
            .padding(20)
            .sealReadableWidth()
        }
        .navigationTitle("存储与维护")
        .navigationBarTitleDisplayMode(.inline)
        .task { await viewModel.refreshStorageOnEntry() }
        .refreshable { await viewModel.refreshStorageUsage() }
        .sealScreenBackground()
    }

    private var summaryCard: some View {
        VStack(spacing: 10) {
            Image(systemName: "internaldrive")
                .font(.system(size: 48, weight: .medium))
                .foregroundStyle(Color.sealAccent)
            Text(viewModel.storageUsage.total.sealFormattedByteCount)
                .font(.title2.weight(.semibold))
            Text("Seal 本地文件")
                .font(.subheadline)
                .foregroundStyle(Color.sealTextSecondary)
                .singleLine()
        }
        .frame(maxWidth: .infinity)
        .padding(28)
        .sealContentCard(.prominent)
    }

    private var usageCard: some View {
        VStack(spacing: 0) {
            usageRow("导入的 IPA", viewModel.storageUsage.originalIPAs)
            Divider()
            usageRow("签名缓存", viewModel.storageUsage.signedIPAs)
            Divider()
            usageRow("应用与源图标", viewModel.storageUsage.iconFiles)
            Divider()
            usageRow("本地记录", viewModel.storageUsage.records)
            Divider()
            usageRow("软件源下载", viewModel.storageUsage.sourceDownloads)
            Divider()
            usageRow("临时缓存", viewModel.storageUsage.temporary)
            Divider()
            usageRow("未关联文件", viewModel.storageUsage.orphaned)
            Divider()
            usageRow("其他文件", viewModel.storageUsage.otherFiles)
        }
        .padding(.horizontal, 16)
        .sealContentCard(.standard)
    }

    private var hasCleanableFiles: Bool {
        viewModel.storageUsage.temporary > 0 || viewModel.storageUsage.orphaned > 0
    }

    private var cleanupButton: some View {
        Button {
            Task { await cleanStorage() }
        } label: {
            HStack(spacing: 8) {
                if isCleaning { ProgressView().tint(.white) }
                Text(isCleaning ? "正在清理…" : "一键清理")
                    .font(.body.weight(.semibold))
            }
            .frame(maxWidth: .infinity)
        }
        .sealPrimaryAction(cornerRadius: 14)
        .disabled(isCleaning)
    }

    @MainActor
    private func cleanStorage() async {
        guard !isCleaning else { return }
        isCleaning = true
        defer { isCleaning = false }
        await viewModel.clearUnusedStorageFiles()
    }

    private func usageRow(_ title: String, _ value: Int64) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text(value.sealFormattedByteCount)
                .foregroundStyle(Color.sealTextSecondary)
                .singleLine()
        }
        .frame(minHeight: 54)
    }
}
