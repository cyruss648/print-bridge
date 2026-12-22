import CLibSSH
import CryptoKit
import Darwin
import Foundation

private func check(_ condition: Bool, _ detail: String) throws {
    if !condition { throw PrintError(detail) }
}

private func expectFailure(_ part: String, risk: Bool = false, _ action: () throws -> Void) throws {
    do { try action() }
    catch let error as PrintError {
        try check(error.message.contains(part) && !error.message.contains("fixture-"), "错误内容不符合预期或泄露凭据")
        try check(error.message.contains("可能有不完整文件") == risk, "残留风险提示不符：\(part)")
        return
    }
    throw PrintError("应失败的操作成功了：\(part)")
}

// Ephemeral key, loopback-only port and synthetic messages. No shell, sshd,
// account lookup, external host files or real filesystem on the server side.
private final class Peer {
    let listener = socket(AF_INET, SOCK_STREAM, 0)
    let server = ssh_bind_new()!
    let port: Int
    let pubkey: String
    let pin: String
    let done = DispatchSemaphore(value: 0)
    var authCount = 0
    var deny = false
    var stall = false
    var transfer = FileServer()

    init() throws {
        var key: ssh_key?
        var exported: UnsafeMutablePointer<CChar>?
        var off: Int32 = 0
        try check(ssh_pki_generate_key(SSH_KEYTYPE_ED25519, nil, &key) == SSH_OK &&
                  ssh_bind_options_set(server, SSH_BIND_OPTIONS_PROCESS_CONFIG, &off) == SSH_OK &&
                  ssh_bind_options_set(server, SSH_BIND_OPTIONS_IMPORT_KEY, UnsafeRawPointer(key)) == SSH_OK &&
                  ssh_pki_export_pubkey_base64(key, &exported) == SSH_OK, "生成临时主机密钥失败")
        pubkey = String(cString: exported!)
        ssh_string_free_char(exported)
        let hash = SHA256.hash(data: Data(base64Encoded: pubkey)!)
        pin = "SHA256:" + Data(hash).base64EncodedString().dropLast()

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout.size(ofValue: addr))
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
        var size = socklen_t(addr.sin_len)
        let fd = listener
        let bound = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, size) == 0 && getsockname(fd, $0, &size) == 0
            }
        }
        try check(bound && listen(fd, 1) == 0, "无法绑定临时环回端口")
        port = Int(addr.sin_port.bigEndian)
    }

    deinit {
        Darwin.close(listener)
        ssh_bind_free(server)
    }

    func run(pin: String?, store: URL? = nil, auth: Int = 1,
             _ action: (SSHTransport) throws -> Void) throws {
        let options = RelaySettings(host: "127.0.0.1", port: port, user: "fixture-user", password: "fixture-" + UUID().uuidString,
                                    hostKeySHA256: pin, directory: #"D:\共享/页 文件\"#, queue: "", timeout: 1)
        try check(pin != nil || store != nil, "环回测试必须使用独立的信任配置")
        let transport = store.map { SSHTransport(settings: options, knownHosts: $0) } ?? SSHTransport(settings: options)
        DispatchQueue.global().async { [self] in
            defer { done.signal() }
            serve()
        }
        let result = Result { try action(transport) }
        transport.close()
        transport.close()
        try check(done.wait(timeout: .now() + 5) == .success, "环回会话未正常结束")
        try result.get()
        try check(authCount == auth, "SSH 验证顺序错误")
    }

    private func serve() {
        var pending = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
        guard poll(&pending, 1, 3000) > 0 else { return }
        let fd = accept(listener, nil, nil)
        guard fd >= 0 else { return }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, 4)
        if stall {
            var byte: UInt8 = 0
            while read(fd, &byte, 1) == 1 {}
            Darwin.close(fd)
            return
        }
        let session = ssh_new()!
        defer { ssh_disconnect(session); ssh_free(session) }
        var off: Int32 = 0
        var seconds = 3
        guard ssh_options_set(session, SSH_OPTIONS_PROCESS_CONFIG, &off) == SSH_OK,
              ssh_options_set(session, SSH_OPTIONS_TIMEOUT, &seconds) == SSH_OK,
              ssh_bind_accept_fd(server, session, fd) == SSH_OK,
              ssh_handle_key_exchange(session) == SSH_OK else { return }
        while let message = ssh_message_get(session) {
            defer { ssh_message_free(message) }
            switch ssh_message_type(message) {
            case Int32(SSH_REQUEST_SERVICE.rawValue):
                ssh_message_service_reply_success(message)
            case Int32(SSH_REQUEST_AUTH.rawValue):
                authCount += 1
                if deny { ssh_message_reply_default(message) }
                else { ssh_message_auth_reply_success(message, 0) }
            case Int32(SSH_REQUEST_CHANNEL_OPEN.rawValue):
                _ = ssh_message_channel_request_open_reply_accept(message)
            case Int32(SSH_REQUEST_CHANNEL.rawValue):
                let channel = ssh_message_channel_request_channel(message)!
                defer { ssh_channel_free(channel) }
                if let command = ssh_message_channel_request_command(message) {
                    let value = String(cString: command)
                    if value == "reject" { ssh_message_reply_default(message); continue }
                    if value == "no-ack" { return }
                    ssh_message_channel_request_reply_success(message)
                    reply(to: value, on: channel)
                    if value == "drop" { return }
                } else if let sub = ssh_message_channel_request_subsystem(message), String(cString: sub) == "sftp" {
                    ssh_message_channel_request_reply_success(message)
                    transfer.serve(channel)
                }
            default: ssh_message_reply_default(message)
            }
        }
    }

    private func reply(to command: String, on channel: ssh_channel) {
        var byte: UInt8 = 0
        guard ssh_channel_read_timeout(channel, &byte, 1, 0, 1500) <= 0,
              ssh_channel_is_eof(channel) != 0 else { return }
        _ = ssh_channel_write_stderr(channel, "fixture-stderr", 14)
        _ = ssh_channel_write(channel, "已收到", 9)
        if command == "drop" {
            ssh_blocking_flush(ssh_channel_get_session(channel), 500)
            return
        }
        if command == "stall" {
            for _ in 0..<40 {
                usleep(50000)
                if ssh_channel_write(channel, ".", 1) < 0 { break }
            }
            return
        }
        ssh_channel_send_eof(channel)
        switch command {
        case "signal": ssh_channel_request_send_exit_signal(channel, "TERM", 0, "", "")
        case "missing": break
        default: ssh_channel_request_send_exit_status(channel, command == "ok" ? 0 : 7)
        }
        ssh_channel_close(channel)
    }
}

