import Foundation

struct WindowsSheet: Equatable {
    let front: String
    let back: String?
    let landscape: Bool
}

struct WindowsBatch {
    let command: String
    let sheets: [WindowsSheet]
}

enum WindowsJob {
    private static let prefix = "powershell -NoProfile -NonInteractive -EncodedCommand "
    // The wrapper is ASCII. Every four Base64 characters hold three bytes.
    private static let scriptLimit = (8000 - prefix.utf8.count) / 4 * 3 / 2

    static func batches(_ sheets: [WindowsSheet], settings: RelaySettings, copies: Int,
                        duplex: String, color: String) throws -> [WindowsBatch] {
        guard !sheets.isEmpty else { throw PrintError("没有需要打印的纸张。") }
        guard (1...99).contains(copies) else { throw PrintError("打印份数须为 1 至 99。") }
        guard ["auto", "gray", "color"].contains(color) else { throw PrintError("无效的色彩模式。") }

        // Check the whole request before the first print, even across batch boundaries.
        // Windows uses the physical binding edge for both orientations.
        let hasBack = sheets.contains { $0.back != nil }
        let binding: String
        switch duplex {
        case "simplex" where !hasBack: binding = "Simplex"
        case "long": binding = hasBack ? "Vertical" : "Simplex"
        case "short": binding = hasBack ? "Horizontal" : "Simplex"
        default: throw PrintError("单双面设置与纸张不匹配。")
        }

        let header = """
        $ErrorActionPreference='Stop'
        Add-Type -AssemblyName System.Drawing
        $dir=\(try literal(settings.directory))
        $printer=\(try literal(settings.queue))
        $copies=\(copies)
        $color='\(color)'
        $duplex=[System.Drawing.Printing.Duplex]::\(binding)
        $simplex=[System.Drawing.Printing.Duplex]::Simplex
        $jobs=@(
        """
        let capacity = scriptLimit - header.utf16.count - footer.utf16.count
        var result: [WindowsBatch] = []
        var seen = Set<String>()
        var start = 0
        var rows = ""

        func batch(endingBefore end: Int) throws -> WindowsBatch {
            guard let script = (header + rows + footer).data(using: .utf16LittleEndian) else {
                throw PrintError("无法编码打印指令。")
            }
            return WindowsBatch(command: prefix + script.base64EncodedString(), sheets: Array(sheets[start..<end]))
        }

        for (index, sheet) in sheets.enumerated() {
            for name in [sheet.front, sheet.back].compactMap({ $0 }) {
                guard name.range(of: #"\APB[A-Z0-9]{12}-J[0-9]{3,}\.jpg\z"#, options: .regularExpression) != nil,
                      seen.insert(name).inserted else {
                    throw PrintError("第 \(index + 1) 张的打印文件名无效或重复。")
                }
            }
            let back = sheet.back.map { ";Back='\($0)'" } ?? ""
            let row = "\n@{Name='\(sheet.front)';Landscape=$\(sheet.landscape)\(back)}"
            guard row.utf16.count <= capacity else {
                throw PrintError("第 \(index + 1) 张的打印指令超过 Windows 长度限制。")
            }
            if rows.utf16.count + row.utf16.count > capacity {
                result.append(try batch(endingBefore: index))
                start = index
                rows = ""
            }
            rows += row
        }
        result.append(try batch(endingBefore: sheets.count))
        return result
    }

    private static func literal(_ value: String) throws -> String {
        guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !value.unicodeScalars.contains(where: { $0.value < 0x20 }) else {
            throw PrintError("请检查中转目录和打印队列名称。")
        }
        // PowerShell also recognizes typographic apostrophes as string delimiters.
        if value.unicodeScalars.contains(where: { (0x2018...0x201B).contains($0.value) }) {
            let data = Data(value.utf8).base64EncodedString()
            return "[Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('\(data)'))"
        }
        return "'" + value.replacingOccurrences(of: "'", with: "''", options: .literal) + "'"
    }

    // Strip indentation only from the fixed program, never from job or printer data.
    private static let footer = "\n" + """
    )
    foreach($job in $jobs){
        $pd=[Drawing.Printing.PrintDocument]::new()
        $front=$back=$null
        try{
            $s=$pd.PrinterSettings
            $s.PrinterName=$printer
            if(!$s.IsValid){throw 'Invalid printer'}
            if($duplex -ne $simplex -and !$s.CanDuplex){throw 'No duplex'}
            if($color -eq 'color' -and !$s.SupportsColor){throw 'No color'}
            if($copies -gt 1 -and $copies -gt $s.MaximumCopies){throw 'Too many copies'}
            $s.Copies=[int16]$copies
            $s.Duplex=if($job.Back){$duplex}else{$simplex}
            if($job.Back -and $copies -gt 1){$s.Collate=$true}
            $a4=$null
            foreach($paper in $s.PaperSizes){
                if($paper.Kind -eq [Drawing.Printing.PaperKind]::A4){$a4=$paper;break}
                if(!$a4 -and $paper.Kind -eq [Drawing.Printing.PaperKind]::Custom -and
                    [Math]::Abs($paper.Width - 827) -le 2 -and
                    [Math]::Abs($paper.Height - 1169) -le 2){$a4=$paper}
            }
            if(!$a4){throw 'No A4'}
            $pd.PrintController=[Drawing.Printing.StandardPrintController]::new()
            $pd.DocumentName=$job.Name
            $pd.OriginAtMargins=$true
            $page=$pd.DefaultPageSettings
            $page.Margins=[Drawing.Printing.Margins]::new(0,0,0,0)
            $page.PaperSize=$a4
            $page.Landscape=$job.Landscape
            if($color -ne 'auto'){$page.Color=($color -eq 'color')}
            $front=[Drawing.Image]::FromFile([IO.Path]::Combine($dir,$job.Name))
            $state=@{i=0;images=@($front)}
            if($job.Back){
                $back=[Drawing.Image]::FromFile([IO.Path]::Combine($dir,$job.Back))
                $state.images+=$back
            }
            $callback={
                param($sender,$e)
                $ErrorActionPreference='Stop'
                if($state.i -ge $state.images.Count){throw 'Extra page'}
                $img=$state.images[$state.i]
                $b=$e.PageBounds
                $scale=[Math]::Min(([double]$b.Width / $img.Width),([double]$b.Height / $img.Height))
                $w=$img.Width*$scale
                $h=$img.Height*$scale
                $dest=[Drawing.RectangleF]::new(($b.Width - $w)/2,($b.Height - $h)/2,$w,$h)
                $e.Graphics.DrawImage($img,$dest)
                $state.i++
                $e.HasMorePages=($state.i -lt $state.images.Count)
            }.GetNewClosure()
            $handler=[Drawing.Printing.PrintPageEventHandler]$callback
            $pd.add_PrintPage($handler)
            try{$pd.Print()}finally{$pd.remove_PrintPage($handler)}
            if($state.i -ne $state.images.Count){throw 'Incomplete sheet'}
        }finally{
            try{if($back){$back.Dispose()}}finally{
                try{if($front){$front.Dispose()}}finally{$pd.Dispose()}
            }
        }
        Write-Output ('SUBMITTED '+$job.Name)
    }
    Write-Output 'ALL_SUBMITTED'
    """.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: "\n")
}
