import SwiftUI

struct SettingsView: View {
    private let save: (Preferences, [UUID: String]) throws -> Void
    private let cancel: () -> Void

    @State private var printers: [PrinterDraft]
    @State private var defaultID: UUID?
    @State private var selection: UUID?
    @State private var page = SettingsPage.connection
    @State private var confirmingRemoval = false
    @State private var errorMessage: String?

    init(snapshot: SettingsSnapshot, activeID: UUID?,
         save: @escaping (Preferences, [UUID: String]) throws -> Void,
         cancel: @escaping () -> Void) {
        let preferences = snapshot.preferences
        self.save = save
        self.cancel = cancel
        _printers = State(initialValue: preferences.printers.map {
            PrinterDraft($0, storedPassword: snapshot.passwordState(for: $0.id))
        })
        _defaultID = State(initialValue: preferences.defaultID)
        _selection = State(initialValue: preferences.selection(preferring: activeID)?.id)
    }

    private var selected: PrinterDraft? {
        printers.first { $0.id == selection }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                sidebar.frame(width: 204)
                Divider()
                if let selected {
                    PrinterEditor(draft: selected, page: $page)
                        .id(selected.id)
                } else {
                    ContentUnavailableView {
                        Label(printers.isEmpty ? "尚未添加打印机" : "请选择打印机", systemImage: "printer")
                    } description: {
                        Text("仅在本机预览时，可以不设置连接。")
                    } actions: {
                        Button("添加打印机", action: addPrinter)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            Divider()
            HStack(spacing: 12) {
                if let errorMessage {
                    Label(errorMessage, systemImage: "exclamationmark.circle.fill")
                        .font(.callout).foregroundStyle(.red).lineLimit(3)
                        .help(errorMessage)
                }
                Spacer(minLength: 0)
                Button("取消", action: cancel).keyboardShortcut(.cancelAction)
                Button("保存", action: saveChanges).keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 20)
            .frame(height: 62)
        }
        .frame(width: 720, height: 552)
        .alert("删除打印机？", isPresented: $confirmingRemoval, presenting: selected) { printer in
            Button("删除", role: .destructive) { removePrinter(printer.id) }
            Button("取消", role: .cancel) {}
        } message: { printer in
            Text("保存后将移除“\(printer.displayName)”的设置和密码。")
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("打印机").font(.headline).padding(.horizontal, 16).frame(height: 48)
            ScrollViewReader { proxy in
                List(printers, selection: $selection) { printer in
                    HStack(spacing: 6) {
                        Label(printer.displayName, systemImage: "printer")
                            .lineLimit(1).truncationMode(.middle)
                        if printer.id == defaultID {
                            Spacer(minLength: 0)
                            Text("默认").font(.caption).fixedSize()
                        }
                    }
                    .tag(printer.id)
                }
                .listStyle(.sidebar)
                .scrollContentBackground(.hidden)
                .onChange(of: selection, initial: true) { _, id in
                    if let id { proxy.scrollTo(id) }
                }
            }
            Divider()
            HStack(spacing: 12) {
                Button("添加打印机", systemImage: "plus", action: addPrinter)
                    .labelStyle(.iconOnly).help("添加打印机")
                Button("删除打印机", systemImage: "minus") { confirmingRemoval = true }
                    .labelStyle(.iconOnly).help("删除所选打印机").disabled(selected == nil)
                Spacer()
                Button("设为默认") { defaultID = selection }
                    .disabled(selected == nil || selection == defaultID)
            }
            .buttonStyle(.borderless)
            .padding(.horizontal, 16)
            .frame(height: 42)
        }
        .background(.bar)
    }

    private func addPrinter() {
        var printer = PrinterSettings()
        let names = Set(printers.map { $0.settings.name })
        printer.name = "新打印机"
        var suffix = 2
        while names.contains(printer.name) {
            printer.name = "新打印机 \(suffix)"
            suffix += 1
        }
        printers.append(PrinterDraft(printer))
        if defaultID == nil { defaultID = printer.id }
        selection = printer.id
        page = .connection
        errorMessage = nil
    }

    private func removePrinter(_ id: UUID) {
        guard let index = printers.firstIndex(where: { $0.id == id }) else { return }
        printers.remove(at: index)
        selection = printers.indices.contains(index) ? printers[index].id : printers.last?.id
        if defaultID == id { defaultID = selection }
        errorMessage = nil
    }

    private func saveChanges() {
        var preferences = Preferences()
        preferences.defaultID = defaultID
        var passwords: [UUID: String] = [:]
        for printer in printers {
            do {
                let settings = try printer.resolved()
                if printer.password.isEmpty && !printer.clearsPassword && printer.storedPassword != .missing &&
                    (printer.storedPassword == .unreadable || !printer.original.sameLogin(as: settings)) {
                    selection = printer.id
                    page = .connection
                    errorMessage = printer.storedPassword == .unreadable
                        ? "无法读取此打印机已保存的密码，请重新输入。"
                        : "中转地址、端口或账号已更改，请输入新连接的密码。"
                    return
                }
                preferences.printers.append(settings)
            } catch let issue as NumberIssue {
                selection = printer.id
                page = issue.page
                errorMessage = issue.message
                return
            } catch {
                errorMessage = "请检查打印机的数值设置。"
                return
            }
            if !printer.password.isEmpty { passwords[printer.id] = printer.password }
        }
        do {
            try save(preferences, passwords)
        } catch {
            // Only show user-facing validation messages, never underlying system diagnostics.
            if let message = (error as? PrintError)?.message,
               !passwords.values.contains(where: { message.contains($0) }) {
                errorMessage = message
            } else {
                errorMessage = "无法保存打印机设置，请检查输入后重试。"
            }
        }
    }
}

private enum SettingsPage: String, CaseIterable {
    case connection = "连接"
    case history = "作业核验"
    case layout = "默认排版"
    case raster = "渲染"
}

private struct NumberIssue: Error {
    let page: SettingsPage
    let message: String
}

// Keep partial numeric input across page and printer switches until the user saves.
@Observable private final class PrinterDraft: Identifiable {
    let original: PrinterSettings
    let storedPassword: StoredPassword
    var settings: PrinterSettings
    var clearsPassword: Bool {
        storedPassword != .missing && settings.host.isEmpty && settings.user.isEmpty && password.isEmpty
    }
    var passwordPrompt: String {
        if clearsPassword { return "保存时移除原密码" }
        switch storedPassword {
        case .missing: return "输入密码"
        case .unreadable: return "已保存的密码无法读取，请重新输入"
        case .saved:
            return settings.host == original.host && settings.user == original.user &&
                Int(port.trimmingCharacters(in: .whitespacesAndNewlines)) == original.port
                ? "已保存，留空保持不变" : "连接已更改，请重新输入"
        }
    }
    var id: UUID { settings.id }
    var displayName: String {
        settings.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "未命名打印机" : settings.name
    }
    var password = ""
    var port: String
    var timeout: String
    var margin: String
    var dpi: String
    var maxWidth: String
    var maxHeight: String
    var canvasWidth: String
    var canvasHeight: String
    var jpegQuality: String

