import Foundation

public enum CanonicalImportField: String, CaseIterable, Codable, Hashable, Identifiable, Sendable {
    case studentID
    case name
    case className
    case studentNumber
    case gender
    case idNumber
    case primarySchoolName
    case primarySchoolClass
    case familyAddress
    case parentID
    case parentName
    case relation
    case phone
    case contactRole
    case isPrimary

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .studentID: "学生内部ID"
        case .name: "学生姓名"
        case .className: "当前班级"
        case .studentNumber: "学号"
        case .gender: "性别"
        case .idNumber: "身份证号"
        case .primarySchoolName: "毕业学校名称"
        case .primarySchoolClass: "小学班级"
        case .familyAddress: "家庭地址"
        case .parentID: "联系人内部ID"
        case .parentName: "家长姓名"
        case .relation: "关系"
        case .phone: "电话号码"
        case .contactRole: "联系人类型"
        case .isPrimary: "主要联系人"
        }
    }

    public var isStudentField: Bool {
        switch self {
        case .parentID, .parentName, .relation, .phone, .contactRole, .isPrimary:
            false
        default:
            true
        }
    }

    public var isOptional: Bool {
        switch self {
        case .name, .studentNumber, .phone:
            false
        default:
            true
        }
    }
}

public struct ImportMapping: Codable, Equatable, Sendable {
    public var sourceToCanonical: [String: CanonicalImportField]

    public init(sourceToCanonical: [String: CanonicalImportField] = [:]) {
        self.sourceToCanonical = sourceToCanonical
    }

    public func field(for sourceColumn: String) -> CanonicalImportField? {
        sourceToCanonical[sourceColumn]
    }

    public mutating func set(_ field: CanonicalImportField?, for sourceColumn: String) {
        if let field {
            sourceToCanonical[sourceColumn] = field
        } else {
            sourceToCanonical.removeValue(forKey: sourceColumn)
        }
    }

    public func sourceColumns(for field: CanonicalImportField) -> [String] {
        sourceToCanonical
            .filter { $0.value == field }
            .map(\.key)
            .sorted()
    }
}

public struct ImportAliasDictionary: Sendable {
    public var aliases: [CanonicalImportField: [String]]

    public init(aliases: [CanonicalImportField: [String]]? = nil) {
        self.aliases = aliases ?? Self.defaultAliases
    }

    public func proposedMapping(for headers: [String]) -> ImportMapping {
        var mapping = ImportMapping()
        for header in headers {
            let normalized = ValueNormalizer.normalizedHeader(header)
            let matches = aliases.filter { _, values in
                values.contains { ValueNormalizer.normalizedHeader($0) == normalized }
            }.map(\.key)
            if matches.count == 1, let field = matches.first {
                mapping.set(field, for: header)
            }
        }
        return mapping
    }

    public static let defaultAliases: [CanonicalImportField: [String]] = [
        .studentID: ["student_id", "学生ID", "学生标识", "学生内部ID"],
        .name: ["学生姓名", "姓名", "学生", "name"],
        .className: ["班级", "行政班", "所在班级", "当前班级", "年级班级", "班级名称", "class", "class_name"],
        .studentNumber: ["学号", "学籍号", "学生学号", "编号", "学生编号", "student number", "student_number"],
        .gender: ["性别", "gender"],
        .idNumber: ["身份证", "身份证号", "身份证号码", "证件号", "证件号码", "id number", "id_number"],
        .primarySchoolName: ["毕业学校名称", "毕业学校", "毕业小学", "小学学校", "小学毕业学校", "primary school", "primary_school_name"],
        .primarySchoolClass: ["小学班级", "小学毕业班级", "毕业班级", "primary school class", "primary_school_class"],
        .familyAddress: ["家庭地址", "家庭住址", "住址", "家庭地址（现）", "family address", "family_address"],
        .parentID: ["parent_id", "家长ID", "联系人ID", "监护人ID"],
        .parentName: ["家长姓名", "联系人", "监护人", "联系人姓名", "parent name", "parent_name"],
        .relation: ["关系", "家长关系", "联系人关系", "relation"],
        .phone: ["家长电话", "家长联系电话", "监护人电话", "家长手机号", "联系电话", "手机号", "手机号码", "联系方式", "电话", "phone", "联系方式一", "联系方式二", "联系方式1", "联系方式2"],
        .contactRole: ["联系人类型", "联系人角色", "contact role", "contact_role"],
        .isPrimary: ["是否主要联系人", "主要联系人", "是否主联系人", "is primary", "is_primary"]
    ]
}

