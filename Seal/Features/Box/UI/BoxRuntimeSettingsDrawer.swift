import SwiftUI

/// Secondary page inside the existing app-operation sheet. Runtime settings
/// are confirmed by the service snapshot; the view never grants permissions.
struct BoxRuntimeSettingsDrawer: View {
    let presentation: BoxRuntimeSettingsPresentation?
    let onBack: () -> Void
    var onAction: ((BoxRuntimeSettingsAction) -> Void)? = nil

    var body: some View {
        SealDrawer(
            heightTier: .standard, appliesFixedHeight: false,
            fixedHeader: AnyView(header)
        ) {
            VStack(spacing: 14) {
                SealAppOperationCard {
                    choiceRow(.mode)
                    divider
                    choiceRow(.renderer)
                    divider
                    choiceRow(.architecture)
                }

                SealAppOperationCard {
                    toggleRow(.jit)
                    divider
                    toggleRow(.diagnostics)
                    divider
                    toggleRow(.crashCapture)
                    divider
                    toggleRow(.background)
                }

                SealAppOperationCard {
                    summary("数据隔离", value: presentation?.isolationTitle ?? "—")
                    divider
                    summary("系统权限", value: presentation?.permissionsTitle ?? "—")
                }

                if onAction == nil || presentation == nil {
                    Text("运行服务尚未接入，暂不可修改设置。")
                        .font(.footnote)
                        .foregroundStyle(Color.sealTextSecondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else if presentation?.isRunning != false {
                    Text("停止应用运行后才能修改设置。")
                        .font(.footnote)
                        .foregroundStyle(Color.sealTextSecondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(.bottom, 12)
        } footer: {
            Button("完成", action: onBack)
                .sealPrimaryAction(cornerRadius: SealLayout.primaryActionCornerRadius)
                .accessibilityIdentifier("box-runtime-done")
        }
    }

    private var header: some View {
        ZStack {
            Text("运行设置")
                .font(.title3.weight(.bold))
                .foregroundStyle(.primary)
                .accessibilityAddTraits(.isHeader)
            HStack {
                Button("返回", action: onBack)
                    .font(.subheadline)
                    .foregroundStyle(Color.sealAccent)
                    .frame(minHeight: 44)
                    .accessibilityIdentifier("box-runtime-back")
                Spacer()
            }
        }
    }

    private var divider: some View { Divider().padding(.leading, 14) }

    private func summary(_ title: String, value: String) -> some View {
        SealAppOperationSummaryRow(
            title: title, value: value, reservesDisclosureSpace: true,
            allowsTextSelection: false
        )
    }

    @ViewBuilder
    private func choiceRow(_ field: BoxRuntimeChoiceField) -> some View {
        let choice = presentation?.choices[field]
        let options = choice?.options ?? []
        let canEdit = onAction != nil && options.contains {
            presentation?.permits(.choose(field, $0.id)) == true
        }
        if canEdit, let choice {
            Menu {
                Picker(field.rawValue, selection: Binding<String?>(
                    get: { choice.currentID },
                    set: { id in
                        if let id, id != choice.currentID { dispatch(.choose(field, id)) }
                    }
                )) {
                    if choice.currentTitle == nil { Text("—").tag(String?.none) }
                    ForEach(options) { option in
                        Text(option.title).tag(Optional(option.id))
                    }
                }
            } label: {
                SealAppOperationSummaryRow(
                    title: field.rawValue, value: choice.currentTitle ?? "—",
                    showsDisclosure: true, reservesDisclosureSpace: true,
                    allowsTextSelection: false
                )
            }
            .tint(.primary)
            .accessibilityIdentifier("box-runtime-choice-" + field.rawValue)
        } else {
            summary(field.rawValue, value: choice?.currentTitle ?? "—")
                .accessibilityIdentifier("box-runtime-choice-" + field.rawValue)
        }
    }

    @ViewBuilder
    private func toggleRow(_ field: BoxRuntimeToggleField) -> some View {
        if let value = presentation?.toggles[field] {
            Toggle(isOn: Binding(
                get: { value },
                set: { newValue in
                    if newValue != value { dispatch(.toggle(field, newValue)) }
                }
            )) {
                Text(field.rawValue)
                    .font(.system(size: 14, weight: .regular))
                    .foregroundStyle(.primary)
            }
            .tint(.sealAccent)
            .disabled(onAction == nil || presentation?.permits(.toggle(field, !value)) != true)
            .frame(minHeight: 42)
            .padding(.trailing, 12)
            .accessibilityIdentifier("box-runtime-toggle-" + field.rawValue)
        } else {
            summary(field.rawValue, value: "—")
                .accessibilityIdentifier("box-runtime-toggle-" + field.rawValue)
        }
    }

    private func dispatch(_ action: BoxRuntimeSettingsAction) {
        guard presentation?.permits(action) == true else { return }
        onAction?(action)
    }
}

#if DEBUG
#Preview("Box · 运行设置") {
    Text("Box")
        .sheet(isPresented: .constant(true)) {
            BoxRuntimeSettingsDrawer(
                presentation: .init(
                    choices: [
                        .mode: .init(currentID: "process", options: [
                            .init(id: "process", title: "独立进程"),
                            .init(id: "auto", title: "自动")
                        ]),
                        .renderer: .init(currentID: "native", options: [
                            .init(id: "native", title: "原生")
                        ]),
                        .architecture: .init(currentID: "auto", options: [
                            .init(id: "auto", title: "自动")
                        ])
                    ],
                    toggles: [.jit: true, .diagnostics: false, .crashCapture: true, .background: true],
                    editableChoices: [.mode, .renderer, .architecture],
                    editableToggles: Set(BoxRuntimeToggleField.allCases),
                    isolationTitle: "当前容器", permissionsTitle: "系统默认", isRunning: false
                ),
                onBack: {},
                onAction: { _ in }
            )
            .sealFixedDrawerHeight(.standard)
        }
}
#endif