// Minimal in-memory SFTP v3 responder. Only the client-side operations under
// test are accepted. A handle is the single byte "h".
private struct FileServer {
    private(set) var dirs = Set<String>()
    private(set) var files = [String: Data]()
    private(set) var removed = [String]()
    private var opened: String?

    private func read(_ channel: ssh_channel, _ count: Int) -> Data? {
        var data = Data(count: count)
        var offset = 0
        while offset < count {
            let n = data.withUnsafeMutableBytes {
                ssh_channel_read(channel, $0.baseAddress!.advanced(by: offset), UInt32(count - offset), 0)
            }
            guard n > 0 else { return nil }
            offset += Int(n)
        }
        return data
    }

    mutating func serve(_ channel: ssh_channel) {
        while let header = read(channel, 4) {
            let size = header.number(at: 0)
            guard (5...65536).contains(size), let request = read(channel, size),
                  let answer = reply(request) else { return }
            let packet = word(answer.count) + answer
            guard packet.withUnsafeBytes({ ssh_channel_write(channel, $0.baseAddress, UInt32(packet.count)) }) == packet.count
            else { return }
        }
    }

    private func word(_ n: Int) -> Data {
        withUnsafeBytes(of: UInt32(n).bigEndian) { Data($0) }
    }

    private mutating func reply(_ packet: Data) -> Data? {
        let id = packet[1...4]
        func status(_ code: Int) -> Data { Data([101]) + id + word(code) + word(0) + word(0) }
        if packet[0] == 1 { return Data([2]) + word(3) }
        guard packet.count >= 9 else { return nil }
        let end = 9 + packet.number(at: 5)
        guard end <= packet.count else { return nil }
        let path = String(decoding: packet[9..<end], as: UTF8.self)
        switch packet[0] {
        case 17: // STAT
            if dirs.contains(path) { return Data([105]) + id + word(4) + word(0o40700) }
            guard let file = files[path], opened == nil else { return status(2) }
            let size = file.count + (path.hasSuffix("bad-size") ? 1 : 0)
            return Data([105]) + id + word(5) + word(0) + word(size) + word(0o100600)
        case 14: // MKDIR
            dirs.insert(path)
        case 3: // OPEN
            guard packet.number(at: end) == 0x2a, files[path] == nil else { return status(4) }
            files[path] = Data()
            if path.hasSuffix("lost-open") { return nil }
            opened = path
            return Data([102]) + id + word(1) + Data([104])
        case 6: // WRITE
            if opened?.hasSuffix("slow-write") == true { usleep(1_400_000); return nil }
            guard let opened, !opened.hasSuffix("bad-write"), !opened.hasSuffix("bad-cleanup"), path == "h",
                  packet.number(at: end + 4) == files[opened]?.count else { return status(4) }
            files[opened]?.append(packet[(end + 12)...])
        case 4: // CLOSE
            guard let current = opened, path == "h" else { return status(4) }
            opened = nil
            if current.hasSuffix("bad-close") { return status(4) }
        case 13: // REMOVE
            removed.append(path)
            if path.hasSuffix("bad-cleanup") { return status(3) }
            if files.removeValue(forKey: path) == nil { return status(2) }
        default: return status(8)
        }
        return status(0)
    }
}

private extension Data {
    func number(at offset: Int) -> Int {
        Int(withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self) }.bigEndian)
    }
}

@main
struct SSHTransportTests {
    static func main() {
        do {
            try run()
            print("SSHTransportTests passed")
        } catch {
            FileHandle.standardError.write(Data("SSHTransportTests failed: \(error.localizedDescription)\n".utf8))
            exit(EXIT_FAILURE)
        }
    }