    init(_ printer: PrinterSettings, storedPassword: StoredPassword = .missing) {
        original = printer
        self.storedPassword = storedPassword
        settings = printer
        port = String(printer.port)
        timeout = String(printer.timeout)
        margin = String(printer.layout.marginMM)
        dpi = String(printer.raster.dpi)
        maxWidth = String(printer.raster.maxWidth)
        maxHeight = String(printer.raster.maxHeight)
        canvasWidth = String(printer.raster.canvasWidth)
        canvasHeight = String(printer.raster.canvasHeight)
        jpegQuality = String(printer.raster.jpegQuality)
    }

    func resolved() throws -> PrinterSettings {
        func integer(_ text: String, _ label: String, on page: SettingsPage) throws -> Int {
            guard let value = Int(text.trimmingCharacters(in: .whitespacesAndNewlines)) else {
                throw NumberIssue(page: page, message: "\(label)请输入整数。")
            }
            return value
        }
        var result = settings
        result.port = try integer(port, "端口", on: .connection)
        result.timeout = try integer(timeout, "超时时间", on: .connection)
        let decimal = margin.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: ",", with: ".")
        guard let millimeters = Double(decimal), millimeters.isFinite else {
            throw NumberIssue(page: .layout, message: "请输入有效的页边距，单位为毫米。")
        }
        result.layout.marginMM = millimeters
        result.raster.dpi = try integer(dpi, "分辨率", on: .raster)
        result.raster.maxWidth = try integer(maxWidth, "最大宽度", on: .raster)
        result.raster.maxHeight = try integer(maxHeight, "最大高度", on: .raster)
        result.raster.canvasWidth = try integer(canvasWidth, "画布宽度", on: .raster)
        result.raster.canvasHeight = try integer(canvasHeight, "画布高度", on: .raster)
        result.raster.jpegQuality = try integer(jpegQuality, "JPEG 质量", on: .raster)
        return result
    }
}

