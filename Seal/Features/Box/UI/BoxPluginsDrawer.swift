import SwiftUI
import UniformTypeIdentifiers

/// One per-guest plugin (.dylib in the app's Tweaks folder; disabled
/// plugins carry a .disabled suffix TweakLoader skips).
struct BoxPlugin: Identifiable, Equatable, Sendable {
    var id: String { name }
    let name: String
    let enabled: Bool
}

/// Plugin management subpage: import dylib, enable/disable, delete.
/// Enabled plugins are injected by TweakLoader at guest launch;
/// changes apply on next launch (running guest keeps its loaded set).
struct BoxPluginsDrawer: View {
    let appName: String
    let isRunning: Bool
    var load: () async -> [BoxPlugin]
    var onImport: (URL) async throws -> [BoxPlugin]
    var onToggle: (BoxPlugin, Bool) async throws -> [BoxPlugin]
    var onDelete: (BoxPlugin) async throws -> [BoxPlugin]
    let onBack: () -> Void
    var onChanged: () -> Void = {}

    @State private var plugins: [BoxPlugin] = []
    @State private var loaded = false
    @State private var showsImporter = false
    @State private var failure: String?
    @State private var pendingDelete: BoxPlugin?

    var body: some View {
        SealDrawer(
            heightTier: .standard, appliesFixedHeight: false,
            fixedHeader: AnyView(header)
        ) {
            VStack(spacing: 14) {
                if plugins.isEmpty {
                    SealAppOperationCard {
                        Text(loaded ? "暂无插件。导入 .dylib 插件后，下次启动客应用时注入。"
                                    : "正在读取插件…")
                            .font(.footnote)
                            .foregroundStyle(Color.sealTextSecondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(14)
                    }
                } else {
                    SealAppOperationCard {
                        ForEach(Array(plugins.enumerated()), id: \.element.id) { index, plugin in
                            if index > 0 { Divider().padding(.leading, 14) }
                            HStack(spacing: 10) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(plugin.name)
                                        .font(.system(size: 14))
                                        .lineLimit(1)
                                        .minimumScaleFactor(0.6)
                                    Text(plugin.enabled ? "已启用 · 启动时注入" : "已停用")
                                        .font(.caption)
                                        .foregroundStyle(Color.sealTextSecondary)
                                }
                                Spacer()
                                Toggle("", isOn: Binding(
                                    get: { plugin.enabled },
                                    set: { value in toggle(plugin, value) }
                                ))
                                .labelsHidden()
                                .tint(.sealAccent)
                                Button(role: .destructive) {
                                    pendingDelete = plugin
                                } label: {
                                    Image(systemName: "trash")
                                }
                                .accessibilityLabel("删除插件 " + plugin.name)
                            }
                            .padding(.horizontal, 14)
                            .frame(minHeight: 48)
                        }
                    }
                }
                if isRunning {
                    Text("客应用正在运行，插件变更在下次启动时生效。")
                        .font(.footnote)
                        .foregroundStyle(Color.sealTextSecondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(.bottom, 12)
        } footer: {
            Button("导入插件") { showsImporter = true }
                .sealPrimaryAction(cornerRadius: SealLayout.primaryActionCornerRadius)
                .accessibilityIdentifier("box-plugins-import")
        }
        .task {
            plugins = await load()
            loaded = true
        }
        .fileImporter(isPresented: $showsImporter,
                      allowedContentTypes: [UTType(filenameExtension: "dylib") ?? .data]) { result in
            guard case .success(let url) = result else { return }
            Task { @MainActor in
                do {
                    plugins = try await onImport(url)
                    onChanged()
                } catch {
                    failure = "插件导入失败：\(error.localizedDescription)"
                }
            }
        }
        .confirmationDialog("删除插件？", isPresented: Binding(
            get: { pendingDelete != nil },
            set: { if !$0 { pendingDelete = nil } }
        ), titleVisibility: .visible) {
            Button("删除", role: .destructive) {
                guard let plugin = pendingDelete else { return }
                pendingDelete = nil
                Task { @MainActor in
                    do {
                        plugins = try await onDelete(plugin)
                        onChanged()
                    } catch {
                        failure = "插件删除失败：\(error.localizedDescription)"
                    }
                }
            }
            Button("取消", role: .cancel) { pendingDelete = nil }
        } message: {
            Text(pendingDelete?.name ?? "")
        }
        .alert("插件", isPresented: Binding(
            get: { failure != nil },
            set: { if !$0 { failure = nil } }
        )) {
            Button("知道了", role: .cancel) { failure = nil }
        } message: {
            Text(failure ?? "")
        }
    }

    private var header: some View {
        ZStack {
            Text("插件")
                .font(.title3.weight(.bold))
                .foregroundStyle(.primary)
                .accessibilityAddTraits(.isHeader)
            HStack {
                Button("返回", action: onBack)
                    .font(.subheadline)
                    .foregroundStyle(Color.sealAccent)
                    .frame(minHeight: 44)
                    .accessibilityIdentifier("box-plugins-back")
                Spacer()
            }
        }
    }

    private func toggle(_ plugin: BoxPlugin, _ value: Bool) {
        Task { @MainActor in
            do {
                plugins = try await onToggle(plugin, value)
                onChanged()
            } catch {
                failure = "插件状态修改失败：\(error.localizedDescription)"
            }
        }
    }
}
