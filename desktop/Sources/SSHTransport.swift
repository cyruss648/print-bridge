import CLibSSH
import Darwin
import Foundation

// All libssh calls, including cleanup, run on the caller's serial worker.
final class SSHTransport: RelayTransport {
    private let settings: RelaySettings
    private let knownHosts: URL?
    private var session: ssh_session?
    private var sftp: sftp_session?
    private var socketFD: Int32 = -1

    convenience init(settings: RelaySettings) {
        self.init(settings: settings, knownHosts: nil)
    }

    // An isolated trust store for loopback tests. Never consult the user's
    // host files when a pin or an explicit store is supplied.
    init(settings: RelaySettings, knownHosts: URL?) {
        self.settings = settings
        self.knownHosts = knownHosts
    }

    deinit { close() }

    func close() {
        if let session {
            ssh_set_blocking(session, 0)
            closeFiles()
            ssh_disconnect(session)
            ssh_free(session)
            self.session = nil
        }
        // SSH_OPTIONS_FD keeps ownership of this socket with the caller.
        if socketFD >= 0 {
            Darwin.close(socketFD)
            socketFD = -1
        }
    }

    func connect() throws {
        close()
        var host = settings.host
        if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        guard !host.isEmpty, !host.contains("@"), (1...65535).contains(settings.port),
              (1...Int(Int32.max) / 1000).contains(settings.timeout),
              !settings.user.isEmpty, !settings.password.isEmpty,
              ![host, settings.user, settings.password].contains(where: { $0.utf8.contains(0) })
        else { throw PrintError("SSH 连接参数无效。") }
        let deadline = DispatchTime.now() + .seconds(settings.timeout)
        guard let ssh = ssh_new() else { throw PrintError("无法初始化 SSH。") }
        session = ssh
        do {
            var disabled: Int32 = 0
            var port = UInt32(settings.port)
            var timeout = settings.timeout
            guard ssh_options_set(ssh, SSH_OPTIONS_PROCESS_CONFIG, &disabled) == SSH_OK,
                  ssh_options_set(ssh, SSH_OPTIONS_HOST, host) == SSH_OK,
                  ssh_options_set(ssh, SSH_OPTIONS_PORT, &port) == SSH_OK,
                  ssh_options_set(ssh, SSH_OPTIONS_USER, settings.user) == SSH_OK,
                  ssh_options_set(ssh, SSH_OPTIONS_TIMEOUT, &timeout) == SSH_OK
            else { throw PrintError("无法设置 SSH 连接参数。") }
            if settings.hostKeySHA256 != nil || knownHosts != nil {
                let path = knownHosts?.path ?? "/dev/null"
                guard ssh_options_set(ssh, SSH_OPTIONS_KNOWNHOSTS, path) == SSH_OK,
                      ssh_options_set(ssh, SSH_OPTIONS_GLOBAL_KNOWNHOSTS, "/dev/null") == SSH_OK
                else { throw PrintError("无法设置 SSH 主机密钥校验。") }
            }
            socketFD = try Addresses().connect(host: host, port: port, deadline: deadline)
            guard ssh_options_set(ssh, SSH_OPTIONS_FD, &socketFD) == SSH_OK
            else { throw PrintError("无法设置 SSH 连接。") }
            try bounded(until: deadline) { ssh in
                guard ssh_connect(ssh) == SSH_OK else { throw PrintError("SSH 握手失败。") }
                try verifyHost(ssh)
                guard DispatchTime.now() < deadline,
                      ssh_userauth_password(ssh, nil, settings.password) == SSH_AUTH_SUCCESS.rawValue
                else { throw PrintError("SSH 身份验证失败。") }
            }
        } catch {
            close()
            throw error
        }
    }