    static func run() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = root.appendingPathComponent("known_hosts")
        let other = try Peer()
        let wrongPin = try Peer()
        try wrongPin.run(pin: other.pin, auth: 0) { client in
            try expectFailure("指纹") { try client.connect() }
        }
        for kind in ["unknown", "changed", "trusted"] {
            let host = try Peer()
            let key = kind == "trusted" ? host.pubkey : other.pubkey
            let record = kind == "unknown" ? "" : "[127.0.0.1]:\(host.port) ssh-ed25519 \(key)\n"
            try Data(record.utf8).write(to: store)
            try host.run(pin: nil, store: store, auth: kind == "trusted" ? 1 : 0) { client in
                if kind == "trusted" { try client.connect() }
                else { try expectFailure("known_hosts") { try client.connect() } }
            }
            try check(try Data(contentsOf: store) == Data(record.utf8), "不应更改 known_hosts")
        }
        let denied = try Peer()
        denied.deny = true
        try denied.run(pin: denied.pin) { client in
            try expectFailure("身份验证") { try client.connect() }
            try expectFailure("尚未连接") { try client.prepareDirectory() }
        }
        let slow = try Peer()
        slow.stall = true
        try slow.run(pin: slow.pin, auth: 0) { client in
            let start = DispatchTime.now()
            try expectFailure("超时") { try client.connect() }
            try check(DispatchTime.now() < start + .milliseconds(1800), "握手超时失效")
        }
        let file = root.appendingPathComponent("fixture.dat")
        let data = Data((0..<75001).map { UInt8(truncatingIfNeeded: $0) })
        try data.write(to: file)
        let sftp = try Peer()
        try sftp.run(pin: sftp.pin + "=") { client in
            try client.connect()
            try client.prepareDirectory()
            try client.prepareDirectory()
            try client.upload(file: file, name: "保留")
            try expectFailure("独占") { try client.upload(file: file, name: "保留") }
            try expectFailure("写入") { try client.upload(file: file, name: "bad-write") }
            try expectFailure("写入", risk: true) { try client.upload(file: file, name: "bad-cleanup") }
            try expectFailure("关闭") { try client.upload(file: file, name: "bad-close") }
            try expectFailure("大小") { try client.upload(file: file, name: "bad-size") }
            try client.upload(file: file, name: "删除")
            let reply = try client.execute("ok")
            try check(reply.succeeded && reply.terminated && reply.output == "已收到", "SFTP 后命令执行失败")
            try client.remove(name: "删除")
            for invalid in ["", "..", "../保留", "..\\保留", "C:保留", "保留\0伪装"] {
                try expectFailure("文件名") { try client.remove(name: invalid) }
            }
        }
        let dir = "D:/共享/页 文件"
        try check(sftp.transfer.dirs == ["D:/共享", dir], "Windows 目录处理出错")
        try check(sftp.transfer.files == [dir + "/保留": data, dir + "/bad-cleanup": Data()], "文件内容或独占保护出错")
        try check(sftp.transfer.removed == ["bad-write", "bad-cleanup", "bad-close", "bad-size", "删除"].map { dir + "/" + $0 },
                  "错误清理非本次创建的文件，或清理不完整")
        let lost = try Peer()
        try lost.run(pin: lost.pin) { client in
            try client.connect()
            try client.prepareDirectory()
            try expectFailure("可能有不完整文件", risk: true) { try client.upload(file: file, name: "lost-open") }
        }
        try check(lost.transfer.files[dir + "/lost-open"] != nil && lost.transfer.removed.isEmpty,
                  "未收到独占创建回执时不能删除文件")
        let stalled = try Peer()
        try stalled.run(pin: stalled.pin) { client in
            try client.connect()
            try client.prepareDirectory()
            let start = DispatchTime.now()
            try expectFailure("超时", risk: true) { try client.upload(file: file, name: "slow-write") }
            try check(DispatchTime.now() < start + .milliseconds(1300), "单页上传超时失效")
        }
        for command in ["reject", "no-ack", "drop"] {
            let dropped = try Peer()
            try dropped.run(pin: dropped.pin) { client in
                try expectFailure("尚未连接") { _ = try client.execute(command) }
                try client.connect()
                let reply = try client.execute(command)
                try check(!reply.succeeded && !reply.terminated && reply.output == (command == "drop" ? "已收到" : ""),
                          "请求遭拒或断线后丢失回执或误判退出")
            }
        }
        let peer = try Peer()
        try peer.run(pin: peer.pin) { client in
            try client.connect()
            for command in ["ok", "error", "signal", "missing", "stall"] {
                let start = DispatchTime.now()
                let reply = try client.execute(command)
                try check(reply.succeeded == (command == "ok") &&
                          reply.terminated == !["missing", "stall"].contains(command) &&
                          reply.output.hasPrefix("已收到") && !reply.output.contains("fixture-"),
                          "命令回执不符合预期：\(command)")
                if command == "stall" {
                    try check(DispatchTime.now() < start + .milliseconds(1800), "持续输出绕过超时")
                }
            }
        }
    }
}
