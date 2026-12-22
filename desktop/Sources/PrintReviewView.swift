import SwiftUI

struct PrintReviewView: View {
    let review: PrintReview
    let cancel: () -> Void
    let submit: () -> Void
    @State private var firstPageReady = false
    @State private var failedPages = Set<Int>()

    private var options: String {
        let hasBack = review.sheets.contains { $0.back != nil }
        let duplex = hasBack ? (review.request.duplex == "long" ? "双面长边翻转" : "双面短边翻转") : "单面"
        let color = review.request.color == "auto" ? "默认色彩" : (review.request.color == "gray" ? "黑白" : "彩色")
        let layout = review.perSide > 1 ? "  ·  每面 \(review.perSide) 页" : ""
        return "A4\(layout)  ·  \(duplex)  ·  \(color)"
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 14) {
                Image(systemName: "printer.fill").font(.system(size: 26))
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 4) {
                    Text("确认打印").font(.title2.bold())
                    Text("\(review.name) · \(review.request.printer)")
                        .lineLimit(2).truncationMode(.middle)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(22)
            Divider()
            ScrollView {
                LazyVStack(spacing: 18) {
                    ForEach(Array(review.sheets.enumerated()), id: \.element.id) { number, sheet in
                        VStack(alignment: .leading, spacing: 10) {
                            Text("第 \(number + 1) 张").font(.headline)
                            HStack(spacing: 18) {
                                side(sheet.front, "正面")
                                if let back = sheet.back {
                                    side(back, "反面")
                                } else if review.request.duplex != "simplex" {
                                    Text("反面留空").foregroundStyle(.secondary)
                                        .frame(maxWidth: .infinity)
                                }
                            }
                        }
                    }
                }
                .padding(22)
            }
            .frame(height: review.sheets.count == 1 ? 268 : 318)
            .background(Color(nsColor: .underPageBackgroundColor).opacity(0.32))
            Divider()
            VStack(spacing: 16) {
                if let page = failedPages.min() {
                    Text("无法读取第 \(page + 1) 面。请返回后按 ⌘R 重新生成预览。")
                        .font(.callout).foregroundStyle(.red)
                }
                HStack {
                    Text(options).foregroundStyle(.secondary)
                    Spacer()
                    Text("\(review.indices.count) 页 × \(review.request.copies) 份，共 \(review.sheets.count * review.request.copies) 张纸")
                        .fontWeight(.medium).monospacedDigit()
                }
                if !review.canSend {
                    Text("仅供本机预览。请返回“设置”补全打印机连接。").font(.callout).foregroundStyle(.secondary)
                }
                HStack {
                    if review.request.copies > 1 {
                        Text("按张复印，每张连续输出 \(review.request.copies) 份。")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("返回调整", action: cancel).keyboardShortcut(.cancelAction)
                    Button("发送到打印机", action: submit).buttonStyle(.borderedProminent)
                        .disabled(!review.canSend || !firstPageReady || !failedPages.isEmpty)
                }
            }
            .padding(20)
        }
        .frame(width: 530)
    }

    private func side(_ index: Int, _ label: String) -> some View {
        let page = review.request.pages[index]
        let span = index * review.perSide ..< min(review.indices.count, (index + 1) * review.perSide)
        let numbers = review.indices[span].map { String($0 + 1) }.joined(separator: "、")
        let sources = review.sources[span].joined(separator: "\n")
        return VStack(spacing: 8) {
            PageImage(page: page, thumbnail: true) { loaded in
                if index == 0 { firstPageReady = loaded }
                if loaded { failedPages.remove(index) } else { failedPages.insert(index) }
            }
                .frame(width: page.landscape ? 205 : 102, height: page.landscape ? 145 : 144)
                .shadow(color: .black.opacity(0.14), radius: 4, y: 2)
            Text("\(label) · 第 \(numbers) 页")
                .font(.callout).monospacedDigit().foregroundStyle(.secondary)
            Text(sources.replacingOccurrences(of: "\n", with: " · "))
                .font(.caption).lineLimit(1).truncationMode(.middle).help(sources)
        }
        .frame(maxWidth: .infinity)
    }
}
