import SwiftUI

struct Inspector: View {
    @ObservedObject var session: PrintSession
    @State private var advanced = false
    @FocusState private var editingMargin: Bool

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("打印设置").font(.system(size: 16, weight: .semibold))
                Spacer()
                Button("恢复默认", action: session.resetSettings).buttonStyle(.link)
                    .font(.callout)
                    .disabled(session.locked || session.profile == nil)
            }
            .padding(.horizontal, 20)
            .frame(height: 54)
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    printerPicker
                    if session.profile?.canSend == false {
                        if session.profile?.invalidPassword == true {
                            Label("已保存的密码无法读取，请重新输入。", systemImage: "exclamationmark.triangle")
                                .font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                        }
                        Button("设置打印连接…", action: session.showSettings)
                            .font(.callout).buttonStyle(.link)
                    }
                    Group {
                        HStack {
                            Text("份数")
                            Spacer()
                            CountPicker(value: $session.copies)
                        }
                        if !(1...99).contains(session.copies) {
                            Text("份数请输入 1 至 99 的整数。").font(.caption).foregroundStyle(.red)
                        }
                        Divider()
                        rangePicker
                        Divider()
                        paperControls
                        Divider()
                        outputControls
                    }
                    .disabled(session.profile == nil)
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 18)
                .disabled(session.locked)
            }
            Divider()
            submission
        }
        .background(Color(nsColor: .controlBackgroundColor))
    }

    @ViewBuilder private var printerPicker: some View {
        if let error = session.configError {
            VStack(alignment: .leading, spacing: 8) {
                Label("无法载入打印机", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
                Text(error).font(.callout).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("打开设置…", action: session.showSettings)
                    Button("重新载入", action: session.reloadConfiguration)
                }
            }
        } else if session.profiles.isEmpty {
            ProgressView().controlSize(.small).frame(maxWidth: .infinity)
        } else {
            Menu {
                ForEach(session.profiles) { profile in
                    Button {
                        session.setPrinter(profile.id)
                    } label: {
                        if profile.id == session.printer {
                            Label("\(profile.queue) · \(profile.id)", systemImage: "checkmark")
                        } else {
                            Text("\(profile.queue) · \(profile.id)")
                        }
                    }
                }
                Divider()
                Button("重新载入设置", action: session.reloadConfiguration)
                Button("管理打印机…", action: session.showSettings)
            } label: {
                HStack(spacing: 11) {
                    Image(systemName: "printer.fill")
                        .font(.system(size: 21)).foregroundStyle(Color.accentColor)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(session.profile?.queue ?? "选择打印机")
                            .fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                        if !session.printer.isEmpty {
                            Text(session.printer).foregroundStyle(.secondary).font(.caption)
                                .lineLimit(1).truncationMode(.middle)
                        }
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.up.chevron.down").font(.caption).foregroundStyle(.secondary)
                }
                .padding(.horizontal, 12)
                .frame(maxWidth: .infinity, minHeight: 56, alignment: .leading)
                .background(Color(nsColor: .controlColor).opacity(0.65), in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.secondary.opacity(0.2)))
                .contentShape(Rectangle())
            }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
            .help("选择打印机配置")
        }
    }

    private var rangePicker: some View {
        VStack(alignment: .leading, spacing: 9) {
            labeled("打印范围") {
                Picker("打印范围", selection: $session.mode) {
                    ForEach(PageMode.allCases, id: \.self) { mode in Text(mode.rawValue).tag(mode) }
                }
                .labelsHidden()
            }
            if session.mode == .custom {
                TextField("例如 1, 3-5", text: $session.range)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("指定页码")
            }
            if let error = session.rangeError {
                Text(error).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            } else if session.mode == .custom && session.documents.count > 1 {
                Text("按左侧连续页码选择").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var paperControls: some View {
        VStack(alignment: .leading, spacing: 15) {
            HStack {
                Text("纸张")
                Spacer()
                Text("A4").fontWeight(.medium)
                Text(session.displayPage?.landscape == true ? "297 × 210 mm" : "210 × 297 mm")
                    .foregroundStyle(.secondary).monospacedDigit()
            }
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("纸张方向")
                    Spacer()
                    if session.layout.orientation == "auto", let page = session.displayPage, !session.busyPreview {
                        Text(page.landscape ? "本页横向" : "本页纵向")
                            .foregroundStyle(.secondary).font(.callout)
                    }
                }
                Picker("纸张方向", selection: $session.layout.orientation) {
                    Text("自动").tag("auto")
                    Text("纵向").tag("portrait")
                    Text("横向").tag("landscape")
                }
                .pickerStyle(.segmented).labelsHidden()
            }
            labeled("每面页数") {
                Picker("每面页数", selection: $session.perSide) {
                    Text("1 页").tag(1)
                    Text("2 页").tag(2)
                    Text("4 页").tag(4)
                }
                .labelsHidden()
            }
            labeled("缩放") {
                Picker("缩放", selection: $session.layout.scale) {
                    Text("适合纸张").tag("fit")
                    Text("仅缩小").tag("original")
                }
                .labelsHidden()
            }
            HStack {
                Text("页边距")
                Spacer()
                TextField("10", text: $session.marginText)
                    .frame(width: 62).multilineTextAlignment(.trailing).monospacedDigit()
                    .accessibilityLabel("页边距，单位毫米")
                    .focused($editingMargin)
                    .onSubmit { editingMargin = false }
                    .onChange(of: editingMargin) { _, editing in
                        if !editing && !session.invalidMargin { session.marginDraft = nil }
                    }
                Text("mm").foregroundStyle(.secondary)
                Stepper("调整页边距", value: Binding(get: { session.layout.marginMM }, set: { value in
                    session.marginDraft = nil
                    session.layout.marginMM = value
                }), in: 0...104.99, step: 1)
                .labelsHidden()
            }
            if session.invalidMargin {
                Text("页边距应为 0 至 105 mm 之间的数值，不含 105。")
                    .font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
            DisclosureGroup("高级排版", isExpanded: $advanced) {
                VStack(alignment: .leading, spacing: 10) {
                    Toggle("识别内容并居中", isOn: $session.layout.detectContent)
                    Toggle("按内容去除外围白边", isOn: $session.layout.autoCrop)
                    Toggle("允许放大小图", isOn: $session.layout.allowUpscale)
                        .disabled(session.layout.scale == "original")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 8)
            }
        }
    }

    private var outputControls: some View {
        VStack(alignment: .leading, spacing: 14) {
            labeled("单双面") {
                Picker("单双面", selection: $session.duplex) {
                    Text("单面打印").tag("simplex")
                    Text("双面 · 长边翻转").tag("long")
                    Text("双面 · 短边翻转").tag("short")
                }
                .labelsHidden()
            }
            if session.duplex != "simplex" {
                Text("按所选页序配对，可跨文件。方向不同时另起一张。")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            labeled("色彩") {
                Picker("色彩", selection: $session.color) {
                    Text("打印机默认").tag("auto")
                    Text("彩色").tag("color")
                    Text("黑白").tag("gray")
                }
                .labelsHidden()
            }
        }
    }

    private func labeled<Control: View>(_ title: String, @ViewBuilder control: () -> Control) -> some View {
        HStack {
            Text(title)
            Spacer()
            control().frame(width: 169, alignment: .trailing)
        }
    }

    private var submission: some View {
        VStack(spacing: 12) {
            HStack {
                if session.ready && !session.composing && session.compositionError == nil {
                    Text("已选 \(session.chosen.count) / \(session.pageCount) 页")
                    Spacer()
                    if (1...99).contains(session.copies) {
                        Text("共 \(session.sheetCount * session.copies) 张纸").fontWeight(.medium)
                    }
                } else {
                    Text(summaryText).foregroundStyle(.secondary)
                    Spacer()
                    if !session.sidebar && session.documents.contains(where: { $0.failure != nil }) {
                        Button("查看") { session.sidebar = true }.buttonStyle(.link)
                    }
                }
            }
            .font(.callout).monospacedDigit()
            Button(action: session.reviewSelection) {
                HStack(spacing: 8) {
                    if session.sending || session.exporting {
                        ProgressView().controlSize(.small)
                        Text(session.sending ? "正在提交并核验…" : "正在导出…")
                    } else {
                        Image(systemName: "printer.fill")
                        Text("打印…")
                    }
                }
                .font(.system(size: 15, weight: .semibold))
                .frame(maxWidth: .infinity, minHeight: 30)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(!session.canPrint)
            .help("核对每张纸的正反面和份数后再发送 (⌘P)")
        }
        .padding(18)
    }

    private var summaryText: String {
        if session.composing { return "正在合并页面…" }
        if let error = session.compositionError { return error }
        if session.rendering { return "正在生成预览…" }
        if session.documents.contains(where: { $0.failure != nil }) { return "请重试或移除预览失败的文件" }
        if session.profile == nil { return "请选择打印机" }
        return "等待添加文件"
    }
}

private struct CountPicker: View {
    @Binding var value: Int
    var body: some View {
        HStack(spacing: 0) {
            Button { value -= 1 } label: {
                Image(systemName: "minus").frame(width: 30, height: 26).contentShape(Rectangle())
            }
            .disabled(value <= 1).accessibilityLabel("减少份数")
            Divider().frame(height: 16)
            TextField("份数", text: Binding(get: { value == 0 ? "" : String(value) }, set: { input in
                value = input.allSatisfy(\.isNumber) ? (Int(input) ?? 0) : 0
            }))
            .textFieldStyle(.plain).multilineTextAlignment(.center)
            .monospacedDigit().fontWeight(.medium).frame(width: 42)
            .accessibilityLabel("打印份数")
            Divider().frame(height: 16)
            Button { value += 1 } label: {
                Image(systemName: "plus").frame(width: 30, height: 26).contentShape(Rectangle())
            }
            .disabled(value >= 99).accessibilityLabel("增加份数")
        }
        .buttonStyle(.plain)
        .overlay(RoundedRectangle(cornerRadius: 7).stroke(Color.secondary.opacity(0.25)))
    }
}
