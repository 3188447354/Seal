import SwiftUI
import UniformTypeIdentifiers

struct JITScriptManager: View {
    let appName: String
    let bundleID: String
    @Binding var selection: JITScriptLibrary.Choice

    @Environment(\.dismiss) private var dismiss
    @State private var names: [String] = []
    @State private var importing = false
    @State private var pendingUse: String?
    @State private var pendingDelete: String?
    @State private var errorMessage: String?
    @State private var editor: Draft?
    @State private var busy = false

    private let library = JITScriptLibrary.shared

    private struct Draft {
        var name: String
        var source: String
        var isNew: Bool
        var builtin = false
    }

    var body: some View {
        SealDrawer(title: editor == nil ? "管理脚本" : editor?.isNew == true ? "新建脚本" : editor?.name,
                   closeTitle: editor == nil || editor?.builtin == true ? "完成" : "取消",
                   showsFooter: editor?.builtin == false, scrollsContent: editor == nil,
                   onClose: {
                       if editor != nil { editor = nil } else { dismiss() }
                   }, heightTier: editor == nil ? .standard : .expanded) {
            if let draft = Binding($editor) {
                VStack(alignment: .leading, spacing: 10) {
                    if draft.wrappedValue.isNew {
                        TextField("脚本名称", text: draft.name)
                            .textInputAutocapitalization(.never).autocorrectionDisabled().textFieldStyle(.roundedBorder)
                    }
                    if draft.wrappedValue.builtin {
                        ScrollView {
                            Text(draft.wrappedValue.source).textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }.font(.system(.footnote, design: .monospaced))
                    } else {
                        TextEditor(text: draft.source)
                            .font(.system(.footnote, design: .monospaced))
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 14) {
                    Text("为「\(appName)」选择脚本，下次点闪电时使用。")
                        .font(.footnote).foregroundStyle(.secondary)
                    VStack(spacing: 0) {
                        row("自动选择", selected: selection == .automatic) { choose(.automatic) }
                        ForEach(JITScriptLibrary.builtins, id: \.self) { resource in
                            Divider()
                            HStack {
                                row(JITScriptLibrary.title(resource), selected: selection == .bundled(resource)) {
                                    choose(.bundled(resource))
                                }
                                Button { inspectBuiltin(resource) } label: {
                                    Image(systemName: "info.circle").frame(width: 44, height: 44)
                                }.accessibilityLabel("查看\(JITScriptLibrary.title(resource))")
                            }
                        }
                    }.padding(.horizontal, 14).background(.background, in: RoundedRectangle(cornerRadius: 16))
                    HStack {
                        Text("自定义脚本").font(.headline)
                        Spacer()
                        Button("新建") { editor = Draft(name: "", source: "", isNew: true) }
                            .foregroundStyle(Color.sealAccent)
                        Button("导入") { importing = true }.foregroundStyle(Color.sealAccent).padding(.leading, 10)
                    }
                    if !names.isEmpty {
                        VStack(spacing: 0) {
                            ForEach(names, id: \.self) { name in
                                if name != names.first { Divider() }
                                HStack {
                                    row(name, selected: selection.name == name) { pendingUse = name }
                                    Menu {
                                        Button("编辑") { edit(name) }
                                        if let file = try? library.url(for: name) { ShareLink(item: file) }
                                        Button("删除", role: .destructive) { pendingDelete = name }
                                    } label: {
                                        Image(systemName: "ellipsis").frame(width: 44, height: 44)
                                    }.accessibilityLabel("管理\(name)")
                                }
                            }
                        }.padding(.horizontal, 14).background(.background, in: RoundedRectangle(cornerRadius: 16))
                    }
                    Text("仅导入可信来源的 .js 文件。编辑或删除脚本后，使用它的应用将恢复自动选择。")
                        .font(.footnote).foregroundStyle(.secondary)
                }.buttonStyle(.plain).tint(.sealAccent)
            }
        } footer: {
            if let draft = editor, !draft.builtin {
                Button("保存") { save(draft) }.sealPrimaryAction(cornerRadius: 14)
            }
        }
        .disabled(busy)
        .overlay { if busy { ProgressView() } }
        .task { reload() }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.javaScript]) { result in
            do {
                let file = try result.get()
                perform({ try JITScriptLibrary.shared.importFile(file) }) { _ in reload() }
            } catch where (error as NSError).code == NSUserCancelledError { }
            catch { errorMessage = error.localizedDescription }
        }
        .alert("使用自定义脚本？", isPresented: present($pendingUse), presenting: pendingUse) { name in
            Button("使用") {
                perform({ try JITScriptLibrary.shared.selection(name) }) { choose($0) }
            }
            Button("取消", role: .cancel) {}
        } message: { name in
            Text("「\(name)」将用于调试「\(appName)」。请确认你信任这个脚本。")
        }
        .alert("删除脚本？", isPresented: present($pendingDelete), presenting: pendingDelete) { name in
            Button("删除", role: .destructive) {
                do { try library.delete(name); reload() }
                catch { errorMessage = error.localizedDescription }
            }
            Button("取消", role: .cancel) {}
        } message: { name in Text(name) }
        .alert("无法使用脚本", isPresented: present($errorMessage), presenting: errorMessage) { _ in
            Button("知道了", role: .cancel) {}
        } message: { Text($0) }
    }

    private func row(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Text(title).foregroundStyle(.primary).lineLimit(2)
                Spacer()
                if selected { Image(systemName: "checkmark").foregroundStyle(Color.sealAccent) }
            }.frame(minHeight: 46).contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func present(_ value: Binding<String?>) -> Binding<Bool> {
        Binding(get: { value.wrappedValue != nil }, set: { if !$0 { value.wrappedValue = nil } })
    }

    private func choose(_ choice: JITScriptLibrary.Choice) {
        JITScriptLibrary.assign(choice, to: bundleID)
        selection = choice
        dismiss()
    }

    private func reload() {
        do { names = try library.scripts() } catch { errorMessage = error.localizedDescription }
        selection = JITScriptLibrary.assignment(for: bundleID)
    }

    private func perform<T: Sendable>(_ work: @Sendable @escaping () throws -> T,
                                      completion: @escaping @MainActor (T) -> Void) {
        guard !busy else { return }
        busy = true
        Task {
            defer { busy = false }
            do { completion(try await Task.detached(priority: .userInitiated, operation: work).value) }
            catch { errorMessage = error.localizedDescription }
        }
    }

    private func edit(_ name: String) {
        perform({ try JITScriptLibrary.read(JITScriptLibrary.shared.url(for: name)) }) {
            editor = Draft(name: name, source: $0, isNew: false)
        }
    }

    private func inspectBuiltin(_ resource: String) {
        guard let url = Bundle.main.url(forResource: resource, withExtension: "js", subdirectory: "StikDebugScripts")
        else { errorMessage = "找不到内置脚本。"; return }
        perform({ try String(contentsOf: url, encoding: .utf8) }) {
            editor = Draft(name: resource + ".js", source: $0, isNew: false, builtin: true)
        }
    }

    private func save(_ draft: Draft) {
        var name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !name.lowercased().hasSuffix(".js") { name += ".js" }
        let filename = name
        let source = draft.source
        let replacing = !draft.isNew
        perform({ try JITScriptLibrary.shared.save(source, named: filename, replacing: replacing) }) {
            editor = nil
            reload()
        }
    }
}
