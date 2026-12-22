import Foundation

@main
struct WindowsJobTests {
    private static let prefix = "powershell -NoProfile -NonInteractive -EncodedCommand "
    private static let front = "PB012345ABCDEF-J001.jpg"
    private static let back = "PB012345ABCDEF-J002.jpg"
    private static let single = WindowsSheet(front: front, back: nil, landscape: false)
    private static let pair = WindowsSheet(front: front, back: back, landscape: true)

    private static func settings(_ directory: String = #"C:\incoming"#, _ queue: String = "测试 📄") -> RelaySettings {
        RelaySettings(host: "relay.invalid", port: 22, user: "unused-user", password: "unused-password",
                      hostKeySHA256: nil, directory: directory, queue: queue, timeout: 120)
    }

    private static func check(_ ok: Bool, _ message: String) throws {
        if !ok { throw PrintError(message) }
    }

    private static func reject(_ sheets: [WindowsSheet], config: RelaySettings = settings(),
                               copies: Int = 1, duplex: String = "long", color: String = "auto") throws {
        do {
            _ = try WindowsJob.batches(sheets, settings: config, copies: copies, duplex: duplex, color: color)
        } catch is PrintError { return }
        throw PrintError("Invalid request accepted")
    }

    // Only inspect the wire format. Never execute the generated program.
    private static func decode(_ batch: WindowsBatch) throws -> String {
        let command = batch.command
        guard !batch.sheets.isEmpty, command.hasPrefix(prefix), command.utf8.count <= 8000,
              let bytes = Data(base64Encoded: String(command.dropFirst(prefix.count))),
              bytes.count.isMultiple(of: 2), bytes.starts(with: [0x24, 0]),
              let script = String(data: bytes, encoding: .utf16LittleEndian) else {
            throw PrintError("Malformed or oversized Windows command")
        }
        for forbidden in ["relay.invalid", "unused-user", "unused-password", "read-host", "readtoend",
                          "$input", "[console]", "-file ", "invoke-expression", "scriptblock]::create"] {
            try check(!script.lowercased().contains(forbidden), "Unexpected command content \(forbidden)")
        }
        return script
    }

    private static func one(_ config: RelaySettings) throws -> WindowsBatch {
        let batches = try WindowsJob.batches([pair], settings: config, copies: 99, duplex: "short", color: "gray")
        try check(batches.count == 1 && batches[0].sheets == [pair], "Split duplex document")
        return batches[0]
    }

    private static func validation() throws {
        try reject([])
        for n in [-1, 0, 100] { try reject([single], copies: n) }
        try reject([single], color: "rgb")
        try reject([single], duplex: "vertical")
        try reject([pair], duplex: "simplex")
        try reject([single], config: settings(""))
        try reject([single], config: settings("C:/in", "queue\0name"))
        try reject([single], config: settings("C:/in", "queue\nname"))
        try reject([WindowsSheet(front: front, back: front, landscape: false)])
        for bad in ["", "../" + front, front + "\n", front + " ", front.uppercased(), front.lowercased(),
                    "PB012345ABCDE-J001.jpg", "PB012345ABCDEFG-J001.jpg", "PB012345ABCDEF-J99.jpg",
                    "PB012345ABCDEF-J１２３.jpg", "PB012345ABCDEK-J001.jpg", "PB012345ABCDEF-J001xjpg",
                    "PB012345ABCDEF-J001.jpg';throw 'bad", "PB012345ABCDEF-J" + String(repeating: "1", count: 3000) + ".jpg"] {
            try reject([WindowsSheet(front: bad, back: nil, landscape: false)])
            try reject([single, WindowsSheet(front: back, back: bad, landscape: true)])
        }
    }

