import Foundation
import Combine

struct SourceDocument: Identifiable {
    let url: URL
    var pages: [PreviewPage] = []
    var failure: String?
    fileprivate var folder: URL?
    fileprivate var version: UUID?

    var id: URL { url }
    var name: String { url.lastPathComponent }
}

enum PageMode: String, CaseIterable {
    case all = "全部页面"
    case current = "当前页"
    case custom = "指定页码"
    case odd = "仅奇数页"
    case even = "仅偶数页"
}

enum Zoom: Equatable {
    case fit, width, percent(Int)
}

struct PrintReview: Identifiable {
    let id = UUID()
    let request: Submission
    let name: String
    let indices: [Int]
    let sources: [String]
    let perSide: Int
    let canSend: Bool
    let sheets: [PageSelection.Sheet]

    init(request: Submission, name: String, indices: [Int], sources: [String], perSide: Int, canSend: Bool) {
        self.request = request
        self.name = name
        self.indices = indices
        self.sources = sources
        self.perSide = perSide
        self.canSend = canSend
        self.sheets = PageSelection.sheets(landscape: request.pages.map(\.landscape),
                                           duplex: request.duplex != "simplex")
    }
}

private struct SourcePage: Hashable {
    let url: URL
    let index: Int
}

private struct Composition: Equatable {
    let inputs: [PreviewPage]
    let perSide: Int
    let orientation: String
    let gray: Bool
}

@MainActor
final class PrintSession: ObservableObject {
    let workspace: URL
    @Published private(set) var profiles: [PrinterProfile] = []
    @Published private(set) var printer = ""
    @Published private(set) var documents: [SourceDocument] = []
    @Published private(set) var configError: String?
    @Published private(set) var rendering = false {
        didSet { composeIfNeeded() }
    }
    @Published private(set) var composing = false
    @Published private(set) var compositionError: String?
    @Published private(set) var sides: [PreviewPage] = []
    @Published private(set) var sending = false
    @Published private(set) var exporting = false
    @Published private(set) var current = 0 {
        didSet { if mode == .current { composeIfNeeded() } }
    }
    @Published var zoom = Zoom.fit
    @Published var sidebar = true
    @Published var marginGuides = false
    @Published var alert: String?
    @Published var receipt: Receipt?
    @Published var editingSettings: SettingsSnapshot?
    @Published private(set) var checking = false
    @Published private(set) var checkError: String?
    @Published private(set) var review: PrintReview?
    @Published var copies = 1
    @Published var marginDraft: String?
    @Published var mode: PageMode = .all {
        didSet { composeIfNeeded() }
    }
    @Published var range = "" {
        didSet {
            missingRange = nil
            if mode == .custom { composeIfNeeded() }
        }
    }
    @Published var perSide = 1 {
        didSet {
            guard oldValue != perSide else { return }
            // Print direction applies to the output sheet. Multi-page layouts keep
            // the input pages in their natural orientation before arranging them.
            if (perSide == 1) != (oldValue == 1) && layout.orientation != "auto" {
                invalidateLayout()
            } else {
                composeIfNeeded()
            }
        }
    }
    @Published var duplex = "simplex"
    @Published var color = "auto" {
        didSet {
            if (oldValue == "gray") != (color == "gray") { invalidateLayout() }
        }
    }
    @Published var layout = Layout() {
        didSet { if layout != oldValue { invalidateLayout() } }
    }

    private var missingFocus: SourcePage?
    private var missingRange: Set<SourcePage>?
    private var composition: Composition?
    private var compositionFolder: URL?
    private var compositionTask: Task<Void, Never>?
    private var pendingOpen: [URL] = []
    private var engine: Printing?
    private var generation = UUID()
    private var renderingTask: Task<Void, Never>?
    private var loadingTask: Task<Void, Never>?

    init(workspace: URL) {
        self.workspace = workspace
    }

    var locked: Bool { sending || exporting || checking || review != nil || editingSettings != nil }
    var acceptingFiles: Bool { !locked && receipt == nil && alert == nil }

    func openFromFinder(_ urls: [URL]) {
        if acceptingFiles { add(urls) }
        else { pendingOpen.append(contentsOf: urls) }
    }

    func resumeOpening() {
        guard acceptingFiles && !pendingOpen.isEmpty else { return }
        let urls = pendingOpen
        pendingOpen.removeAll()
        add(urls)
    }

    private var enteredMargin: Double? {
        guard let draft = marginDraft else { return layout.marginMM }
        let normalized = draft.replacingOccurrences(of: ",", with: ".")
        guard normalized.allSatisfy({ $0.isNumber || $0 == "." }),
              let value = Double(normalized), (0..<105).contains(value) else { return nil }
        return value
    }

    var invalidMargin: Bool { enteredMargin == nil }