/// Extracts the current class from a workbook title or filename such as
/// "2026级初一（8）班学生信息表.xlsx".  The value is metadata about the
/// imported table, not a student-provided field, so it is only used when the
/// source has no explicit current-class column.
public enum CurrentClassExtractor {
    public static func extract(from text: String?) -> String? {
        guard let text = ValueNormalizer.optionalText(text) else { return nil }

        let patterns = [
            #"((?:初[一二三四五六七八九十]|高[一二三四五六七八九十]|[一二三四五六七八九十]+年级|[七八九]年级|小学)\s*[（(]?\s*[0-9一二三四五六七八九十]{1,2}\s*[）)]?\s*班)"#
        ]

        for pattern in patterns {
            guard let expression = try? NSRegularExpression(pattern: pattern),
                  let match = expression.firstMatch(
                    in: text,
                    range: NSRange(text.startIndex..<text.endIndex, in: text)
                  ),
                  let range = Range(match.range(at: 1), in: text) else {
                continue
            }
            return normalize(String(text[range]))
        }
        return nil
    }

    public static func extractSchoolYear(from text: String?) -> String? {
        guard let text = ValueNormalizer.optionalText(text),
              let expression = try? NSRegularExpression(pattern: #"(20[0-9]{2})(?:年|级)"#),
              let match = expression.firstMatch(in: text, range: NSRange(text.startIndex..<text.endIndex, in: text)),
              let range = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[range])
    }

    static func titleCandidate(from rows: [[String]], beforeHeaderIndex: Int) -> String? {
        guard beforeHeaderIndex > 0 else { return nil }
        let candidates = rows.prefix(beforeHeaderIndex).compactMap { row -> String? in
            let values = row.compactMap { ValueNormalizer.optionalText($0) }
            guard !values.isEmpty else { return nil }
            return values.joined(separator: " ")
        }
        return candidates.first(where: { extract(from: $0) != nil }) ?? candidates.first
    }

    private static func normalize(_ value: String) -> String {
        value
            .replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: "　", with: "")
            .replacingOccurrences(of: "(", with: "（")
            .replacingOccurrences(of: ")", with: "）")
    }
}

public struct ParsedImportDocument: Sendable {
    public let sourceFilename: String?
    public let tableTitle: String?
    public let currentClassName: String?
    public let schoolYear: String?
    public let sourceHash: String
    public let headers: [String]
    public let rows: [[String]]
    public let headerRowNumber: Int

    public init(
        sourceFilename: String?,
        sourceHash: String,
        headers: [String],
        rows: [[String]],
        headerRowNumber: Int = 1,
        tableTitle: String? = nil,
        currentClassName: String? = nil
    ) {
        let cleanedFilename = ValueNormalizer.optionalText(sourceFilename)
        let cleanedTitle = ValueNormalizer.optionalText(tableTitle)
        self.sourceFilename = cleanedFilename
        self.tableTitle = cleanedTitle
        self.currentClassName = ValueNormalizer.optionalText(currentClassName)
            ?? CurrentClassExtractor.extract(from: cleanedTitle ?? cleanedFilename)
        self.schoolYear = CurrentClassExtractor.extractSchoolYear(from: cleanedTitle ?? cleanedFilename)
        self.sourceHash = sourceHash
        self.headers = headers
        self.rows = rows
        self.headerRowNumber = max(headerRowNumber, 1)
    }

    public var sampleRows: [[String]] {
        Array(rows.prefix(5))
    }
}

public enum ImportIssueSeverity: String, Codable, Hashable, Sendable {
    case error
    case warning
}

public struct ImportIssue: Identifiable, Codable, Hashable, Sendable {
    public let rowNumber: Int?
    public let code: String
    public let message: String
    public let severity: ImportIssueSeverity

    public init(rowNumber: Int?, code: String, message: String, severity: ImportIssueSeverity = .error) {
        self.rowNumber = rowNumber
        self.code = code
        self.message = message
        self.severity = severity
    }

    public var id: String {
        "\(rowNumber.map { String($0) } ?? "header")-\(code)-\(message)"
    }

    public var isBlocking: Bool {
        severity == .error
    }
}

public struct ImportPreview: Identifiable, Sendable {
    public let id: String
    public let document: ParsedImportDocument
    public let mapping: ImportMapping
    public let acceptedRows: [NormalizedImportRow]
    public let issues: [ImportIssue]
    public let strictMatching: Bool

    public init(
        document: ParsedImportDocument,
        mapping: ImportMapping,
        acceptedRows: [NormalizedImportRow],
        issues: [ImportIssue],
        strictMatching: Bool
    ) {
        self.id = document.sourceHash
        self.document = document
        self.mapping = mapping
        self.acceptedRows = acceptedRows
        self.issues = issues
        self.strictMatching = strictMatching
    }