private struct PrinterEditor: View {
    @Bindable var draft: PrinterDraft
    @Binding var page: SettingsPage

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 14) {
                LabeledContent("名称") {
                    TextField("打印机名称", text: $draft.settings.name)
                        .textFieldStyle(.roundedBorder)
                }
                Picker("设置类别", selection: $page) {
                    ForEach(SettingsPage.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .labelsHidden().pickerStyle(.segmented)
            }
            .padding(.horizontal, 20).padding(.top, 18)
            Form {
                switch page {
                case .connection: connection
                case .history: history
                case .layout: layout
                case .raster: raster
                }
            }
            .formStyle(.grouped)
            .id(page)
        }
    }

    private var connection: some View {
        Group {
            Section {
                TextField("Windows 主机", text: $draft.settings.host, prompt: Text("主机名或 IP 地址"))
                TextField("端口", text: $draft.port)
                TextField("用户名", text: $draft.settings.user)
                SecureField("密码", text: $draft.password, prompt: Text(draft.passwordPrompt))
            } footer: {
                if draft.clearsPassword {
                    Text("已清空主机和用户名。保存时将一并移除此打印机的密码。").foregroundStyle(.orange)
                }
                Text("密码密文和密钥保存在同一文件中，能读取该文件的人可以还原密码。")
            }
            Section {
                TextField("打印队列", text: $draft.settings.queue, prompt: Text("Windows 队列名称"))
                TextField("远端目录", text: $draft.settings.directory)
                TextField("超时时间（秒）", text: $draft.timeout)
                TextField("主机指纹", text: $draft.settings.hostKeySHA256, prompt: Text("SHA256:…（可选）"))
            } footer: {
                Text("只在本机预览时，可以留空连接信息。")
            }
        }
    }

    private var history: some View {
        Section {
            TextField("核验 URL", text: $draft.settings.baseURL, prompt: Text("打印机管理页面的根地址"))
            TextField("历史路径", text: $draft.settings.historyPath)
        } header: {
            Text("打印机作业历史")
        } footer: {
            Text("填写打印机的 HTTP 或 HTTPS 根地址，历史路径以 / 开头。")
        }
    }

    private var layout: some View {
        Group {
            Section {
                Picker("纸张方向", selection: $draft.settings.layout.orientation) {
                    Text("自动").tag("auto")
                    Text("纵向").tag("portrait")
                    Text("横向").tag("landscape")
                }
                Picker("缩放", selection: $draft.settings.layout.scale) {
                    Text("适合纸张").tag("fit")
                    Text("仅缩小").tag("original")
                }
                TextField("页边距（毫米）", text: $draft.margin)
            }
            Section {
                Toggle("识别内容并居中", isOn: $draft.settings.layout.detectContent)
                Toggle("按内容去除外围白边", isOn: $draft.settings.layout.autoCrop)
                Toggle("允许放大小图", isOn: $draft.settings.layout.allowUpscale)
                    .disabled(draft.settings.layout.scale == "original")
            }
        }
    }

    private var raster: some View {
        Group {
            Section {
                TextField("分辨率（DPI）", text: $draft.dpi, prompt: Text("36 至 1200"))
                TextField("JPEG 质量", text: $draft.jpegQuality, prompt: Text("1 至 100"))
            }
            Section("图像上限（像素）") {
                TextField("最大宽度", text: $draft.maxWidth)
                TextField("最大高度", text: $draft.maxHeight)
            }
            Section("A4 画布尺寸（像素）") {
                TextField("画布宽度", text: $draft.canvasWidth)
                TextField("画布高度", text: $draft.canvasHeight)
            }
        }
    }
}