    var marginText: String {
        get { marginDraft ?? layout.marginMM.formatted(.number.precision(.fractionLength(0...2))) }
        set {
            marginDraft = newValue
            if let value = enteredMargin { layout.marginMM = value }
        }
    }

    var pages: [PreviewPage] { documents.flatMap(\.pages) }
    var pageCount: Int { documents.reduce(0) { $0 + $1.pages.count } }
    var focusedPage: PreviewPage? {
        let all = pages
        return all.indices.contains(current) ? all[current] : nil
    }
    var ready: Bool {
        !printer.isEmpty && !rendering && !documents.isEmpty &&
        documents.allSatisfy { $0.version == generation && $0.failure == nil && !$0.pages.isEmpty }
    }
    var profile: PrinterProfile? { profiles.first { $0.id == printer } }

    var chosen: [Int] {
        let count = pageCount
        switch mode {
        case .all: return Array(0..<count)
        case .current: return missingFocus == nil && (0..<count).contains(current) ? [current] : []
        case .custom:
            guard missingRange == nil else { return [] }
            return (try? PageSelection.indices(range, count: count)) ?? []
        case .odd: return Array(stride(from: 0, to: count, by: 2))
        case .even: return Array(stride(from: 1, to: count, by: 2))
        }
    }

    var rangeError: String? {
        guard ready else { return nil }
        if (mode == .current && missingFocus != nil) || (mode == .custom && missingRange != nil) {
            return "原先选择的页面已不存在，请重新选择。"
        }
        if mode == .custom {
            do { _ = try PageSelection.indices(range, count: pageCount) }
            catch { return error.localizedDescription }
        }
        if chosen.isEmpty { return "所选范围没有页面。" }
        return nil
    }

    var selectedPages: [PreviewPage] {
        let all = pages
        return chosen.map { all[$0] }
    }

    var outputPages: [PreviewPage] { perSide == 1 ? selectedPages : sides }

    var sheetCount: Int {
        PageSelection.sheetCount(landscape: outputPages.map(\.landscape), duplex: duplex != "simplex")
    }

    var busyPreview: Bool { rendering || composing }
    var previewingSides: Bool { perSide > 1 && !sides.isEmpty && chosen.contains(current) }
    var displayPage: PreviewPage? {
        guard previewingSides, let position = chosen.firstIndex(of: current) else { return focusedPage }
        let index = position / perSide
        return sides.indices.contains(index) ? sides[index] : nil
    }
    var navigatingSides: Bool { previewingSides && mode != .current }
    var navigationIndex: Int { navigatingSides ? (chosen.firstIndex(of: current) ?? 0) / perSide : current }
    var navigationCount: Int { navigatingSides ? sides.count : pageCount }

    func navigate(to index: Int) {
        guard (0..<navigationCount).contains(index) else { return }
        go(to: navigatingSides ? chosen[index * perSide] : index)
    }

    var canExport: Bool {
        ready && !locked && !invalidMargin && !composing && !chosen.isEmpty && !outputPages.isEmpty
    }
    var canPrint: Bool { canExport && (1...99).contains(copies) && receipt == nil && alert == nil }

    func configurationFailed(_ message: String) {
        loadingTask?.cancel()
        renderingTask?.cancel()
        engine = nil
        profiles = []
        printer = ""
        rendering = false
        configError = message
    }

    func configure(_ newEngine: Printing) {
        guard !locked else { return }
        loadingTask?.cancel()
        renderingTask?.cancel()
        printer = ""
        rendering = false
        engine = newEngine
        profiles = []
        configError = nil
        loadingTask = Task {
            do {
                let list = try await newEngine.profiles()
                try Task.checkCancellation()
                guard !list.printers.isEmpty else { throw PrintError("配置中没有打印机。") }
                profiles = list.printers
                if !list.defaultID.isEmpty {
                    setPrinter(list.defaultID)
                } else if profiles.count == 1 {
                    setPrinter(profiles[0].id)
                }
            } catch {
                if !Task.isCancelled { configError = error.localizedDescription }
            }
        }
    }

    func setPrinter(_ id: String) {
        guard !locked, let selected = profiles.first(where: { $0.id == id }) else { return }
        marginDraft = nil
        printer = selected.id
        if layout == selected.layout {
            invalidateLayout()
        } else {
            layout = selected.layout
        }
    }

    func resetSettings() {
        guard !locked else { return }
        copies = 1
        perSide = 1
        marginDraft = nil
        range = ""
        mode = .all
        duplex = "simplex"
        color = "auto"
        layout = profile?.layout ?? Layout()
        zoom = .fit
        marginGuides = false
    }

