import Foundation
import ImageIO

struct PrintRelay {
    let transport: RelayTransport
    let settings: RelaySettings
    let raster: RasterOptions
    let workspace: URL

    // Everything through the creation of all snapshots and execution plans is local.
    // Each confirmed sheet is one Windows document, even with two sides or many copies.
    func send(_ request: Submission) throws -> Receipt {
        guard !request.pages.isEmpty, (1...99).contains(request.copies),
              ["simplex", "long", "short"].contains(request.duplex),
              ["auto", "gray", "color"].contains(request.color),
              URL(fileURLWithPath: request.directory).resolvingSymlinksInPath().path ==
                workspace.resolvingSymlinksInPath().path else {
            throw PrintError("请选择有效的预览页，检查份数、单双面和色彩。")
        }
        let staging = try makePrivateFolder(in: workspace, prefix: "send-")
        defer { try? FileManager.default.removeItem(at: staging) }
        let batch = "PB" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12)
        var seen: Set<UInt64> = []
        var files: [URL] = []
        for (index, page) in request.pages.enumerated() {
            try Task.checkCancellation()
            let url = staging.appendingPathComponent(batch + String(format: "-J%03d.jpg", index + 1))
            try autoreleasepool {
                try snapshot(page, to: url, seen: &seen)
            }
            files.append(url)
        }
        let pairs = PageSelection.sheets(landscape: request.pages.map(\.landscape), duplex: request.duplex != "simplex")
        let sheets = pairs.map { pair in
            WindowsSheet(front: files[pair.front].lastPathComponent,
                         back: pair.back.map { files[$0].lastPathComponent },
                         landscape: request.pages[pair.front].landscape)
        }
        let batches = try WindowsJob.batches(sheets, settings: settings, copies: request.copies,
                                             duplex: request.duplex, color: request.color)
        try Task.checkCancellation()
        defer { transport.close() }
        try transport.connect()
        try transport.prepareDirectory()
        var owned: Set<String> = []
        do {
            for url in files {
                try transport.upload(file: url, name: url.lastPathComponent)
                owned.insert(url.lastPathComponent)
            }
        } catch {
            let removed = cleanup(owned)
            let suffix = removed ? "" : "请检查中转目录是否有残留文件。"
            let message = (error as? PrintError)?.message ?? "上传未完成。"
            throw PrintError("\(message) 本批没有提交打印作业。\(suffix)")
        }

        // Once a command starts, preserve what was acknowledged. Never resend a batch.
        var submitted = 0
        var uncertain = 0
        var retained = false
        for batch in batches {
            let reply: CommandReply
            do { reply = try transport.execute(batch.command) }
            catch { break } // Opening a channel failed before the command was sent.
            let lines = reply.output.split(omittingEmptySubsequences: true, whereSeparator: \.isNewline)
            var count = 0
            for sheet in batch.sheets {
                guard count < lines.count, lines[count] == "SUBMITTED " + sheet.front else { break }
                count += 1
            }
            submitted += count
            if reply.succeeded && reply.terminated && count == batch.sheets.count &&
                lines.count == count + 1 && lines.last == "ALL_SUBMITTED" { continue }
            uncertain = batch.sheets.count - count
            if !reply.terminated && uncertain > 0 {
                // A disconnected process may still be reading the files.
                retained = true
                for sheet in batch.sheets.dropFirst(count) {
                    owned.remove(sheet.front)
                    if let back = sheet.back { owned.remove(back) }
                }
            }
            break
        }
        let cleanupFailed = !cleanup(owned) || retained
        let entries = sheets.enumerated().map { i, sheet in
            let state = i < submitted ? "submitted" : (i < submitted + uncertain ? "unknown" : "not_sent")
            return Receipt.Entry(name: sheet.front, jobID: "", status: "", matched: false, state: state)
        }
        var warnings: [String] = []
        if submitted < sheets.count {
            warnings.append("提交中断。请核对作业记录，只补打确定缺失的页面。")
        }
        if cleanupFailed { warnings.append("中转目录可能留有本批文件，请在作业结束后检查。") }
        return Receipt(submitted: submitted, verified: false, results: entries,
                       warning: warnings.isEmpty ? nil : warnings.joined(separator: " "), cleanupFailed: cleanupFailed)
    }

    private func cleanup(_ names: Set<String>) -> Bool {
        var complete = true
        for name in names {
            do { try transport.remove(name: name) } catch { complete = false }
        }
        return complete
    }

    private func snapshot(_ page: PreviewPage, to destination: URL, seen: inout Set<UInt64>) throws {
        let url = page.url
        let invalid = PrintError("预览页已更改或不可读。请按 ⌘R 重新生成预览。")
        let parent = url.deletingLastPathComponent()
        let root = workspace.resolvingSymlinksInPath().standardizedFileURL.path
        guard parent.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL.path == root,
              (parent.lastPathComponent.hasPrefix("pages-") || parent.lastPathComponent.hasPrefix("sheets-")),
              (try? parent.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == false,
              url.lastPathComponent.range(of: #"^page-[0-9]{3,}-[0-9a-f]{64}\.jpg$"#,
                                          options: .regularExpression) != nil,
              let attributes = try? FileManager.default.attributesOfItem(atPath: page.path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              (attributes[.referenceCount] as? NSNumber)?.intValue == 1,
              let inode = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value,
              seen.insert(inode).inserted, let bytes = PreviewData.read(url),
              let source = CGImageSourceCreateWithData(bytes as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary),
              image.width == (page.landscape ? raster.canvasHeight : raster.canvasWidth),
              image.height == (page.landscape ? raster.canvasWidth : raster.canvasHeight),
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete else {
            throw invalid
        }
        try bytes.write(to: destination, options: .withoutOverwriting)
    }
}
