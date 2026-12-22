import AppKit
import SwiftUI

struct StudioView: View {
    @ObservedObject var session: PrintSession
    @State private var dropping = false
    @State private var window: NSWindow?

    var body: some View {
        HStack(spacing: 0) {
            if session.sidebar && !session.documents.isEmpty {
                PageRail(session: session)
                    .frame(width: 194)
                Divider()
            }
            PreviewCanvas(session: session)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            Inspector(session: session)
                .frame(width: 314)
        }
        .background(WindowReader { window = $0 })
        .onChange(of: session.acceptingFiles) { _, accepting in
            if accepting { session.resumeOpening() }
        }
        .onChange(of: session.locked) { _, locked in
            window?.standardWindowButton(.closeButton)?.isEnabled = !locked
        }
        .navigationTitle("Print Bridge")
        .navigationSubtitle(session.documents.isEmpty ? "打印预览" : "\(session.documents.count) 个文件，共 \(session.pageCount) 页")
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Button {
                    session.sidebar.toggle()
                } label: { Label("页面列表", systemImage: "sidebar.left") }
                .help("显示或隐藏页面列表")
                .disabled(session.documents.isEmpty)
            }
            ToolbarItem(placement: .primaryAction) {
                Button(action: session.openFiles) {
                    Label("添加文件", systemImage: "plus")
                }
                .labelStyle(.titleAndIcon)
                .help("添加文件或文件夹 (⌘O)")
                .disabled(session.locked)
            }
            ToolbarItem(placement: .primaryAction) {
                Button(action: session.showSettings) { Label("设置", systemImage: "gearshape") }
                    .help("管理打印机和默认排版 (⌘,)")
                    .disabled(!session.acceptingFiles)
            }
            ToolbarItem(placement: .primaryAction) {
                Button(action: session.exportPDF) {
                    Label("导出 PDF", systemImage: "square.and.arrow.up")
                }
                .labelStyle(.titleAndIcon)
                .help("将选中页面按预览效果导出为一个 PDF (⌘S)")
                .disabled(!session.canExport)
            }
        }
        .overlay {
            if dropping && !session.locked {
                RoundedRectangle(cornerRadius: 12).fill(Color.accentColor.opacity(0.10))
                    .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [7, 5]))
                    .padding(8).allowsHitTesting(false)
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard !session.locked, urls.allSatisfy(\.isFileURL) else { return false }
            session.add(urls)
            return true
        } isTargeted: { dropping = $0 }
        .alert("Print Bridge", isPresented: Binding(get: { session.alert != nil },
                                                       set: { if !$0 { session.alert = nil } })) {
            Button("知道了") { session.alert = nil }
        } message: {
            Text(session.alert ?? "")
        }
        .sheet(item: $session.editingSettings) { snapshot in
            SettingsView(snapshot: snapshot, activeID: session.profile?.settingsID,
                         save: session.saveSettings, cancel: { session.editingSettings = nil })
                .interactiveDismissDisabled()
        }
        .sheet(item: Binding(get: { session.review }, set: { if $0 == nil { session.cancelReview() } })) { review in
            PrintReviewView(review: review, cancel: session.cancelReview, submit: session.printSelection)
        }
        .sheet(isPresented: Binding(get: { session.receipt != nil },
                                     set: { if !$0 { session.receipt = nil } })) {
            if let receipt = session.receipt {
                ReceiptView(session: session, receipt: receipt)
                    .interactiveDismissDisabled(session.checking)
            }
        }
    }
}

private struct WindowReader: NSViewRepresentable {
    let ready: (NSWindow) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async { if let window = view.window { ready(window) } }
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {}
}

private struct ReceiptView: View {
    @ObservedObject var session: PrintSession
    let receipt: Receipt

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Image(systemName: receipt.confirmed ? "checkmark.circle.fill" : "clock.fill")
                    .foregroundStyle(receipt.confirmed ? Color.green : Color.orange)
                    .font(.system(size: 32))
                VStack(alignment: .leading, spacing: 3) {
                    Text(receipt.title)
                        .font(.title3.bold())
                    Text("计划 \(receipt.results.count) 个作业，已提交 \(receipt.submitted) 个，设备已确认 \(receipt.results.filter(\.matched).count) 个")
                        .foregroundStyle(.secondary)
                }
            }
            if !receipt.confirmed || receipt.warning != nil {
                Text(receipt.warning ?? "请先检查设备记录，避免重复打印。")
                    .fixedSize(horizontal: false, vertical: true)
            }
            ScrollView {
                LazyVStack(spacing: 10) {
                    ForEach(Array(receipt.results.enumerated()), id: \.element.id) { index, item in
                        HStack {
                            Text("第 \(index + 1) 张").foregroundStyle(.secondary)
                            Text(item.name).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                            if !item.jobID.isEmpty { Text("#\(item.jobID)").textSelection(.enabled) }
                            Spacer()
                            Text(item.description)
                                .foregroundStyle(item.matched ? Color.secondary : .orange)
                        }
                    }
                }
            }
            .frame(maxHeight: min(250, CGFloat(receipt.results.count) * 30))
            if let error = session.checkError {
                Text(error).font(.callout).foregroundStyle(.red)
            }
            HStack {
                if !receipt.unresolved.isEmpty {
                    Button("重新核验", action: session.checkAgain)
                        .help("只查询设备历史，不会重新发送文件")
                    if session.checking { ProgressView().controlSize(.small) }
                }
                Spacer()
                Button("完成") { session.receipt = nil }.keyboardShortcut(.defaultAction)
            }
            .disabled(session.checking)
        }
        .padding(24)
        .frame(width: 530)
    }
}