    func add(_ urls: [URL]) {
        guard !locked else { return }
        let manager = FileManager.default
        let supported = Set(["pdf", "jpg", "jpeg", "png"])
        var known = Set(documents.map(\.url))
        var added: [SourceDocument] = []
        var skipped: [String] = []
        for url in urls {
            let files: [URL]
            do {
                guard url.isFileURL else { throw PrintError("需要本地文件") }
                if try url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true {
                    files = try manager.contentsOfDirectory(at: url, includingPropertiesForKeys: [.isRegularFileKey],
                                                             options: [.skipsHiddenFiles])
                        .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
                    if files.isEmpty { skipped.append(url.lastPathComponent) }
                } else {
                    files = [url]
                }
            } catch {
                skipped.append(url.lastPathComponent)
                continue
            }
            for file in files {
                let path = file.standardizedFileURL.resolvingSymlinksInPath()
                guard supported.contains(path.pathExtension.lowercased()),
                      (try? path.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else {
                    skipped.append(file.lastPathComponent)
                    continue
                }
                if known.insert(path).inserted { added.append(SourceDocument(url: path)) }
            }
        }
        if !skipped.isEmpty {
            let names = skipped.prefix(4).joined(separator: "、")
            alert = "已跳过 \(skipped.count) 个项目（\(names)）。请选择 PDF、JPEG 或 PNG。文件夹只读取第一层。"
        }
        guard !added.isEmpty else { return }
        documents.append(contentsOf: added)
        scheduleRender(debounce: false)
    }

    func remove(_ id: URL) {
        guard !locked, let index = documents.firstIndex(where: { $0.id == id }) else { return }
        if documents.count == 1 {
            clear()
            return
        }
        let folder = documents[index].folder
        preserveSelection { documents.remove(at: index) }
        discard(folder)
        scheduleRender(debounce: false)
    }

    func clear() {
        guard !locked else { return }
        renderingTask?.cancel()
        for document in documents { discard(document.folder) }
        documents = []
        rendering = false
        missingFocus = nil
        current = 0
        zoom = .fit
        mode = .all
        range = ""
    }

    func move(_ id: URL, by delta: Int) {
        guard !locked, !rendering, let index = documents.firstIndex(where: { $0.id == id }),
              documents.indices.contains(index + delta) else { return }
        preserveSelection { documents.swapAt(index, index + delta) }
        composeIfNeeded()
    }

    private var sourcePages: [SourcePage] {
        documents.flatMap { document in
            document.pages.indices.map { SourcePage(url: document.url, index: $0) }
        }
    }

    // Preview paths change on every render. Keep unresolved source pages through
    // failures so a shorter preview list cannot redefine an existing selection.
    private func preserveSelection(_ change: () -> Void) {
        let before = sourcePages
        let focus = missingFocus ?? (before.indices.contains(current) ? before[current] : nil)
        // The range field survives switching to another print mode.
        let custom = (try? PageSelection.indices(range, count: before.count)) ?? []
        let selected = missingRange ?? Set(custom.map { before[$0] })
        change()
        let after = sourcePages
        let target = focus.flatMap { after.firstIndex(of: $0) }
        missingFocus = target == nil ? focus : nil
        current = target ?? max(0, min(current, after.count - 1))

        guard !selected.isEmpty else { return }
        let indices = IndexSet(after.indices.filter { selected.contains(after[$0]) })
        guard indices.count == selected.count else {
            missingRange = selected
            return
        }
        range = indices.rangeView.map { span in
            span.count == 1 ? "\(span.lowerBound + 1)" : "\(span.lowerBound + 1)-\(span.upperBound)"
        }.joined(separator: ",")
    }

    private func replace(_ document: SourceDocument, at index: Int) {
        let previous = documents[index]
        let initialRender = previous.version == nil && missingFocus == nil && missingRange == nil
        if previous.pages.count == document.pages.count || initialRender {
            documents[index] = document
        } else {
            preserveSelection { documents[index] = document }
        }
        discard(previous.folder)
    }

    func go(to index: Int) {
        guard !locked, (0..<pageCount).contains(index) else { return }
        missingFocus = nil
        current = index
    }

    func invalidateLayout() {
        guard !locked else { return }
        generation = UUID()
        scheduleRender(debounce: true)
    }

    private func scheduleRender(debounce: Bool) {
        renderingTask?.cancel()
        guard let engine, !printer.isEmpty, !documents.isEmpty else {
            rendering = false
            return
        }
        let version = generation
        let pending = documents.filter { $0.version != version }.map(\.url)
        rendering = !pending.isEmpty
        guard rendering else { return }
        renderingTask = Task {
            if debounce { try? await Task.sleep(nanoseconds: 200_000_000) }
            for url in pending {
                guard !Task.isCancelled else { return }
                var folder: URL?
                do {
                    let directory = try makePrivateFolder(in: workspace, prefix: "pages-")
                    folder = directory
                    var sourceLayout = layout
                    if perSide != 1 { sourceLayout.orientation = "auto" }
                    let request = RenderRequest(printer: printer, input: url.path, directory: directory.path,
                                                layout: sourceLayout, color: color)
                    let result = try await engine.render(request)
                    try Task.checkCancellation()
                    guard !result.isEmpty else { throw PrintError("没有可预览的页面。") }
                    guard let index = documents.firstIndex(where: { $0.id == url }) else {
                        discard(folder)
                        continue
                    }
                    replace(SourceDocument(url: url, pages: result, folder: directory, version: version), at: index)
                } catch {
                    discard(folder)
                    guard !Task.isCancelled else { return }
                    if let index = documents.firstIndex(where: { $0.id == url }) {
                        replace(SourceDocument(url: url, failure: error.localizedDescription, version: version), at: index)
                    }
                }
            }
            rendering = false
        }
    }

    private func composeIfNeeded() {
        let next = ready && perSide > 1 && !chosen.isEmpty ?
            Composition(inputs: selectedPages, perSide: perSide, orientation: layout.orientation, gray: color == "gray") : nil
        guard next != composition else { return }
        compositionTask?.cancel()
        discard(compositionFolder)
        compositionFolder = nil
        sides = []
        composition = next
        compositionError = nil
        composing = next != nil
        guard let next else { return }
        if !chosen.contains(current), let first = chosen.first { go(to: first) }
        compositionTask = Task {
            var folder: URL?
            do {
                try await Task.sleep(for: .milliseconds(100))
                let target = try makePrivateFolder(in: workspace, prefix: "sheets-")
                folder = target
                let quality = profile?.quality ?? 92
                let work = Task.detached(priority: .userInitiated) {
                    try SheetComposer.compose(next.inputs, perSide: next.perSide, orientation: next.orientation,
                                              grayscale: next.gray, directory: target, quality: quality)
                }
                let result = try await withTaskCancellationHandler {
                    try await work.value
                } onCancel: { work.cancel() }
                try Task.checkCancellation()
                guard result.count == (next.inputs.count + next.perSide - 1) / next.perSide else {
                    throw PrintError("合并排版页数不符，请重新预览。")
                }
                compositionFolder = target
                sides = result
            } catch {
                discard(folder)
                guard !Task.isCancelled else { return }
                compositionError = error.localizedDescription
            }
            composing = false
        }
    }

    private var submission: Submission {
        Submission(printer: printer, directory: workspace.path, pages: outputPages,
                   copies: copies, duplex: duplex, color: color)
    }

    func reviewSelection() {
        guard canPrint, let profile else { return }
        let labels = documents.flatMap { document in
            document.pages.indices.map { "\(document.name) · 第 \($0 + 1) 页" }
        }
        review = PrintReview(request: submission, name: profile.queue, indices: chosen,
                             sources: chosen.map { labels[$0] }, perSide: perSide, canSend: profile.canSend)
    }

    func cancelReview() { review = nil }

    func printSelection() {
        guard let reviewed = review else { return }
        review = nil
        guard canPrint, reviewed.canSend, let engine, reviewed.request == submission else { return }
        let request = reviewed.request
        checkError = nil
        sending = true
        Task {
            defer { sending = false }
            do {
                receipt = try await engine.submit(request)
            } catch {
                alert = error.localizedDescription + "\n\n若提交可能已开始，请先核对队列或设备历史，避免重复打印。"
            }
        }
    }

    func checkAgain() {
        guard let previous = receipt, let engine, !locked, !previous.unresolved.isEmpty else { return }
        checking = true
        checkError = nil
        let id = printer
        Task {
            defer { checking = false }
            do {
                let entries = try await engine.recheck(printer: id, names: previous.unresolved)
                receipt = try previous.updating(entries)
            } catch {
                checkError = error.localizedDescription
            }
        }
    }

    func export(to destination: URL, onSuccess: @escaping () -> Void) {
        guard canExport else { return }
        let resolved = destination.standardizedFileURL.resolvingSymlinksInPath()
        guard !documents.contains(where: { $0.url == resolved }) else {
            alert = "请选择新文件名，以免覆盖原件。"
            return
        }
        let output = outputPages.map { (url: $0.url, landscape: $0.landscape) }
        exporting = true
        Task {
            defer { exporting = false }
            do {
                try await Task.detached(priority: .userInitiated) {
                    try PDFExport.write(pages: output, to: destination)
                }.value
                onSuccess()
            } catch {
                alert = error.localizedDescription
            }
        }
    }

    func shutdown() {
        loadingTask?.cancel()
        renderingTask?.cancel()
        compositionTask?.cancel()
        discard(workspace)
    }

    private func discard(_ url: URL?) {
        if let url { try? FileManager.default.removeItem(at: url) }
    }
}
