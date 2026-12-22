import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

@MainActor
private final class FakePrinter: Printing {
    enum Response { case success, failure, pause }
    var next = Response.success
    var pageCounts: [String: Int] = [:]
    private(set) var renders: [RenderRequest] = []
    private(set) var submissions: [Submission] = []
    private(set) var queries: [[String]] = []
    private var pending: CheckedContinuation<Void, Never>?
    var paused: Bool { pending != nil }
    private(set) var sawCancellation = false

    func resume() {
        pending?.resume()
        pending = nil
    }

    private func respond() async throws {
        let response = next
        next = .success
        switch response {
        case .success: return
        case .failure: throw PrintError("Simulated failure")
        case .pause:
            // A slow backend can still return a successful result after cancellation.
            await withCheckedContinuation { pending = $0 }
            sawCancellation = Task.isCancelled
        }
    }

    func profiles() async throws -> ProfileList {
        try await respond()
        let layout = Layout(marginMM: 7)
        return ProfileList(defaultID: "test", printers: [
            PrinterProfile(id: "other", queue: "A", layout: Layout()),
            PrinterProfile(id: "test", queue: "B", layout: layout)
        ])
    }

    func render(_ request: RenderRequest) async throws -> [PreviewPage] {
        renders.append(request)
        let folder = URL(fileURLWithPath: request.directory)
        let count = pageCounts[request.input] ?? 2
        let pages = try (0..<count).map { index in
            let url = folder.appendingPathComponent("\(index + 1).jpg")
            let wide = request.layout.orientation == "landscape"
            guard let image = CGContext(data: nil, width: wide ? 59 : 42, height: wide ? 42 : 59,
                                        bitsPerComponent: 8, bytesPerRow: 0,
                                        space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0)?.makeImage(),
                  let output = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil)
            else { throw PrintError("Cannot create fixture image") }
            CGImageDestinationAddImage(output, image, nil)
            guard CGImageDestinationFinalize(output) else { throw PrintError("Cannot save fixture image") }
            return PreviewPage(path: url.path, landscape: request.layout.orientation == "landscape")
        }
        try await respond()
        return pages
    }

    func recheck(printer: String, names: [String]) async throws -> [Receipt.Entry] {
        queries.append(names)
        try await respond()
        return names.map { Receipt.Entry(name: $0, jobID: "42", status: "打印完成", matched: true) }
    }

    func submit(_ request: Submission) async throws -> Receipt {
        submissions.append(request)
        try await respond()
        let entry = Receipt.Entry(name: "mock", jobID: "fake-\(submissions.count)", status: "done", matched: true)
        return Receipt(submitted: 1, verified: true, results: [entry], warning: nil)
    }
}

@main
@MainActor
struct SessionTests {
    private let files = FileManager.default
    private let engine = FakePrinter()
    private let session: PrintSession
    private let root: URL

    static func main() async {
        do {
            let files = FileManager.default
            let parent = ProcessInfo.processInfo.environment["TMPDIR"].map { URL(fileURLWithPath: $0) }
                ?? files.temporaryDirectory
            let root = try makePrivateFolder(in: parent, prefix: "session-").resolvingSymlinksInPath()
            defer { try? files.removeItem(at: root) }
            let workspace = try makePrivateFolder(in: root, prefix: "workspace-")
            let tests = SessionTests(session: PrintSession(workspace: workspace), root: root)
            try await tests.run()
            try tests.check(!files.fileExists(atPath: workspace.path), "shutdown left the workspace behind")
            print("SessionTests passed")
        } catch {
            FileHandle.standardError.write(Data("SessionTests failed: \(error.localizedDescription)\n".utf8))
            exit(EXIT_FAILURE)
        }
    }

    private func check(_ condition: Bool, _ message: String, line: Int = #line) throws {
        if !condition { throw PrintError("line \(line) — \(message)") }
    }

