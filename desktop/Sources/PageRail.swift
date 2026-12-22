import ImageIO
import SwiftUI

struct PageImage: View {
    let page: PreviewPage
    var thumbnail = false
    var onLoad: ((Bool) -> Void)?
    @State private var image: CGImage?
    @State private var failed = false

    var body: some View {
        ZStack {
            Color.white
            if let image {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
            } else if failed {
                Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
            } else if !thumbnail {
                ProgressView().controlSize(.small)
            }
        }
        .task(id: page.id) {
            image = nil
            failed = false
            let url = page.url
            let maxSize = thumbnail ? 340 : 5000
            let loaded = await Task.detached(priority: thumbnail ? .utility : .userInitiated) {
                guard let bytes = PreviewData.read(url),
                      let input = CGImageSourceCreateWithData(bytes as CFData, nil) else { return nil as CGImage? }
                let options = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceThumbnailMaxPixelSize: maxSize,
                    kCGImageSourceShouldCacheImmediately: true
                ] as CFDictionary
                return CGImageSourceCreateThumbnailAtIndex(input, 0, options)
            }.value
            guard !Task.isCancelled else { return }
            image = loaded
            failed = loaded == nil
            onLoad?(loaded != nil)
        }
    }
}

// Give every thumbnail its real raster identity. Lazy section contents keyed by
// a numeric index can keep displaying the previous layout for the same page.
private enum RailRow: Identifiable {
    case document(SourceDocument, index: Int)
    case page(PreviewPage, index: Int, included: Bool, active: Bool)

    var id: String {
        switch self {
        case let .document(document, _): return document.url.absoluteString
        case let .page(page, _, _, _): return page.id
        }
    }
}

struct PageRail: View {
    @ObservedObject var session: PrintSession

    private var rows: [RailRow] {
        let selected = Set(session.chosen)
        var result: [RailRow] = []
        var number = 0
        for (index, document) in session.documents.enumerated() {
            result.append(.document(document, index: index))
            for page in document.pages {
                result.append(.page(page, index: number, included: selected.contains(number),
                                    active: session.current == number))
                number += 1
            }
        }
        return result
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("页面").font(.headline)
                Text("\(session.pageCount)").monospacedDigit().foregroundStyle(.secondary)
                Spacer()
                Button("清空", action: session.clear)
                    .buttonStyle(.link).font(.callout)
                    .disabled(session.locked)
                    .help("移除列表中的所有文件")
            }
            .padding(.horizontal, 16)
            .frame(height: 48)
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(rows) { row in
                            switch row {
                            case let .document(source, index):
                                documentHeader(source, index: index)
                            case let .page(page, index, included, active):
                                thumbnail(page, index: index, included: included, active: active)
                            }
                        }
                    }
                }
                .onChange(of: session.focusedPage?.id, initial: true) { _, id in
                    if let id { proxy.scrollTo(id, anchor: .center) }
                }
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    @ViewBuilder private func documentHeader(_ source: SourceDocument, index: Int) -> some View {
        HStack(spacing: 6) {
            Image(systemName: source.url.pathExtension.lowercased() == "pdf" ? "doc.text" : "photo")
                .foregroundStyle(.secondary)
            Text(source.name)
                .font(.callout.weight(.medium))
                .truncationMode(.middle).lineLimit(1)
                .help(source.url.path)
            Spacer(minLength: 0)
            Menu {
                Button("上移") { session.move(source.id, by: -1) }.disabled(session.rendering || index == 0)
                Button("下移") { session.move(source.id, by: 1) }
                    .disabled(session.rendering || index == session.documents.count - 1)
                Divider()
                Button("在访达中显示") { NSWorkspace.shared.activateFileViewerSelecting([source.id]) }
                Button("从列表移除") { session.remove(source.id) }
            } label: {
                Image(systemName: "ellipsis").frame(width: 20, height: 22)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .disabled(session.locked)
            .accessibilityLabel("管理 \(source.name)")
        }
        .frame(height: 38)
        .padding(.horizontal, 13)
        .background(Color(nsColor: .windowBackgroundColor))
        if let error = source.failure {
            VStack(alignment: .leading, spacing: 8) {
                Text(error).fixedSize(horizontal: false, vertical: true)
                Button("重新预览") { session.invalidateLayout() }
            }
            .font(.caption).foregroundStyle(.secondary)
            .padding(14)
        } else if source.pages.isEmpty && session.rendering {
            ProgressView().controlSize(.small).padding()
        }
    }

    private func thumbnail(_ page: PreviewPage, index: Int, included: Bool, active: Bool) -> some View {
        let width: CGFloat = page.landscape ? 142 : 108
        return Button {
            session.go(to: index)
        } label: {
            VStack(spacing: 9) {
                PageImage(page: page, thumbnail: true)
                    .frame(width: width, height: width * (page.landscape ? 210 / 297 : 297 / 210))
                    .shadow(color: .black.opacity(0.12), radius: 2, y: 1)
                    .opacity(included ? 1 : 0.48)
                    .padding(3)
                    .overlay {
                        RoundedRectangle(cornerRadius: 4)
                            .stroke(active ? Color.accentColor : .clear, lineWidth: 2)
                    }
                HStack(spacing: 5) {
                    Text("\(index + 1)").monospacedDigit().fontWeight(active ? .semibold : .regular)
                    if !included { Text("未选").font(.caption2) }
                }
                .font(.callout)
                .foregroundStyle(active ? Color.accentColor : .secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 9)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("第 \(index + 1) 页，\(page.landscape ? "横向" : "纵向")\(included ? "" : "，未选")")
    }
}
