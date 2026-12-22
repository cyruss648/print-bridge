import Foundation

struct Layout: Codable, Equatable {
    var orientation = "auto"
    var scale = "fit"
    var marginMM = 10.0
    var detectContent = true
    var autoCrop = false
    var allowUpscale = true
}

struct PrinterProfile: Identifiable {
    let id: String
    let queue: String
    let layout: Layout
    var canSend = true
    var quality = 92
    var settingsID: UUID? = nil
    var invalidPassword = false
}

struct ProfileList {
    let defaultID: String
    let printers: [PrinterProfile]
}

struct PreviewPage: Identifiable, Equatable {
    struct Area: Equatable {
        let x: Double
        let y: Double
        let width: Double
        let height: Double
    }
    let path: String
    let landscape: Bool
    var area: Area? = nil
    var url: URL { URL(fileURLWithPath: path) }
    var id: String { path }
}

struct RenderRequest {
    let printer: String
    let input: String
    let directory: String
    let layout: Layout
    let color: String
}

struct Submission: Equatable {
    let printer: String
    let directory: String
    let pages: [PreviewPage]
    let copies: Int
    let duplex: String
    let color: String
}

struct Receipt {
    struct Entry: Identifiable {
        let name: String
        let jobID: String
        let status: String
        let matched: Bool
        var state: String? = nil
        var id: String { name }

        var description: String {
            switch state {
            case "not_sent": return "未提交"
            case "unknown": return "提交状态未知"
            default:
                if !matched && status == "打印完成" { return "记录未匹配" }
                return status.isEmpty ? (matched ? "设备已确认" : "已提交，待核验") : status
            }
        }
    }

    let submitted: Int
    let verified: Bool
    let results: [Entry]
    var warning: String?
    var cleanupFailed: Bool? = nil

    var unresolved: [String] {
        results.filter { !$0.matched && $0.state != "not_sent" }.map(\.name)
    }

    func updating(_ rows: [Entry]) throws -> Receipt {
        guard rows.map(\.name) == unresolved else { throw PrintError("设备返回的作业列表不匹配。") }
        var updated = results
        var next = rows.makeIterator()
        for i in updated.indices where !updated[i].matched && updated[i].state != "not_sent" {
            let state = updated[i].state
            guard var entry = next.next() else { throw PrintError("设备返回的作业列表不完整。") }
            entry.state = entry.matched ? "submitted" : state
            if entry.matched || !entry.jobID.isEmpty || !entry.status.isEmpty { updated[i] = entry }
        }
        let count = updated.filter { $0.state != "not_sent" && $0.state != "unknown" }.count
        let done = !updated.isEmpty && updated.allSatisfy(\.matched)
        var warnings: [String] = []
        if !done { warnings.append("部分作业尚未确认，请核对队列和设备历史后再决定是否补打。") }
        if cleanupFailed == true { warnings.append("中转目录可能留有本批文件，请在作业结束后检查。") }
        return Receipt(submitted: count, verified: done, results: updated,
                       warning: warnings.isEmpty ? nil : warnings.joined(separator: " "), cleanupFailed: cleanupFailed)
    }

    var title: String {
        if confirmed { return "设备已确认打印完成" }
        if !results.isEmpty && results.allSatisfy({ $0.state == "not_sent" }) { return "未提交打印作业" }
        if results.contains(where: { $0.state == "unknown" || $0.state == "not_sent" }) {
            return "请核对本次打印结果"
        }
        return "已提交，设备暂未确认"
    }

    var confirmed: Bool {
        verified && submitted > 0 && submitted == results.count && results.allSatisfy(\.matched)
    }
}

struct PrintError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

protocol Printing {
    func profiles() async throws -> ProfileList
    func render(_ request: RenderRequest) async throws -> [PreviewPage]
    func submit(_ request: Submission) async throws -> Receipt
    func recheck(printer: String, names: [String]) async throws -> [Receipt.Entry]
}

func makePrivateFolder(in parent: URL, prefix: String) throws -> URL {
    let folder = parent.appendingPathComponent(prefix + UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                            attributes: [.posixPermissions: 0o700])
    return folder
}
