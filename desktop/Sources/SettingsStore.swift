import CryptoKit
import Darwin
import Foundation

// The user chose a portable file with the key and sealed passwords together.
// File permissions protect access. Possession of the entire file allows decryption.
private struct SettingsFile: Codable {
    let version: Int
    let preferences: Preferences
    let key: Data
    let passwords: [String: PasswordRecord]
}

// Keep malformed values present but unreadable. A damaged password must not
// prevent editing the other printer settings or replacing this password.
private struct PasswordRecord: Codable {
    let data: Data

    init(_ data: Data) { self.data = data }

    init(from decoder: Decoder) throws {
        let field = try decoder.singleValueContainer()
        data = (try? field.decode(Data.self)) ?? Data()
    }

    func encode(to encoder: Encoder) throws {
        var field = encoder.singleValueContainer()
        try field.encode(data)
    }
}

enum StoredPassword {
    case missing, saved, unreadable
}

struct SettingsSnapshot: Identifiable {
    let id = UUID()
    let preferences: Preferences
    let revision: Data?
    fileprivate let key: Data
    fileprivate let passwords: [String: Data]

    var savedPasswords: Set<UUID> { Set(passwords.keys.compactMap(UUID.init(uuidString:))) }

    func password(for id: UUID) throws -> String? {
        guard let encrypted = passwords[id.uuidString] else { return nil }
        do {
            let box = try AES.GCM.SealedBox(combined: encrypted)
            let bytes = try AES.GCM.open(box, using: SymmetricKey(data: key),
                                         authenticating: Data(id.uuidString.utf8))
            guard let text = String(data: bytes, encoding: .utf8), !text.isEmpty else {
                throw PrintError("密码内容为空。")
            }
            return text
        } catch {
            throw PrintError("无法读取已保存的密码，请在设置中重新输入。")
        }
    }

    func passwordState(for id: UUID) -> StoredPassword {
        guard passwords[id.uuidString] != nil else { return .missing }
        return (try? password(for: id)) != nil ? .saved : .unreadable
    }

    func selected(_ name: String) throws -> PrinterSettings {
        guard let printer = preferences.printers.first(where: { $0.name == name }) else {
            throw PrintError("打印机已更改，请重新选择。")
        }
        return printer
    }

    func relay(for device: PrinterSettings) throws -> RelaySettings {
        guard !device.host.isEmpty, !device.user.isEmpty, !device.queue.isEmpty, !device.directory.isEmpty,
              let secret = try password(for: device.id) else {
            throw PrintError("请在设置中补全中转机、账号、密码、打印队列和中转目录。")
        }
        return RelaySettings(host: device.host, port: device.port, user: device.user, password: secret,
                             hostKeySHA256: device.hostKeySHA256.isEmpty ? nil : device.hostKeySHA256,
                             directory: device.directory, queue: device.queue, timeout: device.timeout)
    }
}

struct SettingsStore {
    let url: URL

    static var application: SettingsStore {
        let fm = FileManager.default
        let folder = Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("config", isDirectory: true)
        var directory: ObjCBool = false
        if fm.fileExists(atPath: folder.path, isDirectory: &directory), directory.boolValue {
            return SettingsStore(url: folder.appendingPathComponent("config.json"))
        }
        let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return SettingsStore(url: support.appendingPathComponent("Print Bridge/config.json"))
    }

