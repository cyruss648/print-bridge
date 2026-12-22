import Foundation

struct RasterOptions: Codable, Equatable {
    var dpi = 200
    var maxWidth = 1600
    var maxHeight = 2200
    var canvasWidth = 1654
    var canvasHeight = 2339
    var jpegQuality = 92
}

struct RelaySettings {
    let host: String
    let port: Int
    let user: String
    let password: String
    let hostKeySHA256: String?
    let directory: String
    let queue: String
    let timeout: Int
}

struct HistorySettings {
    let baseURL: String
    let historyPath: String
    let user: String
}

struct PrinterSettings: Codable, Identifiable, Equatable {
    var id = UUID()
    var name = ""
    var queue = ""
    var host = ""
    var port = 22
    var user = ""
    var hostKeySHA256 = ""
    var directory = ""
    var timeout = 120
    var baseURL = ""
    var historyPath = "/web/guest/cn/webprinter/jobHistory.cgi"
    var layout = Layout()
    var raster = RasterOptions()

    func sameLogin(as other: PrinterSettings) -> Bool {
        host == other.host && port == other.port && user == other.user
    }
}

struct Preferences: Codable, Equatable {
    var printers: [PrinterSettings] = []
    var defaultID: UUID?

    func selection(preferring currentID: UUID?) -> PrinterSettings? {
        printers.first { $0.id == currentID } ?? printers.first { $0.id == defaultID } ?? printers.first
    }
}
