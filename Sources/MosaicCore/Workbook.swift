import Foundation

/// Preserve identifiers and date strings. Never turn untrusted OCR output into a formula.
public enum Workbook {
    static func column(_ index: Int) -> String {
        var n = index + 1
        var name = ""
        while n > 0 {
            n -= 1
            name = String(UnicodeScalar(65 + n % 26)!) + name
            n /= 26
        }
        return name
    }
    static func escape(_ s: String) -> String {
        String(s.unicodeScalars.filter { $0.value >= 32 || [9, 10, 13].contains($0.value) })
            .replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }
    /// Stay within the decimal precision of Excel. Long identifiers, dates,
    /// prefixes and strings with thousands separators remain literal text.
    static func number(_ value: String) -> String? {
        let sign = value.first
        let unsigned = sign == "-" || sign == "+" ? value.dropFirst() : value[...]
        let parts = unsigned.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...2).contains(parts.count), parts[0].count == 1 || parts[0].first != "0",
              parts.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } }),
              parts.reduce(0, { $0 + $1.count }) <= 15 else { return nil }
        return sign == "+" ? String(unsigned) : value
    }

    /// An XLSX numeric value does not store a visible leading "+" or
    /// trailing zeros. Keep the value usable in formulas and style the cell.
    static func formatCode(_ value: String) -> String? {
        let decimals = value.firstIndex(of: ".").map { value[$0...].count - 1 } ?? 0
        let plus = value.hasPrefix("+")
        guard plus || decimals > 0 else { return nil }
        let pattern = decimals == 0 ? "0" : "0." + String(repeating: "0", count: decimals)
        return plus ? "\\+\(pattern);-\(pattern);\\+\(pattern)" : pattern
    }

    private static func styles(_ formats: [String]) -> String {
        var numbers = ""
        var cells = #"<xf numFmtId="0" fontId="0" fillId="0" borderId="0" xfId="0"/>"#
        for (i, code) in formats.enumerated() {
            numbers += #"<numFmt numFmtId="\#(164+i)" formatCode="\#(code)"/>"#
            cells += #"<xf numFmtId="\#(164+i)" fontId="0" fillId="0" borderId="0" xfId="0" applyNumberFormat="1"/>"#
        }
        return """
        <styleSheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
        <numFmts count="\(formats.count)">\(numbers)</numFmts>
        <fonts count="1"><font><sz val="11"/><name val="Calibri"/></font></fonts>
        <fills count="2"><fill><patternFill patternType="none"/></fill><fill><patternFill patternType="gray125"/></fill></fills>
        <borders count="1"><border><left/><right/><top/><bottom/><diagonal/></border></borders>
        <cellStyleXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0"/></cellStyleXfs>
        <cellXfs count="\(formats.count+1)">\(cells)</cellXfs>
        <cellStyles count="1"><cellStyle name="Normal" xfId="0" builtinId="0"/></cellStyles>
        </styleSheet>
        """
    }

    public static func clipboard(_ rows: [[String]]) -> (text: String, html: String) {
        var html = #"<html xmlns:x="urn:schemas-microsoft-com:office:excel"><head><meta charset="utf-8"></head><body><table>"#
        let lines = rows.map { row in
            html += "<tr>"
            let cells = row.map { value in
                var text = value.components(separatedBy: CharacterSet(charactersIn: "\t\r\n")).joined(separator: " ")
                if let numeric = number(text) {
                    if let code = formatCode(text) {
                        html += #"<td style='mso-number-format:"\#(code)"' x:num="\#(numeric)">"#
                    } else { html += "<td>" }
                } else {
                    html += #"<td style='mso-number-format:"\@";white-space:pre' x:str>"#
                    if let start = text.first(where: { !$0.isWhitespace }), "=+-@".contains(start) {
                        text = "'" + text
                    }
                }
                html += escape(value) + "</td>"
                return text
            }
            html += "</tr>"
            return cells.joined(separator: "\t")
        }
        return (lines.joined(separator: "\n"), html + "</table></body></html>")
    }

    public static func data(_ rows: [[String]]) -> Data {
        var formats: [String] = []
        var xml =
            #"<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><cols><col min="1" max="16384" width="22" customWidth="1"/></cols><sheetData>"#
        for (i, row) in rows.enumerated() {
            xml += "<row r=\"\(i+1)\">"
            for (j, value) in row.enumerated() {
                let address = "\(column(j))\(i+1)"
                if let digits = number(value) {
                    var style = ""
                    if let code = formatCode(value) {
                        let index = formats.firstIndex(of: code) ?? formats.count
                        if index == formats.count { formats.append(code) }
                        style = " s=\"\(index+1)\""
                    }
                    xml += "<c r=\"\(address)\"\(style)><v>\(digits)</v></c>"
                } else {
                    xml += "<c r=\"\(address)\" t=\"inlineStr\"><is><t xml:space=\"preserve\">\(escape(value))</t></is></c>"
                }
            }
            xml += "</row>"
        }
        xml += "</sheetData></worksheet>"
        let files = [
            (
                "[Content_Types].xml",
                #"<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"><Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/><Default Extension="xml" ContentType="application/xml"/><Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/><Override PartName="/xl/worksheets/sheet1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/><Override PartName="/xl/styles.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.styles+xml"/></Types>"#
            ),
            (
                "_rels/.rels",
                #"<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/></Relationships>"#
            ),
            (
                "xl/workbook.xml",
                #"<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><sheets><sheet name="CatHide" sheetId="1" r:id="rId1"/></sheets></workbook>"#
            ),
            (
                "xl/_rels/workbook.xml.rels",
                #"<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/><Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles" Target="styles.xml"/></Relationships>"#
            ),
            ("xl/styles.xml", styles(formats)),
            ("xl/worksheets/sheet1.xml", xml),
        ]
        var archive = Data()
        var central = Data()
        for (name, text) in files {
            let body = Data(text.utf8)
            let path = Data(name.utf8)
            var crc = UInt32.max
            for byte in body {
                crc ^= UInt32(byte)
                for _ in 0..<8 { crc = (crc >> 1) ^ ((crc & 1) == 1 ? 0xedb8_8320 : 0) }
            }
            var fields = Data()
            fields.words(20, 0, 0, 0, 33)
            fields.long(Int(~crc), body.count, body.count)
            fields.words(path.count, 0)
            central.long(0x0201_4b50)
            central.words(20)
            central.append(fields)
            central.words(0, 0, 0)
            central.long(0, archive.count)
            central.append(path)
            archive.long(0x0403_4b50)
            archive.append(fields)
            archive.append(path)
            archive.append(body)
        }
        let offset = archive.count
        archive.append(central)
        archive.long(0x0605_4b50)
        archive.words(0, 0, files.count, files.count)
        archive.long(central.count, offset)
        archive.words(0)
        return archive
    }
}

