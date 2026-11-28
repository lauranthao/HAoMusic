import SwiftUI
import UniformTypeIdentifiers

/// Settings → 音源: the built-in providers with enable toggles, and the
/// user-imported custom sources. Opening this page is where a user first
/// sees which sources the app has — built-ins listed, customs ready to import.
struct AudioSourcesPage: View {
    @StateObject private var customSources = CustomSourceStore.shared
    @StateObject private var presentation = CustomSourcesPresentation()
    @State private var editMode: EditMode = .inactive

    var body: some View {
        Form {
            Section("平台音源") {
                // Read-only: built-in sources are always on
                // ("音源全部常开，不再让用户关闭"), so this list only shows
                // what the app has — no toggle, no delete.
                ForEach(AudioSourceID.builtinDefaults, id: \.self) { source in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(source.displayName)
                        if source == .pyncmd || source == .parser {
                            Text(source == .pyncmd ? "镜像音源" : "解析音源")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                Text("内置音源始终开启；需要更多音源时，在下面导入自定义音源。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            CustomSourcesSection(store: customSources, presentation: presentation)
        }
        .navigationTitle("音源")
        .environment(\.editMode, $editMode)
        .toolbar {
            #if os(iOS)
            ToolbarItem(placement: .topBarTrailing) {
                Button(editMode == .active ? "完成" : "排序") {
                    editMode = editMode == .active ? .inactive : .active
                }
                .disabled(customSources.sources.count < 2)
            }
            #endif
        }
        .task {
            await customSources.loadEnabled()
        }
        .fileImporter(
            isPresented: $presentation.isImportingFile,
            allowedContentTypes: [.sourceCode, .plainText],
            allowsMultipleSelection: false
        ) { result in
            Task {
                do {
                    guard let url = try result.get().first else { return }
                    guard url.startAccessingSecurityScopedResource() else { return }
                    defer { url.stopAccessingSecurityScopedResource() }
                    let data = try Data(contentsOf: url)
                    let source = try await customSources.importScript(data, fileName: url.lastPathComponent)
                    ToastCenter.shared.show("已导入 \(source.name)")
                } catch {
                    presentation.importError = error.localizedDescription
                }
            }
        }
        .sheet(isPresented: $presentation.showsLinkSheet) {
            NavigationStack {
                Form {
                    TextField("https://…", text: $presentation.linkText)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Text("粘贴音源脚本的直链地址，导入后会按脚本名保存。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .navigationTitle("导入链接")
                #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
                #endif
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("取消") { presentation.showsLinkSheet = false }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("导入") {
                            let link = presentation.linkText
                            presentation.showsLinkSheet = false
                            Task {
                                do {
                                    let source = try await customSources.importOnline(link)
                                    ToastCenter.shared.show("已导入 \(source.name)")
                                } catch {
                                    presentation.importError = error.localizedDescription
                                }
                            }
                        }
                        .disabled(presentation.linkText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }
            #if os(iOS)
            .presentationDetents([.medium])
            #endif
        }
        .alert(
            "导入失败",
            isPresented: Binding(
                get: { presentation.importError != nil },
                set: { if !$0 { presentation.importError = nil } }
            )
        ) {
            Button("好", role: .cancel) {}
        } message: {
            Text(presentation.importError ?? "")
        }
        .alert(
            "删除音源",
            isPresented: Binding(
                get: { presentation.pendingDeletion != nil },
                set: { if !$0 { presentation.pendingDeletion = nil } }
            )
        ) {
            Button("删除", role: .destructive) {
                if let source = presentation.pendingDeletion {
                    customSources.remove(source.id)
                }
                presentation.pendingDeletion = nil
            }
            Button("取消", role: .cancel) {
                presentation.pendingDeletion = nil
            }
        } message: {
            if let source = presentation.pendingDeletion {
                Text("将删除「\(source.name)」及其脚本，此操作无法撤销。")
            }
        }
    }
}
