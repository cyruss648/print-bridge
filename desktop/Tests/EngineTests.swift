import CoreGraphics
import Foundation
import ImageIO

// Only injected in-memory relay and history clients are used in this test.
private final class TestRelay: RelayTransport {
    var connected = 0
    var uploaded: [(name: String, bytes: Data)] = []
    var commands: [String] = []
    var removed: Set<String> = []
    var failUpload: Int?
    var failCommand: Int?
    var failBeforeStart = false
    var willAcknowledge = 0

    func connect() throws { connected += 1 }
    func prepareDirectory() throws {}
    func close() {}
    func remove(name: String) throws { removed.insert(name) }
    func upload(file: URL, name: String) throws {
        if uploaded.count == failUpload { throw PrintError("Interrupted") }
        uploaded.append((name, try Data(contentsOf: file)))
    }

    func execute(_ command: String) throws -> CommandReply {
        if failBeforeStart { throw PrintError("Failed to open the channel") }
        commands.append(command)
        guard command.count <= 8000, let encoded = command.split(separator: " ").last,
              let bytes = Data(base64Encoded: String(encoded)), let code = String(data: bytes, encoding: .utf16LittleEndian)
        else { throw PrintError("Invalid command") }
        let fronts = uploaded.map(\.name).filter { code.contains("Name='\($0)'") }
        let interrupted = failCommand == commands.count
        let received = fronts.prefix(interrupted ? willAcknowledge : fronts.count)
        let text = received.map { "SUBMITTED \($0)\r\n" }.joined() + (interrupted ? "" : "ALL_SUBMITTED\r\n")
        return CommandReply(output: text, succeeded: !interrupted, terminated: !interrupted)
    }
}

@main
struct EngineTests {
    static func check(_ ok: Bool, _ message: String) throws {
        if !ok { throw PrintError(message) }
    }

    static func main() async {
        do {
            try await run()
            print("EngineTests passed")
        } catch {
            FileHandle.standardError.write(Data("EngineTests failed: \(error.localizedDescription)\n".utf8))
            exit(EXIT_FAILURE)
        }
    }