    public var rejectedRowNumbers: [Int] {
        Array(Set(issues.compactMap(\.rowNumber))).sorted()
    }

    public var rejectedRowCount: Int { rejectedRowNumbers.count }

    public var hasBlockingMappingIssue: Bool {
        issues.contains { $0.rowNumber == nil && $0.isBlocking }
    }

    public var canCommit: Bool {
        !acceptedRows.isEmpty && !hasBlockingMappingIssue
    }

    public func addingIssues(_ additionalIssues: [ImportIssue]) -> ImportPreview {
        guard !additionalIssues.isEmpty else { return self }
        let allIssues = issues + additionalIssues
        let rejectedRows = Set(additionalIssues.compactMap(\.rowNumber))
        return ImportPreview(
            document: document,
            mapping: mapping,
            acceptedRows: acceptedRows.filter { !rejectedRows.contains($0.rowNumber) },
            issues: allIssues,
            strictMatching: strictMatching
        )
    }
}

public enum ImportError: LocalizedError, Equatable, Sendable {
    case unsupportedFileType
    case unreadableFile
    case emptyTable
    case invalidTableStructure(String)
    case cannotCommitPreview

    public var errorDescription: String? {
        switch self {
        case .unsupportedFileType: "仅支持 CSV 和 XLSX 文件。"
        case .unreadableFile: "所选文件无法读取。"
        case .emptyTable: "所选文件不包含有效表头。"
        case .invalidTableStructure(let reason): "表格结构无法识别：\(reason)"
        case .cannotCommitPreview: "导入预览中存在阻塞性的字段映射问题。"
        }
    }
}

public enum GradeImportField: String, CaseIterable, Codable, Hashable, Identifiable, Sendable {
    case studentID
    case studentNumber
    case name
    case score
    case status
    case comment

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .studentID: "学生内部ID"
        case .studentNumber: "学号"
        case .name: "学生姓名"
        case .score: "成绩"
        case .status: "状态"
        case .comment: "备注"
        }
    }
}

public struct GradeImportMapping: Codable, Equatable, Sendable {
    public var sourceToField: [String: GradeImportField]

    public init(sourceToField: [String: GradeImportField] = [:]) {
        self.sourceToField = sourceToField
    }

    public func field(for sourceColumn: String) -> GradeImportField? {
        sourceToField[sourceColumn]
    }

    public mutating func set(_ field: GradeImportField?, for sourceColumn: String) {
        if let field {
            sourceToField[sourceColumn] = field
        } else {
            sourceToField.removeValue(forKey: sourceColumn)
        }
    }

    public func sourceColumns(for field: GradeImportField) -> [String] {
        sourceToField.filter { $0.value == field }.map(\.key).sorted()
    }
}

public struct GradeImportAliasDictionary: Sendable {
    public var aliases: [GradeImportField: [String]]

    public init(aliases: [GradeImportField: [String]]? = nil) {
        self.aliases = aliases ?? Self.defaultAliases
    }

    public func proposedMapping(for headers: [String]) -> GradeImportMapping {
        var mapping = GradeImportMapping()
        for header in headers {
            let normalized = ValueNormalizer.normalizedHeader(header)
            let matches = aliases.filter { _, values in
                values.contains { ValueNormalizer.normalizedHeader($0) == normalized }
            }.map(\.key)
            if matches.count == 1, let field = matches.first {
                mapping.set(field, for: header)
            }
        }
        return mapping
    }

    public func identityRole(for header: String) -> GradeIdentityField? {
        let components = header.split(separator: "/").map(String.init)
        let normalizedCandidates = (components + [header]).map(ValueNormalizer.normalizedHeader)
        let identityAliases: [(GradeIdentityField, [String])] = [
            (.studentID, Self.defaultAliases[.studentID] ?? []),
            (.studentNumber, Self.defaultAliases[.studentNumber] ?? []),
            (.name, (Self.defaultAliases[.name] ?? []) + ["学生名称"]),
            (.className, Array(GradeHeaderLexicon.className))
        ]
        let matches = identityAliases.filter { field, aliases in
            let exactAlias = aliases.contains { alias in normalizedCandidates.contains(ValueNormalizer.normalizedHeader(alias)) }
            guard field == .name else { return exactAlias }
            let studentNameLike = normalizedCandidates.contains { candidate in
                candidate.contains("姓名")
                    && !["家长", "联系人", "监护人", "父亲", "母亲"].contains(where: { candidate.contains($0) })
            }
            return exactAlias || studentNameLike
        }
        return matches.count == 1 ? matches.first?.0 : nil
    }