    private func verifyHost(_ ssh: ssh_session) throws {
        guard let pin = settings.hostKeySHA256 else {
            switch ssh_session_is_known_server(ssh) {
            case SSH_KNOWN_HOSTS_OK: return
            case SSH_KNOWN_HOSTS_CHANGED, SSH_KNOWN_HOSTS_OTHER:
                throw PrintError("SSH 主机密钥与 known_hosts 不一致。")
            default: throw PrintError("SSH 主机未受信任，请检查 known_hosts 或配置 SHA256 指纹。")
            }
        }
        var key: ssh_key?
        guard ssh_get_server_publickey(ssh, &key) == SSH_OK else { throw PrintError("无法读取 SSH 主机密钥。") }
        defer { ssh_key_free(key) }
        var digest: UnsafeMutablePointer<UInt8>?
        var length = 0
        defer { ssh_clean_pubkey_hash(&digest) }
        guard ssh_get_publickey_hash(key, SSH_PUBLICKEY_HASH_SHA256, &digest, &length) == SSH_OK,
              let bytes = digest, length == 32 else { throw PrintError("无法计算 SSH 主机指纹。") }
        let value = Data(bytes: bytes, count: length).base64EncodedString()
        let expected = "SHA256:" + value
        guard pin == expected || pin == expected.dropLast() else { throw PrintError("SSH 主机指纹不匹配。") }
    }