extension Data {
    fileprivate mutating func words(_ values: Int...) {
        for value in values { Swift.withUnsafeBytes(of: UInt16(value).littleEndian) { append(contentsOf: $0) } }
    }
    fileprivate mutating func long(_ values: Int...) {
        for value in values { Swift.withUnsafeBytes(of: UInt32(value).littleEndian) { append(contentsOf: $0) } }
    }
}

/// Keep navigation in row-major order without wrapping past the first or last cell.
public struct TableCell: Hashable, Sendable, Codable {
    public let row: Int
    public let column: Int

    public init(_ row: Int, _ column: Int) {
        self.row = row
        self.column = column
    }

    public func next(horizontal: Bool, backwards: Bool, rows: Int, columns: Int) -> Self? {
        guard row >= 0, row < rows, column >= 0, column < columns else { return nil }
        let step = backwards ? -1 : 1
        var r = row + (horizontal ? 0 : step)
        var c = column + (horizontal ? step : 0)
        if c == columns { c = 0; r += 1 }
        if c < 0 { c = columns - 1; r -= 1 }
        guard r >= 0, r < rows else { return nil }
        return Self(r, c)
    }

    public static func ambiguous(_ value: String) -> Bool {
        (3...48).contains(value.utf8.count) && value.contains(where: { $0.isNumber })
            && value.contains(where: { $0.isLetter }) && value.contains(where: { "IOl105SB8Z2".contains($0) })
            && value.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
    }

    /// Only compare candidates for the same observation. Never substitute an ID automatically.
    public static func alternative(for value: String, candidates: [String]) -> String? {
        guard ambiguous(value) else { return nil }
        func normalized(_ s: String) -> String {
            s.replacingOccurrences(of: "O", with: "0").replacingOccurrences(of: "I", with: "1")
                .replacingOccurrences(of: "l", with: "1")
        }
        let key = normalized(value)
        return candidates.first { $0 != value && normalized($0) == key }
    }
}