    public static let defaultAliases: [GradeImportField: [String]] = [
        .studentID: ["student_id", "学生ID", "学生标识", "学生内部ID"],
        .studentNumber: ["学号", "学籍号", "学生学号", "编号", "student number", "student_number"],
        .name: ["姓名", "学生姓名", "学生", "name"],
        .score: ["成绩", "分数", "得分", "score", "score_value"],
        .status: ["状态", "成绩状态", "考勤状态", "score status", "score_status"],
        .comment: ["备注", "评语", "说明", "comment", "备注说明"]
    ]
}

/// 所有“表头词 → 列角色”的词表集中在这里，新增同义词只改这一处。
/// 不枚举具体科目（语文/数学是自由文本），只枚举角色词根。
public enum GradeHeaderLexicon {
    public static let score: Set<String> = ["成绩", "分数", "得分", "总分", "score", "scorevalue"]
    public static let total: Set<String> = ["总分", "总成绩", "total", "totalscore"]
    public static let subject: Set<String> = ["学科", "学科名称", "考试学科", "科目", "科目名称", "考试科目", "考试科目名称", "课程", "课程名称", "course"]
    public static let status: Set<String> = ["状态", "成绩状态", "考勤状态", "scorestatus"]
    public static let comment: Set<String> = ["备注", "评语", "说明", "comment"]
    public static let className: Set<String> = ["班级", "班名", "行政班", "所在班级", "班级名称", "class", "class_name", "classname"]
    public static let classRank: Set<String> = ["班名次", "班级名次", "班内名次", "全班名次", "本班名次", "班排名", "班级排名", "班内排名", "本班排名", "班次", "班级次", "classrank", "classranking"]
    public static let schoolRank: Set<String> = ["校名次", "学校名次", "校内名次", "全校名次", "校排名", "学校排名", "校内排名", "学校内排名", "校次", "学校次", "全校次", "schoolrank", "schoolranking"]
    public static let changeMarkers: [String] = ["进退步", "升降", "变化"]
    public static let nonGrade: Set<String> = ["序号", "序", "排名", "名次", "排名号", "row", "rownum", "ordinal", "rank", "校名", "学校名", "学校名称", "school", "schoolname", "准考证号", "准考证号码", "考号", "准考证", "自定义考号", "考生号", "报名号", "admissionticketnumber", "examticketnumber"]
}

public enum GradeImportMode: String, CaseIterable, Codable, Hashable, Sendable {
    case create
    case update

    public var displayName: String {
        switch self {
        case .create: "创建新测验"
        case .update: "更新已有测验"
        }
    }
}

public struct NormalizedGradeImportRow: Codable, Equatable, Sendable {
    public let rowNumber: Int
    public let studentID: String?
    public let studentNumber: String?
    public let name: String?
    public let scoreValue: Double?
    public let scoreStatus: ScoreStatus?
    public let comment: String?

    public init(rowNumber: Int, studentID: String? = nil, studentNumber: String? = nil, name: String? = nil, scoreValue: Double? = nil, scoreStatus: ScoreStatus? = nil, comment: String? = nil) {
        self.rowNumber = rowNumber
        self.studentID = studentID
        self.studentNumber = studentNumber
        self.name = name
        self.scoreValue = scoreValue
        self.scoreStatus = scoreStatus
        self.comment = comment
    }

    public var hasScoreValue: Bool { scoreValue != nil || scoreStatus == .absent || scoreStatus == .exempt }
}

public struct GradeImportPreview: Identifiable, Sendable {
    public let id: String
    public let document: ParsedImportDocument
    public let mapping: GradeImportMapping
    public let classID: String
    public let className: String?
    public let assessmentID: String?
    public let assessmentTitle: String
    public let assessmentDate: String?
    public let maximumScore: Double
    public let mode: GradeImportMode
    public let acceptedRows: [NormalizedGradeImportRow]
    public let issues: [ImportIssue]
    public let strictMatching: Bool

    public init(document: ParsedImportDocument, mapping: GradeImportMapping, classID: String, className: String? = nil, assessmentID: String? = nil, assessmentTitle: String, assessmentDate: String? = nil, maximumScore: Double = 100, mode: GradeImportMode, acceptedRows: [NormalizedGradeImportRow], issues: [ImportIssue], strictMatching: Bool) {
        self.id = document.sourceHash + "-" + classID + "-" + (assessmentID ?? mode.rawValue)
        self.document = document
        self.mapping = mapping
        self.classID = classID
        self.className = className
        self.assessmentID = assessmentID
        self.assessmentTitle = assessmentTitle
        self.assessmentDate = assessmentDate
        self.maximumScore = maximumScore
        self.mode = mode
        self.acceptedRows = acceptedRows
        self.issues = issues
        self.strictMatching = strictMatching
    }