    static func run() async throws {
        let root = try makePrivateFolder(in: URL(fileURLWithPath: ProcessInfo.processInfo.environment["TMPDIR"]!),
                                         prefix: "engine-")
        defer { try? FileManager.default.removeItem(at: root) }
        try await testSelectionAndDamagedPassword(root)
        let store = SettingsStore(url: root.appendingPathComponent("config.json"))
        let input = root.appendingPathComponent("横向与纵向 合并.pdf")
        try makeFixture(input)
        var printer = PrinterSettings(name: "offline", queue: "Local preview", host: "relay.invalid", user: "sample",
                                      directory: #"C:\TEMP"#, baseURL: "http://history.invalid")
        printer.raster = RasterOptions(dpi: 96, canvasWidth: 420, canvasHeight: 594)
        let prefs = Preferences(printers: [printer], defaultID: printer.id)
        let settings = try store.save(prefs, replacing: store.load(), passwords: [printer.id: UUID().uuidString])
        let relay = TestRelay()
        let engine = NativePrintEngine(store: store, settings: settings, workspace: root,
                                     createTransport: { _ in relay }, lookup: { _, names in
            names.map { Receipt.Entry(name: $0, jobID: "1", status: "打印完成", matched: true) }
        })
        let profiles = try await engine.profiles()
        try check(profiles.defaultID == "offline" && profiles.printers.first?.queue == "Local preview",
                  "Wrong queue or default selection")
        func request(_ layout: Layout, color: String = "auto") throws -> RenderRequest {
            let output = try makePrivateFolder(in: root, prefix: "pages-")
            return RenderRequest(printer: "offline", input: input.path, directory: output.path, layout: layout, color: color)
        }

        var layout = profiles.printers[0].layout
        let pages = try await engine.render(request(layout))
        try check(pages.map(\.landscape) == [true, false], "Mixed A4 page orientation")
        guard let area = pages.first?.area else { throw PrintError("No layout guidance") }
        try check(abs(area.x * 594 - 20) < 0.001 && abs(area.width * 594 - 554) < 0.001 &&
                  abs(area.y * 420 - 20) < 0.001 && abs(area.height * 420 - 380) < 0.001, "Layout guide mismatch")
        let export = root.appendingPathComponent("output.pdf")
        try PDFExport.write(pages: pages.map { ($0.url, $0.landscape) }, to: export)
        guard let document = CGPDFDocument(export as CFURL), document.numberOfPages == 2 else {
            throw PrintError("Missing export")
        }
        for (i, page) in pages.enumerated() {
            guard let rect = document.page(at: i + 1)?.getBoxRect(.mediaBox) else {
                throw PrintError("Unreadable exported page")
            }
            try check((rect.width > rect.height) == page.landscape, "Export orientation mismatch")
        }
        layout.orientation = "portrait"
        layout.marginMM = 16
        let gray = try await engine.render(request(layout, color: "gray"))
        try check(gray.count == 2 && !gray.contains(where: \.landscape), "Forced orientation")
        for p in gray {
            guard let src = CGImageSourceCreateWithURL(p.url as CFURL, nil),
                  let image = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
                throw PrintError("Unreadable grayscale page")
            }
            try check(image.colorSpace?.model == .monochrome && image.width == 420 && image.height == 594,
                      "Expected grayscale portrait raster")
        }

        try check(relay.connected == 0, "preview or export opened a relay connection")
        let request = Submission(printer: "offline", directory: root.path, pages: gray, copies: 3, duplex: "long", color: "gray")
        try FileManager.default.removeItem(at: input)
        let receipt = try await engine.submit(request)
        try check(receipt.confirmed && receipt.submitted == 1 && relay.uploaded.count == 2 &&
                  relay.commands.count == 1 && relay.removed.count == 2, "duplex job receipt or cleanup mismatch")
        for (index, item) in relay.uploaded.enumerated() {
            let expected = try Data(contentsOf: gray[index].url)
            try check(item.bytes == expected, "submitted pages differ from the confirmed preview")
        }
        do {
            _ = try await engine.recheck(printer: "offline", names: ["wrong-batch"])
            fatalError("queried an unrelated job")
        } catch is PrintError {}

        let connection = try settings.relay(for: printer)
        func sender(_ mock: TestRelay) -> PrintRelay {
            PrintRelay(transport: mock, settings: connection, raster: printer.raster, workspace: root)
        }
        let failed = TestRelay()
        failed.failUpload = 1
        do {
            _ = try sender(failed).send(request)
            fatalError("upload failure accepted")
        } catch is PrintError {}
        try check(failed.commands.isEmpty && failed.removed.count == 1, "printed after failed upload")
        let unopened = TestRelay()
        unopened.failBeforeStart = true
        let unsent = try sender(unopened).send(request)
        try check(unsent.results.allSatisfy { $0.state == "not_sent" } && unopened.removed.count == 2,
                  "classified an unopened channel as a job with unknown status")
        var many = [PreviewPage]()
        for number in 0..<60 {
            let dir = try makePrivateFolder(in: root, prefix: "pages-")
            let page = pages[number % 2]
            let url = dir.appendingPathComponent(page.url.lastPathComponent)
            try FileManager.default.copyItem(at: page.url, to: url)
            many.append(PreviewPage(path: url.path, landscape: page.landscape))
        }
        let multi = Submission(printer: "offline", directory: root.path, pages: many, copies: 1, duplex: "simplex", color: "auto")
        let partial = TestRelay()
        partial.failCommand = 2
        partial.willAcknowledge = 1
        let outcome = try sender(partial).send(multi)
        try check(partial.commands.count == 2 && outcome.submitted > 1 && !outcome.confirmed &&
                  outcome.results.count == 60 && outcome.results.last?.state == "not_sent" &&
                  outcome.results.contains(where: { $0.state == "unknown" }) && outcome.cleanupFailed == true,
                  "missing partial submission states")
        for row in outcome.results {
            try check(partial.removed.contains(row.name) == (row.state != "unknown"), "wrong cleanup after interruption")
        }
        // Simulate an acknowledged sheet followed by a failed history request.
        let checkRelay = TestRelay()
        var historyCalls = 0
        let original = NativePrintEngine(store: store, settings: settings, workspace: root,
                                         createTransport: { _ in checkRelay }, lookup: { history, names in
            historyCalls += 1
            try check(history.baseURL == "http://history.invalid" && history.user == "sample",
                      "A receipt was redirected to a different printer")
            if historyCalls == 1 { throw PrintError("History temporarily offline") }
            return names.map { Receipt.Entry(name: $0, jobID: "2", status: "打印完成", matched: true) }
        })
        let pending = try await original.submit(request)
        try check(!pending.confirmed && pending.unresolved.count == 1 && historyCalls == 1, "Missing pending receipt")

        let corrupted = TestRelay()
        try Data(contentsOf: gray[1].url).write(to: gray[0].url)
        do {
            _ = try sender(corrupted).send(request)
            fatalError("accepted a modified page")
        } catch is PrintError {}
        try check(corrupted.connected == 0, "connected before checking all files")
        printer.queue = "Other preview"
        printer.baseURL = "https://replacement.invalid"
        let replacement = Preferences(printers: [printer], defaultID: printer.id)
        try store.save(replacement, replacing: settings, passwords: [:])
        do {
            _ = try await engine.submit(multi)
            fatalError("stale printer accepted after a configuration change")
        } catch let error as PrintError where error.message.contains("设置已更改") {}
        try check(relay.connected == 1, "changed printer caused a new connection")
        let checked = try await original.recheck(printer: "offline", names: pending.unresolved)
        let finalReceipt = try pending.updating(checked)
        try check(finalReceipt.confirmed && historyCalls == 2 && checkRelay.commands.count == 1 &&
                  checkRelay.connected == 1, "Could not verify the original receipt without resubmitting")
        let files = try FileManager.default.contentsOfDirectory(atPath: root.path)
        try check(!files.contains(where: { $0.hasPrefix("send-") }), "Temporary snapshots retained")
    }