    // A libssh timeout alone restarts on each blocking read. Interrupt even
    // a trickling peer at the total deadline, without touching libssh off-thread.
    private func bounded<T>(until end: DispatchTime? = nil, timeoutMessage: String = "SSH 操作超时。",
                            _ body: (ssh_session) throws -> T) throws -> T {
        guard let ssh = session, socketFD >= 0 else { throw PrintError("SSH 尚未连接。") }
        let deadline = end ?? (.now() + .seconds(settings.timeout))
        let fd = dup(socketFD)
        guard fd >= 0 else { throw PrintError("无法设置 SSH 超时。") }
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: .global())
        timer.schedule(deadline: deadline)
        timer.setEventHandler { shutdown(fd, SHUT_RDWR) }
        timer.setCancelHandler { Darwin.close(fd) }
        timer.activate()
        defer { timer.cancel() }
        let result = Result { try body(ssh) }
        guard DispatchTime.now() < deadline else {
            close()
            throw PrintError(timeoutMessage)
        }
        return try result.get()
    }

    private func closeFiles() {
        if let sftp { sftp_free(sftp) }
        sftp = nil
    }

    private func files(_ ssh: ssh_session) throws -> sftp_session {
        if let sftp { return sftp }
        guard let client = sftp_new(ssh) else { throw PrintError("无法打开 SFTP 通道。") }
        guard sftp_init(client) == SSH_OK else {
            sftp_free(client)
            throw PrintError("无法初始化 SFTP。")
        }
        sftp = client
        return client
    }

    private func remotePath(name: String? = nil, createIn client: sftp_session? = nil) throws -> String {
        let path = settings.directory.replacingOccurrences(of: "\\", with: "/")
        var parts = path.split(separator: "/")[...]
        var dir = path.hasPrefix("/") ? "/" : ""
        if let drive = parts.first, drive.count == 2, drive.last == ":",
           let letter = drive.first, letter.isASCII, letter.isLetter {
            dir += parts.removeFirst() + "/"
        }
        guard !path.isEmpty, !path.utf8.contains(0),
              !parts.contains(where: { $0 == ".." || $0.contains(":") })
        else { throw PrintError("SFTP 目录无效。") }
        for part in parts where part != "." {
            dir += part
            if let client { try ensureDirectory(dir, client) }
            dir += "/"
        }
        guard let name else { return dir }
        guard !name.isEmpty, name != ".", name != "..",
              name.rangeOfCharacter(from: CharacterSet(charactersIn: "/\\:").union(.controlCharacters)) == nil
        else { throw PrintError("SFTP 文件名无效。") }
        return dir + name
    }

    private func ensureDirectory(_ path: String, _ client: sftp_session) throws {
        var attrs = sftp_stat(client, path)
        if attrs == nil {
            let code = sftp_get_error(client)
            guard code == SSH_FX_NO_SUCH_FILE || code == SSH_FX_NO_SUCH_PATH
            else { throw PrintError("无法检查 SFTP 目录。") }
            if sftp_mkdir(client, path, 0o700) == SSH_OK { return }
            attrs = sftp_stat(client, path) // A concurrent creator may have won.
        }
        guard let attrs else { throw PrintError("无法创建 SFTP 目录。") }
        defer { sftp_attributes_free(attrs) }
        guard attrs.pointee.type == SSH_FILEXFER_TYPE_DIRECTORY
        else { throw PrintError("SFTP 目录与现有文件冲突。") }
    }

    func prepareDirectory() throws {
        try bounded { _ = try remotePath(createIn: files($0)) }
    }

    func upload(file: URL, name: String) throws {
        let path = try remotePath(name: name)
        let risk = "中转目录可能有不完整文件，请检查并清理。"
        try bounded(timeoutMessage: "SFTP 上传超时。" + risk) { ssh in
            guard file.isFileURL else { throw PrintError("上传来源必须是本地文件。") }
            let fd = open(file.path, O_RDONLY | O_CLOEXEC | O_NONBLOCK)
            guard fd >= 0 else { throw PrintError("无法打开待上传文件。") }
            defer { Darwin.close(fd) }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size >= 0
            else { throw PrintError("无法读取待上传文件信息。") }
            let client = try files(ssh)
            guard let remote = sftp_open(client, path, O_WRONLY | O_CREAT | O_EXCL, 0o600) else {
                // A lost OPEN reply cannot establish ownership. Never unlink in this case.
                if ssh_is_connected(ssh) == 0 || ssh_get_error_code(UnsafeMutableRawPointer(ssh)) == SSH_FATAL.rawValue {
                    throw PrintError("无法确认 SFTP 文件是否已创建。" + risk)
                }
                throw PrintError("无法独占创建 SFTP 文件，请检查重名或目录权限。")
            }
            // Ownership begins only after the exclusive open succeeds.
            let written = Result { try copyContents(fd, to: remote) }
            let closeResult = sftp_close(remote)
            do {
                let total = try written.get()
                guard closeResult == SSH_OK else { throw PrintError("SFTP 文件关闭失败。") }
                guard let attrs = sftp_stat(client, path) else { throw PrintError("无法核对 SFTP 文件大小。") }
                defer { sftp_attributes_free(attrs) }
                guard attrs.pointee.flags & UInt32(SSH_FILEXFER_ATTR_SIZE) != 0,
                      total == info.st_size, attrs.pointee.size == UInt64(total)
                else { throw PrintError("上传前后的文件大小不一致。") }
            } catch let failure {
                do { try unlink(path, client) }
                catch {
                    let cause = (failure as? PrintError)?.message ?? "SFTP 上传失败。"
                    throw PrintError(cause + "远端清理失败。" + risk)
                }
                throw failure
            }
        }
    }

    private func copyContents(_ fd: Int32, to remote: sftp_file) throws -> Int64 {
        var buffer = [UInt8](repeating: 0, count: 32768)
        var total: Int64 = 0
        while true {
            let count = read(fd, &buffer, buffer.count)
            if count < 0 && errno == EINTR { continue }
            guard count >= 0 else { throw PrintError("读取待上传文件失败。") }
            if count == 0 { break }
            var offset = 0
            while offset < count {
                let written = buffer.withUnsafeBytes {
                    sftp_write(remote, $0.baseAddress!.advanced(by: offset), count - offset)
                }
                guard written > 0, written <= count - offset else { throw PrintError("SFTP 写入失败。") }
                offset += written
            }
            total += Int64(count)
        }
        return total
    }

    private func unlink(_ path: String, _ client: sftp_session) throws {
        guard sftp_unlink(client, path) == SSH_OK ||
              (ssh_is_connected(session) != 0 && sftp_get_error(client) == SSH_FX_NO_SUCH_FILE)
        else { throw PrintError("删除 SFTP 文件失败，请检查中转目录。") }
    }

    func remove(name: String) throws {
        let path = try remotePath(name: name)
        try bounded { try unlink(path, files($0)) }
    }

    func execute(_ command: String) throws -> CommandReply {
        guard !command.isEmpty, !command.utf8.contains(0) else { throw PrintError("SSH 命令无效。") }
        let state = Execution()
        do {
            try bounded { ssh in
                closeFiles() // Keep at most one session channel open on the relay.
                guard let channel = ssh_channel_new(ssh) else { throw PrintError("无法创建 SSH 通道。") }
                defer { ssh_channel_free(channel) }
                guard ssh_channel_open_session(channel) == SSH_OK, let event = ssh_event_new()
                else { throw PrintError("无法打开 SSH 通道。") }
                defer { ssh_event_free(event) }
                guard ssh_event_add_session(event, ssh) == SSH_OK else { throw PrintError("无法监听 SSH 通道。") }
                defer { ssh_event_remove_session(event, ssh) }
                try state.run(command, ssh, channel, event)
            }
        } catch {
            if !state.requested { throw error }
            state.complete = false
        }
        return CommandReply(output: String(decoding: state.output, as: UTF8.self),
                            succeeded: state.complete && state.status == 0,
                            terminated: state.status != nil)
    }

    // Only exit-status and exit-signal establish termination. EOF, a closed
    // channel, a broken connection and a local timeout cannot establish it.
    private final class Execution {
        var output = Data()
        var status: Int32?
        var requested = false
        var complete = false

        private static func from(_ pointer: UnsafeMutableRawPointer?) -> Execution {
            Unmanaged<Execution>.fromOpaque(pointer!).takeUnretainedValue()
        }

        func run(_ command: String, _ ssh: ssh_session, _ channel: ssh_channel, _ event: ssh_event) throws {
            var callbacks = ssh_channel_callbacks_struct()
            callbacks.size = MemoryLayout.size(ofValue: callbacks)
            callbacks.userdata = Unmanaged.passUnretained(self).toOpaque()
            callbacks.channel_data_function = { _, _, data, length, stderr, context in
                if stderr == 0, let data {
                    Execution.from(context).output.append(data.assumingMemoryBound(to: UInt8.self), count: Int(length))
                }
                return Int32(length) // Drain both streams without exposing stderr.
            }
            callbacks.channel_exit_status_function = { _, _, code, context in Execution.from(context).status = code }
            callbacks.channel_exit_signal_function = { _, _, _, _, _, _, context in Execution.from(context).status = -1 }
            try withUnsafeMutablePointer(to: &callbacks) { pointer in
                guard ssh_set_channel_callbacks(channel, pointer) == SSH_OK
                else { throw PrintError("无法监听 SSH 命令结果。") }
                defer { ssh_remove_channel_callbacks(channel, pointer) }
                // The request may reach the server even if libssh never gets its reply.
                requested = true
                guard ssh_channel_request_exec(channel, command) == SSH_OK else { return }
                _ = ssh_channel_send_eof(channel)
                while ssh_channel_is_closed(channel) == 0 {
                    if status != nil && ssh_channel_is_eof(channel) != 0 { break }
                    guard ssh_is_connected(ssh) != 0, ssh_event_dopoll(event, 200) != SSH_ERROR else { return }
                }
                complete = status != nil
            }
        }
    }
}

