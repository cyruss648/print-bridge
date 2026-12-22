import SwiftUI

struct PreviewCanvas: View {
    @ObservedObject var session: PrintSession
    @Environment(\.colorScheme) private var scheme
    @GestureState private var magnification: CGFloat = 1
    @State private var pageInput = ""
    @FocusState private var editingPage: Bool

    var body: some View {
        GeometryReader { proxy in
            let page = session.displayPage
            let paper = page?.landscape == true ? CGSize(width: 842, height: 595) : CGSize(width: 595, height: 842)
            let available = CGSize(width: proxy.size.width, height: proxy.size.height - 54)
            let scale = zoomScale(paper, in: available)
            VStack(spacing: 0) {
                ZStack {
                    background
                    if let page {
                        sheet(page, size: paper, scale: scale, viewport: available)
                            .overlay(alignment: .top) {
                                if !session.busyPreview && !session.chosen.contains(session.current) {
                                    Label("本页不在打印范围内", systemImage: "minus.circle")
                                        .font(.callout.weight(.medium))
                                        .padding(.horizontal, 12).padding(.vertical, 6)
                                        .background(.regularMaterial, in: Capsule()).padding(.top, 8)
                                        .allowsHitTesting(false)
                                }
                            }
                    } else if session.documents.isEmpty {
                        WelcomeView(session: session)
                    } else if !session.busyPreview {
                        ContentUnavailableView("无法生成预览", systemImage: "doc.badge.ellipsis",
                                               description: Text(session.configError ?? session.documents.compactMap(\.failure).first ?? "请先选择打印机。"))
                    }
                    if session.busyPreview {
                        ZStack {
                            background.opacity(page == nil ? 1 : 0.42)
                            HStack(spacing: 10) {
                                ProgressView().controlSize(.small)
                                Text(session.composing ? "正在合并页面…" : "正在排版…").font(.callout)
                            }
                            .padding(.horizontal, 18).padding(.vertical, 12)
                            .background(.regularMaterial, in: Capsule())
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()
                if page != nil {
                    Divider()
                    navigationBar(scale: scale)
                        .frame(height: 53)
                        .padding(.horizontal, 14)
                        .background(Color(nsColor: .windowBackgroundColor))
                }
            }
        }
    }

    private var background: Color {
        scheme == .dark ? Color(red: 0.105, green: 0.114, blue: 0.132) : Color(red: 0.914, green: 0.925, blue: 0.944)
    }

    private func zoomScale(_ paper: CGSize, in viewport: CGSize) -> CGFloat {
        let availableWidth = (viewport.width - 56) / paper.width
        switch session.zoom {
        case .fit: return min(availableWidth, (viewport.height - 56) / paper.height)
        case .width: return availableWidth
        case .percent(let pct): return CGFloat(pct) / 100
        }
    }

    private func sheet(_ page: PreviewPage, size: CGSize, scale: CGFloat, viewport: CGSize) -> some View {
        let factor = max(0.1, min(4, scale * magnification))
        let width = size.width * factor
        let height = size.height * factor
        return ScrollView([.horizontal, .vertical]) {
            PageImage(page: page)
                .frame(width: width, height: height)
                .shadow(color: .black.opacity(0.07), radius: 1, y: 1)
                .shadow(color: .black.opacity(0.13), radius: 8, y: 4)
                .overlay {
                    if session.marginGuides, let area = page.area {
                        Rectangle()
                            .stroke(Color.accentColor.opacity(0.8), style: StrokeStyle(lineWidth: 1, dash: [5, 4]))
                            .frame(width: area.width * width, height: area.height * height)
                            .position(x: (area.x + area.width / 2) * width, y: (area.y + area.height / 2) * height)
                    }
                }
                .padding(28)
                .frame(minWidth: viewport.width, minHeight: viewport.height)
                .onTapGesture(count: 2) {
                    session.zoom = session.zoom == .fit ? .percent(125) : .fit
                }
        }
        .defaultScrollAnchor(.top)
        .id(page.id)
        .simultaneousGesture(MagnifyGesture()
            .updating($magnification) { value, state, _ in state = value.magnification }
            .onEnded { value in
                session.zoom = .percent(min(400, max(10, Int(scale * value.magnification * 100))))
            })
    }

    private func navigationBar(scale: CGFloat) -> some View {
        let percent = max(1, Int((scale * 100).rounded()))
        return HStack(spacing: 8) {
            tool("chevron.left", "上一页") { session.navigate(to: session.navigationIndex - 1) }
                .disabled(session.navigationIndex == 0)
            TextField("", text: $pageInput)
                .frame(width: 36).multilineTextAlignment(.center).monospacedDigit()
                .accessibilityLabel("跳转到页码")
                .focused($editingPage)
                .onSubmit {
                    if let index = Int(pageInput), index > 0 { session.navigate(to: index - 1) }
                    editingPage = false
                    pageInput = String(session.navigationIndex + 1)
                }
                .onChange(of: session.navigationIndex, initial: true) { _, current in pageInput = String(current + 1) }
                .onChange(of: editingPage) { _, editing in
                    if !editing { pageInput = String(session.navigationIndex + 1) }
                }
            Text("/ \(session.navigationCount)\(session.navigatingSides ? " 面" : "")").monospacedDigit().foregroundStyle(.secondary).fixedSize()
            tool("chevron.right", "下一页") { session.navigate(to: session.navigationIndex + 1) }
                .disabled(session.navigationIndex + 1 >= session.navigationCount)
            Spacer(minLength: 0)
            tool("rectangle.dashed", "显示或隐藏有效排版区域") { session.marginGuides.toggle() }
                .foregroundStyle(session.marginGuides ? Color.accentColor : .secondary)
            Divider().frame(height: 16)
            tool("minus.magnifyingglass", "缩小") { session.zoom = .percent(max(10, percent - 15)) }
                .disabled(percent <= 10)
            Menu {
                Button("适合整页") { session.zoom = .fit }
                Button("适合宽度") { session.zoom = .width }
                Divider()
                ForEach([25, 50, 75, 100, 125, 150, 200, 300, 400], id: \.self) { value in
                    Button("\(value)%") { session.zoom = .percent(value) }
                }
            } label: { Text("\(percent)%").monospacedDigit().frame(width: 45) }
            .menuStyle(.borderlessButton).fixedSize()
            .accessibilityLabel("缩放比例 \(percent)%")
            tool("plus.magnifyingglass", "放大") { session.zoom = .percent(min(400, percent + 15)) }
                .disabled(percent >= 400)
            tool("arrow.down.right.and.arrow.up.left", "适合整页") { session.zoom = .fit }
        }
    }

    private func tool(_ symbol: String, _ name: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol).frame(width: 22, height: 25).contentShape(Rectangle()) }
            .buttonStyle(.plain).help(name).accessibilityLabel(name)
    }
}

private struct WelcomeView: View {
    @ObservedObject var session: PrintSession

