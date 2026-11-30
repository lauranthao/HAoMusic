import SwiftUI
import UniformTypeIdentifiers

/// Settings → 音源: only the user-imported custom sources. The app ships
/// no built-in source — a song the platform will not play can only be
/// unlocked by an imported script, and with none imported it stays unplayable.
struct AudioSourcesPage: View {
    @StateObject private var customSources = CustomSourceStore.shared
    @StateObject private var presentation = CustomSourcesPresentation()
    @StateObject private var filePicker = FilePicker()
    @State private var editMode: EditMode = .inactive

    var body: some View {
        Form {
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
        // The picker host sits on the page root, not on the section: the
        // section re-renders on every settings change, and a host inside
        // it would be dismissed by that re-render. The page itself is a
        // pushed NavigationLink destination with a stable Form.
        .filePickerHost(filePicker)
        .onChange(of: presentation.isImportingFile) { isImporting in
            guard isImporting else { return }
            presentation.isImportingFile = false
            startFileImport()
        }
        .sheet(isPresented: $presentation.showsLinkSheet) {
            NavigationStack {
                Form {
                    TextField("https://…", text: $presentation.linkText)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Text("粘贴音源脚本的直链地址，导入后会按脚本名保存。")
                        .font(Theme.Typography.caption)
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

    /// Opens the system picker for one or more script files. `.item` lets
    /// any file be picked regardless of extension; whether the content is
    /// a valid script is still decided by `importScript`. Picked files are
    /// copied into the app first (`asCopy: true`), so they stay readable
    /// after the picker goes away.
    private func startFileImport() {
        guard !presentation.isImportingFiles else {
            ToastCenter.shared.show(String(localized: "正在导入音源，请稍候"))
            return
        }
        filePicker.present(
            contentTypes: [.item, .data, .javaScript, .plainText],
            asCopy: true,
            allowsMultipleSelection: true
        ) { result in
            Task {
                presentation.isImportingFiles = true
                defer { presentation.isImportingFiles = false }
                switch result {
                case .failure(let error):
                    // A cancelled pick never reaches here; anything else
                    // is a real picker failure worth showing.
                    presentation.importError = error.localizedDescription
                case .success(let urls):
                    await importPickedScripts(urls)
                }
            }
        }
    }

    /// Imports each picked file in turn and reports the outcome per file,
    /// so one bad file does not hide the files that imported fine.
    private func importPickedScripts(_ urls: [URL]) async {
        guard !urls.isEmpty else { return }
        var importedNames: [String] = []
        var failures: [String] = []
        for url in urls {
            do {
                let source = try await importOneScript(from: url)
                importedNames.append(source.name)
            } catch {
                failures.append("\(url.lastPathComponent)：\(error.localizedDescription)")
            }
        }
        if failures.isEmpty {
            if importedNames.count == 1 {
                ToastCenter.shared.show("已导入 \(importedNames[0])")
            } else {
                ToastCenter.shared.show("已导入 \(importedNames.count) 个音源")
            }
        } else {
            presentation.importError = "已导入 \(importedNames.count) 个音源，\(failures.count) 个失败：\n"
                + failures.joined(separator: "\n")
        }
    }

    /// Reads one picked file into memory and hands it to the store. Each
    /// failure names the step that broke, not just the system error.
    private func importOneScript(from url: URL) async throws -> CustomSource {
        guard url.startAccessingSecurityScopedResource() else {
            throw ScriptFileImportError.accessDenied
        }
        defer { url.stopAccessingSecurityScopedResource() }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw ScriptFileImportError.unreadable(error)
        }
        return try await customSources.importScript(data, fileName: url.lastPathComponent)
    }
}

/// Why one picked script file could not be imported. The file name is
/// added by the caller, so these messages only name the failed step.
enum ScriptFileImportError: LocalizedError {
    case accessDenied
    case unreadable(Error)

    var errorDescription: String? {
        switch self {
        case .accessDenied:
            return String(localized: "无法访问该文件，请重新选择")
        case .unreadable(let error):
            return String(localized: "读取文件失败（\(error.localizedDescription)）")
        }
    }
}
