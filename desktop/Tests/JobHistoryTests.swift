import Foundation

// Installed only on the test session. Every request, including any redirect, stays in memory.
private final class HistoryFixture: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    private static var requests: [URLRequest] = []
    static var calls: [URLRequest] { lock.withLock { requests } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        Self.lock.withLock { Self.requests.append(request) }
        let url = request.url!
        var headers = ["Content-Type": "text/html; charset=utf-8"]
        var status = 200
        var body = Data()
        switch url.lastPathComponent {
        case "history":
            func row(_ number: Int, _ status: String, user: String = "Fixture", id: String = "42") -> String {
                let name = String(format: "PBABCDEF234567-J%03d.jpg", number)
                return "<TR><td>\(id)</td><td>\(user)</td><td>-</td><td>\(name)</td><td>\(status)</td></TR>"
            }
            let rows = [
                "<tr><th>不完整</th></tr>",
                row(1, " <span>打</span>印&nbsp;\n　完成 ", user: " FiXtUrE ", id: "007"),
                row(1, "打印失败", user: "other", id: "999"),
                row(2, "打印完成", user: "other"),
                row(3, "打印完成", user: " &nbsp; "),
                row(4, "未打印完成"), row(5, "等待打印完成"), row(6, "打印完成（失败）"),
                row(7, "等待中"), row(8, "打印失败"),
                row(9, "错误 fixture-password", id: "https://device.invalid/secret"),
                row(10, "打印完成@device.invalid", id: "Fixture"),
                row(11, "打印完成", id: "123456789012345678901234567890123"),
                row(12, "打印完成", user: "ﬁxture"),
                row(13, "打印完成&#x200B;"), row(100, "打印完成")
            ]
            body = Data(("<table>" + rows.joined() + "</table>").utf8)
        case "redirect":
            let target = URL(string: "https://elsewhere.invalid/history")!
            let redirect = HTTPURLResponse(url: url, statusCode: 302, httpVersion: nil,
                                           headerFields: ["Location": target.absoluteString])!
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: target), redirectResponse: redirect)
            return
        case "failure":
            let error = URLError(.timedOut, userInfo: [NSLocalizedDescriptionKey: "fixture-password device.invalid"])
            client?.urlProtocol(self, didFailWithError: error)
            return
        case "unavailable": status = 503
        case "declared": headers["Content-Length"] = "1048577"
        case "streamed": body = Data(repeating: 32, count: 1_048_577)
        default: break
        }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
}

@main
struct JobHistoryTests {
    static func history(_ path: String, user: String = " fixture ", base: String = "https://device.invalid/web/") -> JobHistory {
        let settings = HistorySettings(baseURL: base, historyPath: path, user: user)
        let history = JobHistory(settings: settings)
        history.configuration.protocolClasses = [HistoryFixture.self]
        return history
    }

    static func check(_ ok: Bool, _ message: String) throws {
        if !ok { throw PrintError(message) }
    }

    static func run() async throws {
        let history = history("/history?key=fixture-token")
        let config = history.configuration
        try check(config.urlCache == nil && config.requestCachePolicy == .reloadIgnoringLocalCacheData &&
                  config.httpCookieStorage == nil && !config.httpShouldSetCookies && config.urlCredentialStorage == nil &&
                  config.timeoutIntervalForRequest <= 5 && config.timeoutIntervalForResource <= 10, "Session isolation")
        let names = [7, 1, 14, 2, 3, 4, 5, 6, 8, 9, 10, 11, 12, 13].map {
            String(format: "PBABCDEF234567-J%03d.jpg", $0)
        }
        let entries = try await history.query(names)
        let calls = HistoryFixture.calls
        try check(calls.count == 1 && calls[0].httpMethod == "GET" &&
                  calls[0].url?.absoluteString == "https://device.invalid/web/history?key=fixture-token", "Single GET")
        try check(entries.map(\.name) == names && entries.allSatisfy { $0.state == nil }, "Order or state")
        try check(entries.filter(\.matched).map(\.name) == [names[1], names[11]], "Exact completion and user")
        try check(entries[1].jobID == "007" && entries[1].status == "打印完成", "Whitespace or user collision")
        try check([2, 3, 4, 9, 10, 12].allSatisfy { entries[$0].jobID.isEmpty && entries[$0].status.isEmpty },
                  "Unexpected disclosure for missing, foreign or private records")
        try check(entries[5...7].map(\.status) == ["未打印完成", "等待打印完成", "打印完成（失败）"],
                  "Failure details lost")
        try check(entries[0].status == "等待中" && entries[0].jobID == "42" && entries[8].status == "打印失败",
                  "Pending and failed status")
        try check(entries[11].jobID.isEmpty, "Unbounded job ID")

        let empty = try await Self.history("history", user: " \n　").query(names)
        try check(empty.map(\.name) == names && empty.allSatisfy { !$0.matched && $0.status.isEmpty && $0.jobID.isEmpty },
                  "Empty account matched")
        let none = try await history.query([])
        try check(none.isEmpty && HistoryFixture.calls.count == 1, "Redundant request")
        let missing = try await Self.history("empty").query(names)
        try check(missing.map(\.name) == names && missing.allSatisfy { !$0.matched && $0.status.isEmpty && $0.jobID.isEmpty },
                  "Empty history")
        for path in ["redirect", "failure", "unavailable", "declared", "streamed"] {
            let before = HistoryFixture.calls.count
            do {
                _ = try await Self.history(path).query(names)
                throw PrintError("Accepted \(path)")
            } catch let error as PrintError where error.message == "查询打印记录失败，请稍后重试。" {}
            try check(HistoryFixture.calls.count == before + 1, "Redirect or retry for \(path)")
        }
        let before = HistoryFixture.calls.count
        for invalid in [Self.history("//elsewhere.invalid/path"), Self.history("https://elsewhere.invalid/"),
                        Self.history("history", base: "https://fixture:password@device.invalid")] {
            do {
                _ = try await invalid.query(names)
                throw PrintError("Accepted invalid history settings")
            } catch let error as PrintError where error.message == "查询打印记录失败，请稍后重试。" {}
        }
        do {
            _ = try await history.query(["https://fixture:password@device.invalid"])
            throw PrintError("Accepted a URL as a job name")
        } catch let error as PrintError where error.message == "打印作业名称无效。" {}
        try check(HistoryFixture.calls.count == before, "Invalid input reached the transport")
    }

    static func main() async {
        do {
            try await run()
            print("JobHistoryTests passed")
        } catch {
            FileHandle.standardError.write(Data("JobHistoryTests failed: \(error.localizedDescription)\n".utf8))
            exit(EXIT_FAILURE)
        }
    }
}