    private static func literals() throws {
        let directory = #"C:\测试'目录\[in] $x"#
        let queue = #"“A4” O'Brien "$(ignored)" $x 🔖"#
        let script = try decode(one(settings(directory, queue)))
        try check(script.contains(#"$dir='C:\测试''目录\[in] $x'"# + "\n"), "Directory quoting")
        try check(script.contains(#"$printer='“A4” O''Brien "$(ignored)" $x 🔖'"# + "\n"), "Queue quoting")
        let combined = try decode(one(settings("C:/in", "A'\u{301}B")))
        try check(combined.contains("$printer='A''\u{301}B'\n"), "Combining mark hid an apostrophe")
        for apostrophe in ["‘", "’", "‚", "‛"] {
            let value = "打印\(apostrophe)'; throw 'example' #"
            let encoded = Data(value.utf8).base64EncodedString()
            let expression = "[Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('\(encoded)'))"
            let protected = try decode(one(settings(value, value)))
            try check(protected.contains("$dir=\(expression)\n$printer=\(expression)\n") &&
                      !protected.contains("example"), "Smart quote escaped into code")
        }
    }

    private static func printProgram() throws {
        let script = try decode(one(settings()))
        for unique in ["PrintDocument]::new()", "$pd.Print()", "Write-Output ('SUBMITTED '", "ALL_SUBMITTED"] {
            try check(script.components(separatedBy: unique).count == 2, "Expected exactly one \(unique)")
        }
        var remaining = script[...]
        let steps = [
            "$ErrorActionPreference='Stop'", "Add-Type -AssemblyName System.Drawing", "foreach($job in $jobs)",
            "$pd=[Drawing.Printing.PrintDocument]::new()", "$s.PrinterName=$printer", "if(!$s.IsValid){throw",
            "if($duplex -ne $simplex -and !$s.CanDuplex){throw", "if($color -eq 'color' -and !$s.SupportsColor){throw",
            "$copies -gt $s.MaximumCopies){throw", "$s.Copies=[int16]$copies",
            "$s.Duplex=if($job.Back){$duplex}else{$simplex}", "if($job.Back -and $copies -gt 1){$s.Collate=$true}",
            "$s.PaperSizes", "$paper.Kind -eq [Drawing.Printing.PaperKind]::A4",
            "!$a4 -and $paper.Kind -eq [Drawing.Printing.PaperKind]::Custom",
            "Abs($paper.Width - 827) -le 2", "Abs($paper.Height - 1169) -le 2", "if(!$a4){throw",
            "StandardPrintController", "$pd.DocumentName=$job.Name", "$pd.OriginAtMargins=$true",
            "$page=$pd.DefaultPageSettings", "Margins]::new(0,0,0,0)", "$page.PaperSize=$a4",
            "$page.Landscape=$job.Landscape", "if($color -ne 'auto'){$page.Color=($color -eq 'color')}",
            "Combine($dir,$job.Name)", "$state=@{i=0;images=@($front)}", "if($job.Back){", "Combine($dir,$job.Back)",
            "$state.images+=$back", "$state.i -ge $state.images.Count", "$img=$state.images[$state.i]",
            "$b=$e.PageBounds", "[Math]::Min(", "$b.Width / $img.Width", "$b.Height / $img.Height",
            "RectangleF]::new(($b.Width - $w)/2,($b.Height - $h)/2,$w,$h)", "DrawImage($img,$dest)",
            "$state.i++", "$e.HasMorePages=($state.i -lt $state.images.Count)", "GetNewClosure()",
            "PrintPageEventHandler]$callback", "add_PrintPage($handler)", "$pd.Print()", "finally{$pd.remove_PrintPage",
            "if($state.i -ne $state.images.Count){throw", "$back.Dispose()", "$front.Dispose()", "$pd.Dispose()",
            "Write-Output ('SUBMITTED '+$job.Name)\n}\nWrite-Output 'ALL_SUBMITTED'"
        ]
        for step in steps {
            guard let range = remaining.range(of: step) else { throw PrintError("Missing or misplaced \(step)") }
            remaining = remaining[range.upperBound...]
        }
        try check(remaining.isEmpty, "Unexpected trailing output")
    }

    private static func planning() throws {
        let fronts = (1...160).map {
            WindowsSheet(front: "PB012345ABCDEF-J\(1000 + $0).jpg", back: nil, landscape: $0.isMultiple(of: 2))
        }
        try reject(fronts + [fronts[0]])
        try reject(fronts + [WindowsSheet(front: front, back: fronts[0].front, landscape: false)])
        let oversized = "PB012345ABCDEF-J" + String(repeating: "7", count: 3000) + ".jpg"
        try reject(fronts + [WindowsSheet(front: front, back: oversized, landscape: false)])
        let cases = [
            ("simplex", "auto", 1, false, "Simplex"), ("long", "gray", 2, false, "Simplex"),
            ("short", "color", 99, false, "Simplex"), ("long", "color", 99, true, "Vertical"),
            ("short", "gray", 2, true, "Horizontal")
        ]
        for (duplex, color, copies, hasBack, binding) in cases {
            let sheets = hasBack ? fronts + [pair] : fronts
            let batches = try WindowsJob.batches(sheets, settings: settings(), copies: copies, duplex: duplex, color: color)
            try check(batches.count > 2 && batches.flatMap(\.sheets) == sheets, "Lost or reordered sheets")
            try check(batches[0].sheets.allSatisfy { $0.back == nil }, "Expected a front-only first batch")
            for batch in batches {
                let script = try decode(batch)
                try check(script.contains("$copies=\(copies)\n$color='\(color)'\n") &&
                          script.contains("$simplex=[System.Drawing.Printing.Duplex]::Simplex\n") &&
                          script.contains("$duplex=[System.Drawing.Printing.Duplex]::\(binding)\n"),
                          "Wrong batch options or missing whole-request duplex check")
                let rows = script.components(separatedBy: "\n").filter { $0.hasPrefix("@{Name=") }
                let expected = batch.sheets.map { sheet in
                    let back = sheet.back.map { ";Back='\($0)'" } ?? ""
                    return "@{Name='\(sheet.front)';Landscape=$\(sheet.landscape)\(back)}"
                }
                try check(rows == expected, "Command contents differ from planned sheets")
            }
        }
    }

    private static func commandLimit() throws {
        let queue = "测试 📄"
        let script = try decode(one(settings("C:/in", queue)))
        let units = (8000 - prefix.count) / 4 * 3 / 2 - script.utf16.count
        try check(units > 1, "Insufficient room for a printer name")
        let padded = queue + String(repeating: "📄", count: units / 2) + String(repeating: "x", count: units % 2)
        let last = try one(settings("C:/in", padded))
        _ = try decode(last)
        try check(last.command.count > 7996, "Failed to fill the last Base64 block")
        try reject([pair], config: settings("C:/in", padded + "x"), copies: 99, duplex: "short", color: "gray")
    }

    static func main() {
        do {
            try validation()
            try literals()
            try printProgram()
            try planning()
            try commandLimit()
            print("WindowsJobTests passed (5 offline groups)")
        } catch {
            FileHandle.standardError.write(Data("WindowsJobTests failed: \(error.localizedDescription)\n".utf8))
            exit(EXIT_FAILURE)
        }
    }
}