// DNS can block even on a nonblocking libssh session. Only the system resolver
// runs separately. DNS, TCP, key exchange and authentication share one budget.
private final class Addresses: @unchecked Sendable {
    private var first: UnsafeMutablePointer<addrinfo>?

    deinit { if let first { freeaddrinfo(first) } }

    func connect(host: String, port: UInt32, deadline: DispatchTime) throws -> Int32 {
        let ready = DispatchSemaphore(value: 0)
        DispatchQueue.global().async { [self] in
            var hints = addrinfo()
            hints.ai_socktype = SOCK_STREAM
            hints.ai_protocol = IPPROTO_TCP
            getaddrinfo(host, String(port), &hints, &first)
            ready.signal()
        }
        guard ready.wait(timeout: deadline) == .success else { throw PrintError("SSH 主机解析超时。") }
        guard var address = first else { throw PrintError("无法解析 SSH 主机。") }
        while DispatchTime.now() < deadline {
            let item = address.pointee
            let fd = socket(item.ai_family, SOCK_STREAM, IPPROTO_TCP)
            if fd >= 0 {
                if dial(fd, item, deadline) { return fd }
                Darwin.close(fd)
            }
            guard let next = item.ai_next else { break }
            address = next
        }
        throw PrintError(DispatchTime.now() >= deadline ? "SSH 连接超时。" : "无法连接 SSH 主机。")
    }

    private func dial(_ fd: Int32, _ item: addrinfo, _ deadline: DispatchTime) -> Bool {
        var enabled: Int32 = 1
        var size = socklen_t(MemoryLayout<Int32>.size)
        guard setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &enabled, size) == 0,
              fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { return false }
        if Darwin.connect(fd, item.ai_addr, item.ai_addrlen) == 0 { return true }
        guard errno == EINPROGRESS else { return false }
        var pending = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        var error: Int32 = 0
        while true {
            let now = DispatchTime.now().uptimeNanoseconds
            guard now < deadline.uptimeNanoseconds else { return false }
            let ms = (deadline.uptimeNanoseconds - now + 999_999) / 1_000_000
            let result = poll(&pending, 1, Int32(clamping: ms))
            if result < 0 && errno == EINTR { continue }
            return result > 0 && getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &size) == 0 && error == 0
        }
    }
}
