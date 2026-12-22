import Foundation

struct JobHistory {
    private let settings: HistorySettings
    let configuration = URLSessionConfiguration.ephemeral

    init(settings: HistorySettings) {
        self.settings = settings
        configuration.timeoutIntervalForRequest = 5
        configuration.timeoutIntervalForResource = 10
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
    }

    func query(_ names: [String]) async throws -> [Receipt.Entry] {
        try Task.checkCancellation()
        guard names.allSatisfy({ $0.wholeMatch(of: #/[A-Za-z0-9_-]{1,96}(?:\.jpg)?/#) != nil }) else {
            throw PrintError("打印作业名称无效。")
        }
        let user = settings.user.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var records: [String: Receipt.Entry] = [:]
        if !names.isEmpty && !user.isEmpty {
            do {
                let html = try await fetch()
                records = try parse(html, names: Set(names), user: user)
            } catch {
                try Task.checkCancellation()
                // Transport and parser errors can contain the URL or raw device data.
                throw PrintError("查询打印记录失败，请稍后重试。")
            }
        }
        return names.map { records[$0] ?? Receipt.Entry(name: $0, jobID: "", status: "", matched: false) }
    }

    private func fetch() async throws -> String {
        guard var base = URLComponents(string: settings.baseURL),
              ["http", "https"].contains(base.scheme?.lowercased() ?? ""), base.host?.isEmpty == false,
              base.user == nil, base.password == nil, base.query == nil, base.fragment == nil,
              let path = URLComponents(string: settings.historyPath), path.scheme == nil, path.host == nil,
              !path.path.isEmpty, path.fragment == nil else { throw URLError(.badURL) }
        if !base.percentEncodedPath.hasSuffix("/") { base.percentEncodedPath += "/" }
        base.percentEncodedPath += path.percentEncodedPath.drop(while: { $0 == "/" })
        base.percentEncodedQuery = path.percentEncodedQuery
        guard let url = base.url else { throw URLError(.badURL) }

        let session = URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(from: url)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        let limit = 1_048_576
        guard response.expectedContentLength <= limit else { throw URLError(.dataLengthExceedsMaximum) }
        var data = Data()
        for try await byte in bytes {
            guard data.count < limit else { throw URLError(.dataLengthExceedsMaximum) }
            data.append(byte)
        }
        guard let html = String(data: data, encoding: .utf8) else { throw URLError(.cannotDecodeContentData) }
        return html
    }

    private func parse(_ html: String, names: Set<String>, user: String) throws -> [String: Receipt.Entry] {
        var records: [String: Receipt.Entry] = [:]
        guard !html.isEmpty else { return records }
        let document = try XMLDocument(xmlString: html, options: [.documentTidyHTML, .nodeLoadExternalEntitiesNever])
        for row in try document.nodes(forXPath: "//tr") {
            let cells = try row.nodes(forXPath: "td|th")
            guard cells.count >= 5 else { continue }
            func value(_ index: Int) -> String {
                (cells[index].stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            }
            let name = value(3)
            guard names.contains(name), value(1).lowercased() == user else { continue }
            let id = value(0)
            let status = (cells[4].stringValue ?? "").filter { !$0.isWhitespace }
            // Never forward arbitrary device text or turn a truncated status into a match.
            let safeID = id.wholeMatch(of: #/[0-9]{1,32}/#) != nil && !id.contains(user)
            let safeStatus = status.wholeMatch(of: #/[一-鿿（）()]{1,32}/#) != nil && !status.contains(user)
            records[name] = Receipt.Entry(name: name, jobID: safeID ? id : "", status: safeStatus ? status : "",
                                          matched: status == "打印完成")
        }
        return records
    }
}

// Even a same-origin redirect would issue a second request.
private final class NoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? { nil }
}