    private func waitFor(_ message: String, _ done: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !done() {
            try check(ContinuousClock.now < deadline, "Timed out waiting for \(message)")
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private func run() async throws {
        defer {
            engine.resume()
            session.shutdown()
        }
        try await loadDocuments()
        try await selectionAndExport()
        try await combinedPages()
        let second = session.documents[1].url
        try reorderAndRemove()
        try await renderAndRecover()
        try reviewAndCancel()
        try await submitAndRetry()
        try await checkHistory()
        try await preserveSelection(adding: second)

        session.clear()
        try check(session.documents.isEmpty && session.focusedPage == nil && !session.canPrint, "clear documents")
        try check(session.current == 0 && session.mode == .all && session.range.isEmpty, "reset selection")
        try check(try files.contentsOfDirectory(atPath: session.workspace.path).isEmpty, "clear preview folders")
    }

    private func loadDocuments() async throws {
        let folder = try makePrivateFolder(in: root, prefix: "inputs-")
        for name in ["scan10.PDF", "scan2.pdf", ".hidden.pdf", "ignored.txt"] {
            try Data(name.utf8).write(to: folder.appendingPathComponent(name))
        }
        let first = folder.appendingPathComponent("scan2.pdf")
        session.add([folder, first])
        try check(session.documents.map(\.name) == ["scan2.pdf", "scan10.PDF"], "natural order and deduplication")
        try check(session.alert?.contains("ignored.txt") == true && !session.ready, "skipped file and pending load")
        session.alert = nil
        engine.next = .failure
        session.configure(engine)
        try await waitFor("profile error") { session.configError != nil }
        try check(!session.canPrint && engine.renders.isEmpty, "rendered without a profile")
        session.configure(engine)
        try await waitFor("initial previews") { session.ready }
        try check(session.configError == nil && session.printer == "test" && session.layout.marginMM == 7,
                  "default profile after retry")
        session.add([first, first])
        try check(session.ready && session.pageCount == 4 && engine.renders.count == 2, "duplicate re-rendered")
    }

    private func selectionAndExport() async throws {
        session.go(to: 1)
        for (mode, expected) in [(PageMode.all, [0, 1, 2, 3]), (.current, [1]), (.odd, [0, 2]), (.even, [1, 3])] {
            session.mode = mode
            try check(session.chosen == expected && session.canPrint, "selection \(mode)")
        }
        session.mode = .custom
        for range in ["", "0", "5", "3-1", "1,,2"] {
            session.range = range
            try check(session.rangeError != nil && session.selectedPages.isEmpty && !session.canExport && !session.canPrint,
                      "accepted invalid range '\(range)'")
        }
        session.range = "4，1-2,2"
        try check(session.rangeError == nil && session.chosen == [0, 1, 3] && session.canPrint, "valid range")

        let firstID = session.documents[0].id
        let initialPages = Set(session.selectedPages.map(\.id))
        session.move(firstID, by: 1)
        try check(session.range == "2-4" && Set(session.selectedPages.map(\.id)) == initialPages,
                  "custom selection changed after reordering")
        session.move(firstID, by: -1)
        try check(session.range == "1-2,4" && session.chosen == [0, 1, 3], "restored custom selection")

        session.marginText = "105"
        try check(session.invalidMargin && !session.canPrint && !session.canExport, "invalid margin usable")
        session.marginText = "7.0"
        try check(!session.invalidMargin && session.layout.marginMM == 7 && session.canPrint, "valid margin")
        let original = session.documents[0].url
        let contents = try Data(contentsOf: original)
        let alias = root.appendingPathComponent("alias.pdf")
        try files.createSymbolicLink(at: alias, withDestinationURL: original)
        var exports = 0
        for destination in [original, alias] {
            session.export(to: destination) { exports += 1 }
            try check(session.alert != nil && !session.exporting && exports == 0, "allowed overwriting an original")
            try check(try Data(contentsOf: original) == contents, "original changed")
            session.alert = nil
        }
        let output = root.appendingPathComponent("result.pdf")
        session.export(to: output) { exports += 1 }
        try check(session.exporting && session.locked && !session.canPrint, "export lock")
        try await waitFor("PDF export") { !session.exporting }
        try check(exports == 1 && CGPDFDocument(output as CFURL)?.numberOfPages == 3, "export selected pages")
    }

    private func combinedPages() async throws {
        session.mode = .all
        session.go(to: 0)
        session.perSide = 2
        try check(!session.canExport && !session.canPrint, "output enabled before composition")
        try await waitFor("two-up") { session.canExport }
        try check(session.navigationCount == 2 && session.sides.count == 2 && session.displayPage?.landscape == true,
                  "two-up navigation")
        session.navigate(to: 1)
        try check(session.current == 2 && session.displayPage == session.sides[1], "navigation to second output side")
        session.duplex = "short"
        session.reviewSelection()
        try check(session.review?.sheets.count == 1 && session.review?.indices == [0, 1, 2, 3] &&
                  session.review?.request.pages == session.sides && session.review?.sources.count == 4, "two-up duplex review")
        session.cancelReview()
        let old = session.sides
        session.mode = .custom
        session.range = "1,3-4"
        session.perSide = 4
        try await waitFor("four-up") { session.canPrint }
        try check(session.navigationCount == 1 && session.sides.count == 1 && !session.sides[0].landscape &&
                  !files.fileExists(atPath: old[0].path), "stale composition remained")
        var done = false
        let export = root.appendingPathComponent("n-up.pdf")
        session.export(to: export) { done = true }
        try await waitFor("combined export") { !session.exporting }
        try check(done && CGPDFDocument(export as CFURL)?.numberOfPages == 1, "multi-up export expanded the pages")
        session.perSide = 1
        session.duplex = "simplex"
        session.go(to: 1)
        try check(session.sides.isEmpty && session.outputPages.count == 3 && engine.submissions.isEmpty,
                  "one-up reset or unexpected submit")
    }

    private func reorderAndRemove() throws {
        session.mode = .current
        let focused = session.focusedPage
        let first = session.documents[0].id
        let second = session.documents[1].id
        let discarded = session.documents[1].pages[0].url.deletingLastPathComponent()
        session.move(first, by: 1)
        try check(session.current == 3 && session.focusedPage == focused, "focus after move")
        session.remove(second)
        try check(session.current == 1 && session.focusedPage == focused && session.chosen == [1], "focus after removal")
        try check(!files.fileExists(atPath: discarded.path) && session.ready, "removed document previews")
    }

    private func renderAndRecover() async throws {
        engine.next = .pause
        session.layout.orientation = "portrait"
        try await waitFor("paused render") { engine.paused }
        guard let stale = engine.renders.last, stale.layout.orientation == "portrait" else {
            throw PrintError("Expected an in-flight portrait preview")
        }
        session.layout.orientation = "landscape"
        session.color = "gray"
        try check(session.rendering && !session.canExport && !session.canPrint, "stale previews usable")
        try await waitFor("new layout") { session.ready }
        let latest = session.pages
        try check(latest.allSatisfy(\.landscape) && engine.renders.last?.color == "gray", "latest layout and color")
        engine.resume()
        try await waitFor("cancelled preview cleanup") {
            engine.sawCancellation && !files.fileExists(atPath: stale.directory)
        }
        try check(session.ready && session.pages == latest, "late render replaced new pages")

        engine.next = .failure
        session.invalidateLayout()
        try await waitFor("render failure") { !session.rendering }
        try check(session.documents.first?.failure != nil && !session.ready && session.pages.isEmpty, "failed preview")
        try check(session.outputPages.isEmpty && !session.canExport && !session.canPrint &&
                  !files.fileExists(atPath: latest[1].path), "failed render kept an old preview")
        session.invalidateLayout()
        try await waitFor("render retry") { session.ready }
        try check(session.documents.first?.failure == nil && session.canPrint, "render recovery")
        try check(session.current == 1 && session.outputPages == [session.pages[1]], "retry lost current page 2")
    }

    private func preserveSelection(adding second: URL) async throws {
        let first = session.documents[0].url
        session.add([second])
        try await waitFor("second document") { session.ready }
        session.mode = .custom
        session.range = "3-4"
        session.mode = .current
        session.go(to: 2)
        engine.pageCounts[first.path] = 1
        session.invalidateLayout()
        try await waitFor("shorter first document") { session.ready }
        try check(session.current == 1 && session.outputPages == [session.documents[1].pages[0]],
                  "current page moved to a different source page")

        session.mode = .custom
        try check(session.range == "2-3" && session.outputPages == session.documents[1].pages,
                  "switching back to custom changed the selected document")
        session.range = "1-2"
        engine.next = .failure
        session.invalidateLayout()
        try await waitFor("partial failure") { !session.rendering }
        try check(session.documents[0].failure != nil && session.documents[0].pages.isEmpty &&
                  session.pageCount == 2 && session.outputPages.isEmpty && !session.canExport && !session.canPrint,
                  "partial failure allowed output")
        engine.pageCounts[first.path] = 2
        session.invalidateLayout()
        try await waitFor("partial retry") { session.ready }
        try check(session.current == 2 && session.range == "1,3" &&
                  session.outputPages == [session.documents[0].pages[0], session.documents[1].pages[0]],
                  "retry lost selections across documents")

        session.go(to: 1)
        session.range = "2-3"
        engine.pageCounts[first.path] = 1
        session.invalidateLayout()
        try await waitFor("selected page removed") { session.ready }
        try check(session.rangeError != nil && session.outputPages.isEmpty && !session.canExport && !session.canPrint,
                  "custom range silently replaced a missing page")
        session.mode = .current
        session.reviewSelection()
        try check(session.rangeError != nil && session.review == nil && session.outputPages.isEmpty && !session.canExport,
                  "current page silently fell through to the next document")
        session.go(to: 1)
        try check(session.canPrint && session.outputPages == [session.documents[1].pages[0]], "explicit reselection")

        session.mode = .custom
        session.go(to: 0)
        session.range = "1"
        engine.next = .failure
        session.invalidateLayout()
        try await waitFor("selection unavailable") { !session.rendering }
        try check(session.documents[0].failure != nil && session.chosen.isEmpty, "failed page was silently replaced")
        session.go(to: 1)
        session.range = "2"
        session.invalidateLayout()
        try await waitFor("retry after explicit selection") { session.ready }
        try check(session.current == 2 && session.range == "3" && session.outputPages == [session.documents[1].pages[1]],
                  "retry overwrote the user's new selection")

        session.go(to: 1)
        session.range = "2"
        engine.next = .failure
        session.invalidateLayout()
        try await waitFor("failed preceding document") { !session.rendering }
        try check(session.documents[0].failure != nil && !session.canPrint, "expected first document failure")
        session.remove(first)
        session.reviewSelection()
        try check(session.range == "1" && session.current == 0 && session.review?.sources == ["scan10.PDF · 第 1 页"] &&
                  session.review?.request.pages == [session.documents[0].pages[0]], "removal shifted the selected page")
        session.cancelReview()
    }

    private func reviewAndCancel() throws {
        for copies in [0, 100] {
            session.copies = copies
            session.reviewSelection()
            try check(session.review == nil && !session.canPrint && session.canExport, "invalid copy count \(copies)")
        }
        session.copies = 3
        session.mode = .all
        session.duplex = "long"
        let pages = session.pages
        try check(session.canPrint && pages.count == 2 && session.sheetCount == 1, "duplex sheets")
        session.printSelection()
        try check(session.review == nil && session.canPrint && engine.submissions.isEmpty, "submitted without review")
        session.reviewSelection()
        guard let review = session.review else { throw PrintError("Missing review") }
        try check(session.locked && !session.canPrint && !session.canExport && !session.sending, "review lock")
        try check(review.name == "B" && review.indices == [0, 1] && review.sheets.count == 1 &&
                  review.sheets.first?.front == 0 && review.sheets.first?.back == 1, "duplex review")
        session.clear()
        session.openFromFinder([root.appendingPathComponent("queued.txt")])
        try check(session.alert == nil, "Finder open interrupted confirmation")
        session.cancelReview()
        session.resumeOpening()
        try check(session.alert?.contains("queued.txt") == true, "deferred Finder event was lost")
        session.alert = nil
        try check(session.review == nil && !session.locked && session.canPrint && session.pages == pages, "cancel review")

        // A changed request must go through review again, even if UI controls are locked.
        session.reviewSelection()
        session.copies = 4
        session.printSelection()
        try check(session.review == nil && !session.sending && engine.submissions.isEmpty, "submitted stale review")
    }

    private func checkHistory() async throws {
        let count = engine.submissions.count
        let first = Receipt.Entry(name: "a", jobID: "1", status: "打印完成", matched: true, state: "submitted")
        let second = Receipt.Entry(name: "b", jobID: "", status: "", matched: false, state: "unknown")
        let third = Receipt.Entry(name: "c", jobID: "", status: "", matched: false, state: "not_sent")
        session.receipt = Receipt(submitted: 1, verified: false, results: [first, second, third], warning: nil)
        engine.next = .failure
        session.checkAgain()
        session.checkAgain()
        try await waitFor("query error") { !session.checking }
        try check(session.checkError != nil && session.receipt?.unresolved == ["b"], "erased unresolved receipt")
        session.checkAgain()
        try await waitFor("new results") { !session.checking }
        try check(engine.submissions.count == count && engine.queries == [["b"], ["b"]], "recheck repeated a print")
        try check(session.receipt?.submitted == 2 && session.receipt?.confirmed == false &&
                  session.receipt?.results.last?.state == "not_sent", "treated unattempted sheets as verified")
        let pending = Receipt(submitted: 1, verified: false, results: [first, second], warning: nil, cleanupFailed: true)
        let done = Receipt.Entry(name: "b", jobID: "42", status: "打印完成", matched: true)
        let merged = try pending.updating([done])
        try check(merged.confirmed && merged.warning != nil && merged.unresolved.isEmpty, "lost cleanup warning")
        do {
            _ = try pending.updating([first])
            throw PrintError("wrong results accepted")
        } catch let error as PrintError where error.message.contains("不匹配") {}
        session.receipt = nil
    }

    private func submitAndRetry() async throws {
        session.copies = 3
        let pages = session.pages
        let expected = Submission(printer: "test", directory: session.workspace.path, pages: pages,
                                  copies: 3, duplex: "long", color: "gray")
        engine.next = .pause
        session.reviewSelection()
        try check(session.review?.request == expected, "reviewed request")
        session.printSelection()
        try await waitFor("paused submission") { engine.paused }
        try check(session.review == nil && session.sending && session.locked && !session.canPrint, "submission lock")
        session.reviewSelection()
        session.printSelection()
        session.clear()
        engine.resume()
        try await waitFor("receipt") { !session.sending }
        try check(engine.submissions == [expected] && session.pages == pages, "expected one reviewed submission")
        try check(session.receipt?.confirmed == true && !session.canPrint && !session.locked, "receipt blocks repeat")

        session.receipt = nil
        session.mode = .current
        session.go(to: 1)
        session.duplex = "simplex"
        session.copies = 1
        engine.next = .failure
        session.reviewSelection()
        session.printSelection()
        try await waitFor("submission failure") { !session.sending }
        try check(session.alert != nil && !session.canPrint && !session.locked && session.receipt == nil, "submit error")
        session.alert = nil
        session.reviewSelection()
        session.printSelection()
        try await waitFor("submission retry") { !session.sending }
        try check(engine.submissions.count == 3 && session.receipt?.confirmed == true, "explicit retry")
        let retry = engine.submissions[2]
        try check(retry.copies == 1 && retry.duplex == "simplex" && retry.pages == [pages[1]], "simplex current page")
    }
}
