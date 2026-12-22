import AppKit
import SwiftUI
import UniformTypeIdentifiers

@main
struct PrintBridgeApp: App {
    @NSApplicationDelegateAdaptor(DesktopDelegate.self) private var delegate

    var body: some Scene {
        Window("Print Bridge", id: "preview") {
            StudioView(session: delegate.session)
                .frame(minWidth: 950, minHeight: 600)
                .environment(\.locale, Locale(identifier: "zh_CN"))
        }
        .defaultSize(width: 1190, height: 780)
        .windowResizability(.contentMinSize)
        .windowToolbarStyle(.unified)
        .commands { StudioCommands(session: delegate.session) }
    }
}

@MainActor
final class DesktopDelegate: NSObject, NSApplicationDelegate {
    let session: PrintSession

    override init() {
        do {
            session = try PrintSession(workspace: makePrivateFolder(in: FileManager.default.temporaryDirectory,
                                                                    prefix: "PrintBridge-"))
        } catch {
            NSAlert(error: error).runModal()
            exit(1)
        }
        super.init()
        session.reloadConfiguration()
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        session.openFromFinder(urls)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if session.locked {
            NSSound.beep()
            return .terminateCancel
        }
        return .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) {
        session.shutdown()
    }
}

@MainActor
extension PrintSession {
    func reloadConfiguration() {
        guard !locked else { return }
        let store = SettingsStore.application
        do {
            configure(NativePrintEngine(store: store, settings: try store.load(), workspace: workspace,
                                        preferredPrinter: profile?.settingsID))
        } catch {
            configurationFailed((error as? PrintError)?.message ?? "无法读取本机设置，请检查访问权限。")
        }
    }

    func showSettings() {
        guard acceptingFiles else { return }
        do {
            editingSettings = try SettingsStore.application.load()
        } catch {
            alert = (error as? PrintError)?.message ?? "无法打开本机设置，请检查访问权限。"
        }
    }

    func saveSettings(_ preferences: Preferences, passwords: [UUID: String]) throws {
        guard let original = editingSettings else { return }
        let store = SettingsStore.application
        let settings = try store.save(preferences, replacing: original, passwords: passwords)
        let keep = original.preferences.defaultID == preferences.defaultID ? profile?.settingsID : nil
        editingSettings = nil
        configure(NativePrintEngine(store: store, settings: settings, workspace: workspace, preferredPrinter: keep))
    }

    func openFiles() {
        guard !locked else { return }
        let panel = NSOpenPanel()
        panel.title = "添加打印文件"
        panel.prompt = "添加"
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.pdf, .png, .jpeg, .folder]
        if panel.runModal() == .OK { add(panel.urls) }
    }

    func exportPDF() {
        guard canExport else { return }
        let panel = NSSavePanel()
        panel.title = "导出选中页面"
        panel.prompt = "导出"
        panel.allowedContentTypes = [.pdf]
        let base = documents.count == 1 ? documents[0].url.deletingPathExtension().lastPathComponent : "合并文档"
        panel.nameFieldStringValue = base + "-打印版.pdf"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        export(to: url) { NSWorkspace.shared.activateFileViewerSelecting([url]) }
    }
}

struct StudioCommands: Commands {
    @ObservedObject var session: PrintSession

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("添加文件或文件夹…") { session.openFiles() }
                .keyboardShortcut("o")
                .disabled(session.locked)
            Button("重新生成预览") { session.invalidateLayout() }
                .keyboardShortcut("r")
                .disabled(session.locked || session.documents.isEmpty)
        }
        CommandGroup(replacing: .saveItem) {
            Button("导出 PDF…") { session.exportPDF() }
                .keyboardShortcut("s")
                .disabled(!session.canExport)
        }
        CommandGroup(replacing: .printItem) {
            Button("打印选中页面…") { session.reviewSelection() }
                .keyboardShortcut("p")
                .disabled(!session.canPrint)
        }
        CommandGroup(replacing: .appSettings) {
            Button("设置…") { session.showSettings() }
                .keyboardShortcut(",")
                .disabled(!session.acceptingFiles)
            Button("重新载入设置") { session.reloadConfiguration() }
                .disabled(!session.acceptingFiles)
        }
        CommandMenu("预览") {
            Button("上一页") { session.navigate(to: session.navigationIndex - 1) }
                .keyboardShortcut(.leftArrow, modifiers: .command)
                .disabled(session.navigationIndex == 0)
            Button("下一页") { session.navigate(to: session.navigationIndex + 1) }
                .keyboardShortcut(.rightArrow, modifiers: .command)
                .disabled(session.navigationIndex + 1 >= session.navigationCount)
            Divider()
            Button("适合整页") { session.zoom = .fit }.keyboardShortcut("0")
            Button("适合宽度") { session.zoom = .width }.keyboardShortcut("1")
            Toggle("显示页边距", isOn: $session.marginGuides)
            Toggle("显示页面列表", isOn: $session.sidebar)
                .keyboardShortcut("s", modifiers: [.command, .control])
        }
    }
}
