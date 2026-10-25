import CryptoKit
import Foundation

/// Decodes file bytes into worksheet coordinates. Table detection is a later,
/// replaceable stage; a workbook remains available even when no table is found.
public struct RawWorkbookDecoder: Sendable {
    public init() {}

    public func load(url: URL) throws -> RawWorkbook {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let data: Data
        do { data = try Data(contentsOf: url, options: .mappedIfSafe) }
        catch { throw ImportError.unreadableFile }
        return try decode(data: data, filename: url.lastPathComponent)
    }

    public func decode(data: Data, filename: String? = nil) throws -> RawWorkbook {
        let worksheets: [RawWorksheet]
        let fileExtension = URL(fileURLWithPath: filename ?? "").pathExtension.lowercased()
        switch fileExtension {
        case "csv":
            guard let text = CSVParser.decode(data) else { throw ImportError.unreadableFile }
            let rows = try CSVParser.parseRecords(text, preserveBlankRecords: true)
            worksheets = [RawWorksheet(
                id: "csv-sheet-1",
                displayName: filename ?? "CSV",
                cells: rows.enumerated().flatMap { rowIndex, row in
                    row.enumerated().compactMap { columnIndex, value in
                        value.isEmpty ? nil : RawCell(row: rowIndex + 1, column: columnIndex + 1, value: value)
                    }
                }
            )]
        case "xlsx":
            worksheets = try XLSXParser.decodeWorksheets(data: data)
        default:
            throw ImportError.unsupportedFileType
        }
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        return RawWorkbook(sourceFilename: filename, contentHash: digest, worksheets: worksheets)
    }
}