    public var rejectedRowNumbers: [Int] { Array(Set(issues.compactMap(\.rowNumber))).sorted() }
    public var rejectedRowCount: Int { rejectedRowNumbers.count }
    public var hasBlockingIssue: Bool { issues.contains { $0.rowNumber == nil && $0.isBlocking } }
    public var canCommit: Bool { !acceptedRows.isEmpty && !hasBlockingIssue }

    public func addingIssues(_ additionalIssues: [ImportIssue]) -> GradeImportPreview {
        guard !additionalIssues.isEmpty else { return self }
        let rejectedRows = Set(additionalIssues.compactMap(\.rowNumber))
        return GradeImportPreview(
            document: document,
            mapping: mapping,
            classID: classID,
            className: className,
            assessmentID: assessmentID,
            assessmentTitle: assessmentTitle,
            assessmentDate: assessmentDate,
            maximumScore: maximumScore,
            mode: mode,
            acceptedRows: acceptedRows.filter { !rejectedRows.contains($0.rowNumber) },
            issues: issues + additionalIssues,
            strictMatching: strictMatching
        )
    }
}

public struct GradeImportRequest: Sendable {
    public let sourceFilename: String?
    public let sourceHash: String
    public let classID: String
    public let assessmentID: String?
    public let assessmentTitle: String
    public let assessmentDate: String?
    public let maximumScore: Double
    public let mode: GradeImportMode
    public let rows: [NormalizedGradeImportRow]
    public let rejectedRowCount: Int

    public init(sourceFilename: String?, sourceHash: String, classID: String, assessmentID: String?, assessmentTitle: String, assessmentDate: String? = nil, maximumScore: Double = 100, mode: GradeImportMode, rows: [NormalizedGradeImportRow], rejectedRowCount: Int) {
        self.sourceFilename = sourceFilename
        self.sourceHash = sourceHash
        self.classID = classID
        self.assessmentID = assessmentID
        self.assessmentTitle = assessmentTitle
        self.assessmentDate = assessmentDate
        self.maximumScore = maximumScore
        self.mode = mode
        self.rows = rows
        self.rejectedRowCount = rejectedRowCount
    }
}

public struct GradeImportResult: Identifiable, Codable, Equatable, Sendable {
    public let importID: String
    public let assessmentID: String
    public let assessmentIDs: [String]
    public let sourceFilename: String?
    public let sourceHash: String
    public let insertedCount: Int
    public let updatedCount: Int
    public let skippedCount: Int
    public let rejectedCount: Int
    public let reviewedRowNumbers: [Int]

    public var id: String { importID }

    public init(importID: String, assessmentID: String, sourceFilename: String?, sourceHash: String, insertedCount: Int, updatedCount: Int, skippedCount: Int = 0, rejectedCount: Int, reviewedRowNumbers: [Int] = [], assessmentIDs: [String]? = nil) {
        self.importID = importID
        self.assessmentID = assessmentID
        self.assessmentIDs = assessmentIDs ?? [assessmentID]
        self.sourceFilename = sourceFilename
        self.sourceHash = sourceHash
        self.insertedCount = insertedCount
        self.updatedCount = updatedCount
        self.skippedCount = skippedCount
        self.rejectedCount = rejectedCount
        self.reviewedRowNumbers = reviewedRowNumbers
    }

    private enum CodingKeys: String, CodingKey { case importID, assessmentID, assessmentIDs, sourceFilename, sourceHash, insertedCount, updatedCount, skippedCount, rejectedCount, reviewedRowNumbers }
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let assessmentID = try values.decode(String.self, forKey: .assessmentID)
        self.init(importID: try values.decode(String.self, forKey: .importID), assessmentID: assessmentID, sourceFilename: try values.decodeIfPresent(String.self, forKey: .sourceFilename), sourceHash: try values.decode(String.self, forKey: .sourceHash), insertedCount: try values.decode(Int.self, forKey: .insertedCount), updatedCount: try values.decode(Int.self, forKey: .updatedCount), skippedCount: try values.decodeIfPresent(Int.self, forKey: .skippedCount) ?? 0, rejectedCount: try values.decode(Int.self, forKey: .rejectedCount), reviewedRowNumbers: try values.decodeIfPresent([Int].self, forKey: .reviewedRowNumbers) ?? [], assessmentIDs: try values.decodeIfPresent([String].self, forKey: .assessmentIDs))
    }
}