    var body: some View {
        VStack(spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 6)
                    .fill(Color.accentColor.opacity(0.25))
                    .frame(width: 83, height: 106)
                    .rotationEffect(.degrees(-15)).offset(x: -13, y: 0)
                VStack(alignment: .leading, spacing: 8) {
                    RoundedRectangle(cornerRadius: 2).fill(Color.accentColor).frame(width: 33, height: 6)
                    ForEach([51, 56, 43, 48], id: \.self) { width in
                        Capsule().fill(Color(red: 0.83, green: 0.86, blue: 0.91))
                            .frame(width: CGFloat(width), height: 4)
                    }
                }
                .frame(width: 83, height: 106)
                .background(.white, in: RoundedRectangle(cornerRadius: 6))
                .shadow(color: .black.opacity(0.13), radius: 7, y: 4)
                .rotationEffect(.degrees(7)).offset(x: 7, y: -4)
                Image(systemName: "plus.circle.fill")
                    .font(.system(size: 39, weight: .medium))
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(.white, Color.accentColor)
                    .background(Circle().fill(.white).padding(2))
                    .offset(x: 43, y: 35)
            }
            .padding(.bottom, 12).accessibilityHidden(true)
            Text("将文件拖到这里").font(.system(size: 22, weight: .semibold))
            Text("支持 PDF、JPEG、PNG 和文件夹").foregroundStyle(.secondary)
            Button("选择文件…", action: session.openFiles)
                .buttonStyle(.borderedProminent).controlSize(.large)
                .padding(.top, 6)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
    }
}