    static func testSelectionAndDamagedPassword(_ root: URL) async throws {
        let store = SettingsStore(url: root.appendingPathComponent("multiple.json"))
        let first = PrinterSettings(name: "Default", queue: "Main", host: "first.invalid", user: "first", directory: "C:\\Pages")
        var second = PrinterSettings(name: "Second", queue: "Other", host: "second.invalid", user: "second", directory: "D:\\Pages")
        var prefs = Preferences(printers: [first, second], defaultID: first.id)
        let saved = try store.save(prefs, replacing: store.load(), passwords: [
            first.id: UUID().uuidString, second.id: UUID().uuidString
        ])
        second.name = "Renamed"
        prefs.printers[1] = second
        let renamed = try store.save(prefs, replacing: saved, passwords: [:])
        let engine = NativePrintEngine(store: store, settings: renamed, workspace: root, preferredPrinter: second.id)
        let list = try await engine.profiles()
        try check(list.defaultID == second.name && list.printers.last?.settingsID == second.id &&
                  list.printers.allSatisfy(\.canSend), "Editing settings changed the active printer")
        try check(prefs.selection(preferring: nil)?.id == first.id &&
                  prefs.selection(preferring: UUID())?.id == first.id, "Missing default selection fallback")

        var json = try JSONSerialization.jsonObject(with: Data(contentsOf: store.url)) as! [String: Any]
        var values = json["passwords"] as! [String: String]
        // The record is present but no longer belongs to this printer.
        values[second.id.uuidString] = values[first.id.uuidString]
        json["passwords"] = values
        try JSONSerialization.data(withJSONObject: json).write(to: store.url)
        let damaged = try store.load()
        let relay = TestRelay()
        let disabled = NativePrintEngine(store: store, settings: damaged, workspace: root,
                                         preferredPrinter: second.id, createTransport: { _ in relay })
        let profiles = try await disabled.profiles()
        try check(profiles.printers.first?.canSend == true && profiles.printers.last?.canSend == false &&
                  profiles.printers.last?.invalidPassword == true, "Corrupt record affected another printer or allowed sending")
        do {
            _ = try await disabled.submit(Submission(printer: second.name, directory: root.path, pages: [],
                                                     copies: 1, duplex: "simplex", color: "auto"))
            fatalError("Submitted a damaged profile")
        } catch let error as PrintError where error.message.contains("密码") {}
        try check(relay.connected == 0, "Tried a connection with an unreadable password")
        let repaired = try store.save(prefs, replacing: damaged, passwords: [second.id: UUID().uuidString])
        try check(repaired.passwordState(for: first.id) == .saved &&
                  repaired.passwordState(for: second.id) == .saved, "Repairing a single password failed")
    }

    static func makeFixture(_ url: URL) throws {
        var bounds = CGRect(x: 0, y: 0, width: 420, height: 594)
        guard let pdf = CGContext(url as CFURL, mediaBox: &bounds, nil) else { throw PrintError("Cannot create PDF") }
        for box in [CGRect(x: 32, y: 290, width: 350, height: 142), CGRect(x: 50, y: 32, width: 201, height: 501)] {
            pdf.beginPDFPage(nil)
            pdf.setFillColor(red: 0.8, green: 0.1, blue: 0.2, alpha: 1)
            pdf.fill(box)
            pdf.endPDFPage()
        }
        pdf.closePDF()
    }
}
