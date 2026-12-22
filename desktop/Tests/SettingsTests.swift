import Foundation

@main
struct SettingsTests {
    static func run() throws {
        let files = FileManager.default
        let root = try makePrivateFolder(in: URL(fileURLWithPath: ProcessInfo.processInfo.environment["TMPDIR"]!), prefix: "settings-")
        defer { try? files.removeItem(at: root) }
        let store = SettingsStore(url: root.appendingPathComponent("folder/config.json"))
        let initial = try store.load()
        precondition(initial.preferences.printers.isEmpty)
        var a = PrinterSettings(name: "Office", queue: "Office PCL", host: "test.invalid", user: "sample",
                                directory: "C:\\Temporary Files")
        let b = PrinterSettings(name: "仅预览")
        let prefs = Preferences(printers: [a, b], defaultID: a.id)
        let secret = UUID().uuidString + " test-中文-✓"
        do {
            try store.save(prefs, replacing: initial, passwords: [b.id: secret])
            fatalError("accepted a password without a relay or user")
        } catch is PrintError {}
        var invalid = prefs
        invalid.printers[0].baseURL = "https://history.invalid"
        invalid.printers[0].historyPath = "/device#fragment"
        do {
            try store.save(invalid, replacing: initial, passwords: [:])
            fatalError("accepted a history path with an ignored fragment")
        } catch is PrintError {}
        let s1 = try store.save(prefs, replacing: initial, passwords: [a.id: secret])
        let data = try Data(contentsOf: store.url)
        precondition(!String(decoding: data, as: UTF8.self).contains(secret))
        let stored = try store.load()
        let p = try stored.password(for: a.id)
        precondition(p == secret && s1.savedPasswords == [a.id] && s1.preferences == prefs)
        let mode = try files.attributesOfItem(atPath: store.url.path)[.posixPermissions] as? NSNumber
        precondition(mode?.intValue == 0o600)
        do {
            try store.save(prefs, replacing: initial, passwords: [:])
            fatalError("overwrote another revision")
        } catch is PrintError {}
        let s2 = try store.save(prefs, replacing: s1, passwords: [:])
        let p2 = try s2.password(for: a.id)
        precondition(s2.revision != s1.revision && p2 == secret)
        a.host = "different.invalid"
        let edited = Preferences(printers: [a, b], defaultID: b.id)
        do {
            try store.save(edited, replacing: s2, passwords: [:])
            fatalError("reused an old password on a different relay")
        } catch is PrintError {}
        let replacement = UUID().uuidString
        let s3 = try store.save(edited, replacing: s2, passwords: [a.id: replacement])
        let p3 = try s3.password(for: a.id)
        precondition(p3 == replacement && s3.preferences.defaultID == b.id)
        let withoutA = Preferences(printers: [b], defaultID: b.id)
        let s4 = try store.save(withoutA, replacing: s3, passwords: [:])
        precondition(s4.savedPasswords.isEmpty)
        let s5 = try store.save(Preferences(), replacing: s4, passwords: [:])
        precondition(s5.preferences.printers.isEmpty)
        var object = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        object["key"] = Data(repeating: 0, count: 32).base64EncodedString()
        let bad = try JSONSerialization.data(withJSONObject: object)
        try bad.write(to: store.url)
        do {
            _ = try store.load().password(for: a.id)
            fatalError("accepted an incorrect encryption key")
        } catch is PrintError {}
        do {
            try store.checkRevision(s1.revision)
            fatalError("stale revision accepted")
        } catch is PrintError {}
        try files.setAttributes([.posixPermissions: 0o644], ofItemAtPath: store.url.path)
        do {
            _ = try store.load()
            fatalError("accepted unsafe file permissions")
        } catch is PrintError {}
        try testPortableStorage(in: root)
        print("SettingsTests passed")
    }

    private static func testPortableStorage(in root: URL) throws {
        let first = PrinterSettings(name: "一号", queue: "Main", host: "relay-a.invalid", user: "one", directory: "D:\\Pages")
        let second = PrinterSettings(name: "二号", queue: "Backup", host: "relay-b.invalid", user: "two", directory: "D:\\Pages")
        let prefs = Preferences(printers: [first, second], defaultID: first.id)
        let a = UUID().uuidString + " 密码", b = UUID().uuidString
        let store = SettingsStore(url: root.appendingPathComponent("portable/config.json"))
        try store.save(prefs, replacing: store.load(), passwords: [first.id: a, second.id: b])
        let files = FileManager.default
        let siblings = try files.contentsOfDirectory(atPath: store.url.deletingLastPathComponent().path)
        precondition(siblings == ["config.json"])
        let data = try Data(contentsOf: store.url)
        precondition(!data.contains(Data(a.utf8)) && !data.contains(Data(b.utf8)))
        let original = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        let key = Data(base64Encoded: original["key"] as! String)
        let passwords = original["passwords"] as! [String: String]
        precondition(key?.count == 32 && passwords.count == 2)

        // Restore from the single file, without the original folder or an external key.
        let copy = SettingsStore(url: root.appendingPathComponent("restored.json"))
        try files.copyItem(at: store.url, to: copy.url)
        try files.removeItem(at: store.url.deletingLastPathComponent())
        let restored = try copy.load()
        let restoredA = try restored.relay(for: first).password
        let restoredB = try restored.relay(for: second).password
        precondition(restoredA == a && restoredB == b && restored.preferences == prefs)

        // A malformed entry must not lock the user out of the settings UI,
        // other printers, or the ability to replace just that entry.
        let damaged = SettingsStore(url: root.appendingPathComponent("damaged.json"))
        try files.copyItem(at: copy.url, to: damaged.url)
        for malformed in ["broken base64!", NSNull(), 123, ["invalid"]] as [Any] {
            var record = original
            var records: [String: Any] = passwords
            records[second.id.uuidString] = malformed
            record["passwords"] = records
            try JSONSerialization.data(withJSONObject: record).write(to: damaged.url)
            let snapshot = try damaged.load()
            let unaffected = try snapshot.relay(for: first)
            precondition(snapshot.preferences == prefs && unaffected.password == a)
            precondition(snapshot.passwordState(for: second.id) == .unreadable)
            let repaired = try damaged.save(prefs, replacing: snapshot, passwords: [second.id: b])
            let firstValue = try repaired.relay(for: first).password
            let secondValue = try repaired.relay(for: second).password
            precondition(firstValue == a && secondValue == b)
        }

        var newPort = prefs, newUser = prefs
        newPort.printers[0].port = 2222
        newUser.printers[0].user = "other"
        for moved in [newPort, newUser] {
            do {
                try copy.save(moved, replacing: restored, passwords: [:])
                fatalError("retained a password for a different SSH port or account")
            } catch is PrintError {}
        }
        var renamed = prefs
        renamed.printers[0].name = "已重命名"
        let updated = try copy.save(renamed, replacing: restored, passwords: [second.id: a])
        let retained = try updated.password(for: first.id)
        let replaced = try updated.password(for: second.id)
        let next = try JSONSerialization.jsonObject(with: Data(contentsOf: copy.url)) as! [String: Any]
        let nextPasswords = next["passwords"] as! [String: String]
        precondition(retained == a && replaced == a && next["key"] as? String != original["key"] as? String)
        precondition(nextPasswords[first.id.uuidString] != nextPasswords[second.id.uuidString])
        var disconnected = renamed
        disconnected.printers[0].host = ""
        disconnected.printers[0].user = ""
        let offline = try copy.save(disconnected, replacing: updated, passwords: [:])
        precondition(offline.savedPasswords == [second.id])
    }

    static func main() throws { try run() }
}