    private func bytes() throws -> Data? {
        do {
            let info = try FileManager.default.attributesOfItem(atPath: url.path)
            guard info[.type] as? FileAttributeType == .typeRegular,
                  (info[.ownerAccountID] as? NSNumber)?.uint32Value == getuid(),
                  let mode = (info[.posixPermissions] as? NSNumber)?.uint16Value,
                  mode & 0o077 == 0 else {
                throw PrintError("设置文件应仅由当前用户读写，请检查文件权限。")
            }
            return try Data(contentsOf: url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return nil
        }
    }

    func load() throws -> SettingsSnapshot {
        guard let data = try bytes() else {
            return SettingsSnapshot(preferences: Preferences(), revision: nil, key: Data(), passwords: [:])
        }
        guard let file = try? JSONDecoder().decode(SettingsFile.self, from: data),
              file.version == 1, file.key.count == 32,
              Set(file.passwords.keys).isSubset(of: Set(file.preferences.printers.map { $0.id.uuidString }))
        else { throw PrintError("设置文件不完整或版本不匹配。已保留原文件，请检查后重新载入。") }
        try Self.validate(file.preferences)
        return SettingsSnapshot(preferences: file.preferences, revision: Data(SHA256.hash(data: data)),
                                key: file.key, passwords: file.passwords.mapValues(\.data))
    }

    func checkRevision(_ revision: Data?) throws {
        guard try bytes().map({ Data(SHA256.hash(data: $0)) }) == revision else {
            throw PrintError("打印设置已更改，请重新载入并核对目标打印机。")
        }
    }

    @discardableResult
    func save(_ preferences: Preferences, replacing old: SettingsSnapshot,
              passwords: [UUID: String]) throws -> SettingsSnapshot {
        try Self.validate(preferences)
        let folder = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let fd = open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard fd >= 0 else { throw PrintError("请检查本机设置目录的访问权限。") }
        defer { close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw PrintError("另一个窗口正在保存设置，请稍后再试。") }
        try checkRevision(old.revision)
        let key = SymmetricKey(size: .bits256)
        var sealed: [String: Data] = [:]
        for printer in preferences.printers {
            let newPassword = passwords[printer.id] ?? ""
            let password: String
            if !newPassword.isEmpty {
                guard !printer.host.isEmpty, !printer.user.isEmpty else {
                    throw PrintError("保存密码前请先填写中转主机和用户名。")
                }
                password = newPassword
            } else if printer.host.isEmpty && printer.user.isEmpty {
                continue
            } else if let previous = try old.password(for: printer.id) {
                guard let oldDevice = old.preferences.printers.first(where: { $0.id == printer.id }),
                      oldDevice.sameLogin(as: printer) else {
                    throw PrintError("中转地址、端口或账号已变更，请为新连接重新输入密码。")
                }
                password = previous
            } else { continue }
            guard !password.utf8.contains(0) else { throw PrintError("密码格式无效。") }
            let id = printer.id.uuidString
            let box = try AES.GCM.seal(Data(password.utf8), using: key, authenticating: Data(id.utf8))
            guard let bytes = box.combined else { throw PrintError("密码加密失败。") }
            sealed[id] = bytes
        }
        let file = SettingsFile(version: 1, preferences: preferences, key: key.withUnsafeBytes { Data($0) },
                                passwords: sealed.mapValues(PasswordRecord.init))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(file)
        let tmp = try makePrivateFolder(in: folder, prefix: ".saving-")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let staged = SettingsStore(url: tmp.appendingPathComponent("settings"))
        try data.write(to: staged.url, options: .withoutOverwriting)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: staged.url.path)
        let verified = try staged.load()
        guard verified.preferences == preferences && verified.passwords == sealed else {
            throw PrintError("设置写入校验失败。")
        }
        for id in verified.savedPasswords { _ = try verified.password(for: id) }
        try checkRevision(old.revision)
        guard rename(staged.url.path, url.path) == 0 else { throw PrintError("无法保存客户端设置。") }
        return verified
    }

    private static func validate(_ settings: Preferences) throws {
        let printers = settings.printers
        let ids = Set(printers.map(\.id))
        guard ids.count == printers.count, Set(printers.map { $0.name.lowercased() }).count == printers.count else {
            throw PrintError("打印机名称不能重复。")
        }
        guard settings.defaultID.map(ids.contains) ?? printers.isEmpty else { throw PrintError("请选择默认打印机。") }
        for p in printers {
            let fields = [p.name, p.host, p.user, p.directory, p.queue, p.baseURL, p.historyPath, p.hostKeySHA256]
            guard !p.name.trimmingCharacters(in: .whitespaces).isEmpty,
                  !fields.contains(where: { $0.rangeOfCharacter(from: .controlCharacters) != nil }) else {
                throw PrintError("请填写打印机名称，并去除换行和控制字符。")
            }
            guard (1...65535).contains(p.port), (1...3600).contains(p.timeout) else {
                throw PrintError("端口允许 1 至 65535，超时时间允许 1 至 3600 秒。")
            }
            if !p.baseURL.isEmpty {
                guard let url = URLComponents(string: p.baseURL), ["http", "https"].contains(url.scheme?.lowercased()),
                      url.host?.isEmpty == false, url.user == nil, url.password == nil,
                      url.query == nil, url.fragment == nil, p.historyPath.hasPrefix("/"),
                      !p.historyPath.hasPrefix("//"), let history = URLComponents(string: p.historyPath),
                      history.scheme == nil, history.host == nil, history.fragment == nil, !history.path.isEmpty else {
                    throw PrintError("请填写有效的设备 HTTP 或 HTTPS 地址，以及以 / 开头的历史路径。")
                }
            }
            guard p.hostKeySHA256.isEmpty ||
                  p.hostKeySHA256.range(of: #"^SHA256:[A-Za-z0-9+/]{43}=?$"#, options: .regularExpression) != nil else {
                throw PrintError("主机指纹应使用 SHA256 格式。")
            }
            let opt = p.raster
            guard (1...100).contains(opt.jpegQuality), (36...1200).contains(opt.dpi),
                  (100...5000).contains(opt.canvasWidth), (101...7500).contains(opt.canvasHeight),
                  abs(Double(opt.canvasWidth) / Double(opt.canvasHeight) - 210 / 297.0) < 0.01,
                  opt.maxWidth >= 0, opt.maxHeight >= 0 else {
                throw PrintError("请检查分辨率、JPEG 质量和 A4 画布尺寸。")
            }
            guard (0..<105).contains(p.layout.marginMM), ["auto", "portrait", "landscape"].contains(p.layout.orientation),
                  ["fit", "original"].contains(p.layout.scale) else { throw PrintError("请检查方向、边距和缩放设置。") }
        }
    }
}
