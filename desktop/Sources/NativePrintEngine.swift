import Foundation

// One in-process engine per settings revision. Preview never constructs a network client.
actor NativePrintEngine: Printing {
    private let store: SettingsStore
    private let settings: SettingsSnapshot
    private let workspace: URL
    private let preferredPrinter: UUID?
    private let createTransport: (RelaySettings) -> RelayTransport
    private let lookup: (HistorySettings, [String]) async throws -> [Receipt.Entry]
    private var lastSubmission: (printer: String, names: Set<String>)?

    init(store: SettingsStore, settings: SettingsSnapshot, workspace: URL, preferredPrinter: UUID? = nil,
         createTransport: @escaping (RelaySettings) -> RelayTransport = { SSHTransport(settings: $0) },
         lookup: @escaping (HistorySettings, [String]) async throws -> [Receipt.Entry] = { settings, names in
             try await JobHistory(settings: settings).query(names)
         }) {
        self.store = store
        self.settings = settings
        self.workspace = workspace
        self.preferredPrinter = preferredPrinter
        self.createTransport = createTransport
        self.lookup = lookup
    }

    func profiles() async throws -> ProfileList {
        let preferences = settings.preferences
        if preferences.printers.isEmpty {
            return ProfileList(defaultID: "本机预览", printers: [
                PrinterProfile(id: "本机预览", queue: "添加打印机…", layout: Layout(), canSend: false)
            ])
        }
        let printers = preferences.printers.map { p in
            let password = settings.passwordState(for: p.id)
            let connected = !p.host.isEmpty && !p.user.isEmpty && !p.directory.isEmpty &&
                !p.queue.isEmpty && password == .saved
            return PrinterProfile(id: p.name, queue: p.queue.isEmpty ? "本机预览" : p.queue,
                                  layout: p.layout, canSend: connected, quality: p.raster.jpegQuality,
                                  settingsID: p.id, invalidPassword: password == .unreadable)
        }
        let initial = preferences.selection(preferring: preferredPrinter)?.name ?? printers[0].id
        return ProfileList(defaultID: initial, printers: printers)
    }

    func render(_ request: RenderRequest) async throws -> [PreviewPage] {
        try store.checkRevision(settings.revision)
        let directory = URL(fileURLWithPath: request.directory)
        guard directory.deletingLastPathComponent().resolvingSymlinksInPath().path == workspace.resolvingSymlinksInPath().path,
              (try directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])).isSymbolicLink == false,
              try FileManager.default.contentsOfDirectory(atPath: request.directory).isEmpty else {
            throw PrintError("请为预览创建独立的工作目录。")
        }
        let options = settings.preferences.printers.isEmpty ? RasterOptions() :
            try settings.selected(request.printer).raster
        return try PageRenderer.render(request, options: options)
    }

    func submit(_ request: Submission) async throws -> Receipt {
        try Task.checkCancellation()
        try store.checkRevision(settings.revision)
        let device = try settings.selected(request.printer)
        let relay = try settings.relay(for: device)
        let sender = PrintRelay(transport: createTransport(relay), settings: relay,
                                raster: device.raster, workspace: workspace)
        var receipt = try sender.send(request)
        lastSubmission = (request.printer, Set(receipt.unresolved))
        if receipt.unresolved.isEmpty { return receipt }
        guard !device.baseURL.isEmpty else {
            receipt.warning = [receipt.warning, "未设置作业核验地址，请在打印机上检查记录。"].compactMap { $0 }.joined(separator: " ")
            return receipt
        }
        for attempt in 0..<6 {
            do {
                let rows = try await recheck(printer: request.printer, names: receipt.unresolved)
                receipt = try receipt.updating(rows)
                if receipt.unresolved.isEmpty { break }
                if attempt < 5 { try await Task.sleep(for: .seconds(2)) }
            } catch {
                receipt.warning = [receipt.warning, "本次核验未完成。请先核对队列，避免重复打印。"].compactMap { $0 }.joined(separator: " ")
                break
            }
        }
        return receipt
    }

    func recheck(printer: String, names: [String]) async throws -> [Receipt.Entry] {
        // A receipt belongs to the original device and history endpoint, even if
        // another window has saved new defaults. New submissions still require
        // the live settings revision. History queries are limited to this batch.
        guard let last = lastSubmission, printer == last.printer, !names.isEmpty,
              Set(names).count == names.count, Set(names).isSubset(of: last.names)
        else { throw PrintError("只能核验本次已尝试提交的作业。") }
        let device = try settings.selected(printer)
        guard !device.baseURL.isEmpty, !device.user.isEmpty else { throw PrintError("尚未设置核验地址和用户。") }
        return try await lookup(HistorySettings(baseURL: device.baseURL, historyPath: device.historyPath,
                                                user: device.user), names)
    }
}
