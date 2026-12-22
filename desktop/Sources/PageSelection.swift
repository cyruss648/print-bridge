import Foundation

enum PageSelection {
    private enum SelectionError: LocalizedError {
        case noPages, empty, malformed, reversed, outOfRange(Int)

        var errorDescription: String? {
            switch self {
            case .noPages: return "没有可供选择的页面。"
            case .empty: return "请输入页码，例如 1,3-5。"
            case .malformed: return "页码格式不正确，请用逗号分隔页码或范围，例如 1,3-5。"
            case .reversed: return "页码范围的起始页不能大于结束页。"
            case .outOfRange(let count): return "页码必须在 1 到 \(count) 之间。"
            }
        }
    }

    static func indices(_ expression: String, count: Int) throws -> [Int] {
        guard count > 0 else { throw SelectionError.noPages }
        let input = expression.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !input.isEmpty else { throw SelectionError.empty }

        func pageNumber(_ part: Substring) throws -> Int {
            let token = part.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !token.isEmpty, token.allSatisfy({ $0.isASCII && $0.isNumber }) else {
                throw SelectionError.malformed
            }
            guard let value = Int(token), (1...count).contains(value) else {
                throw SelectionError.outOfRange(count)
            }
            return value
        }

        var selected = IndexSet()
        let items = input.split(omittingEmptySubsequences: false) { $0 == "," || $0 == "，" }
        for item in items {
            let ends = item.split(separator: "-", omittingEmptySubsequences: false)
            guard ends.count == 1 || ends.count == 2 else { throw SelectionError.malformed }
            let first = try pageNumber(ends[0])
            let last = ends.count == 2 ? try pageNumber(ends[1]) : first
            guard first <= last else { throw SelectionError.reversed }
            selected.insert(integersIn: (first - 1)..<last)
        }
        return Array(selected)
    }

    struct Sheet: Identifiable {
        let front: Int
        let back: Int?
        var id: Int { front }
    }

    // Indices refer to the selected pages, in the same order as the preview and Windows jobs.
    static func sheets(landscape: [Bool], duplex: Bool) -> [Sheet] {
        var result: [Sheet] = []
        var index = 0
        while index < landscape.count {
            let paired = duplex && index + 1 < landscape.count && landscape[index] == landscape[index + 1]
            result.append(Sheet(front: index, back: paired ? index + 1 : nil))
            index += paired ? 2 : 1
        }
        return result
    }

    static func sheetCount(landscape: [Bool], duplex: Bool) -> Int {
        sheets(landscape: landscape, duplex: duplex).count
    }
}
