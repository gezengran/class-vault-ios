import CryptoKit
import Foundation

/// Normalizes the deliberately small, one-class/one-assessment grade file.
/// File loading remains shared with the roster importer; this type owns only
/// grade-specific mapping and validation.
public struct GradeImportService: Sendable {
    public let aliasDictionary: GradeImportAliasDictionary
    private let fileLoader: ImportService

    public init(aliasDictionary: GradeImportAliasDictionary = GradeImportAliasDictionary()) {
        self.aliasDictionary = aliasDictionary
        fileLoader = ImportService()
    }

    public func load(url: URL) throws -> ParsedImportDocument {
        try fileLoader.load(url: url)
    }

    public func buildPreview(
        from document: ParsedImportDocument,
        classID: String,
        className: String? = nil,
        assessmentID: String? = nil,
        assessmentTitle: String,
        assessmentDate: String? = nil,
        maximumScore: Double = 100,
        mode: GradeImportMode = .create,
        mapping suppliedMapping: GradeImportMapping? = nil,
        strictMatching: Bool = false
    ) -> GradeImportPreview {
        let mapping = suppliedMapping ?? aliasDictionary.proposedMapping(for: document.headers)
        var issues = mappingIssues(mapping: mapping, headers: document.headers, mode: mode, assessmentID: assessmentID, title: assessmentTitle, maximumScore: maximumScore)
        var candidates: [NormalizedGradeImportRow] = []

        for (offset, values) in document.rows.enumerated() {
            let rowNumber = document.headerRowNumber + offset + 1
            var rowIssues: [ImportIssue] = []
            let studentID = value(for: .studentID, headers: document.headers, values: values, mapping: mapping)
            let studentNumber = value(for: .studentNumber, headers: document.headers, values: values, mapping: mapping)
            let name = value(for: .name, headers: document.headers, values: values, mapping: mapping)
            let rawScore = value(for: .score, headers: document.headers, values: values, mapping: mapping)
            let rawStatus = value(for: .status, headers: document.headers, values: values, mapping: mapping)
            let comment = value(for: .comment, headers: document.headers, values: values, mapping: mapping)

            if studentNumber == nil && studentID == nil {
                rowIssues.append(ImportIssue(rowNumber: rowNumber, code: "missing_student_identity", message: "成绩导入必须包含学生 ID 或学号；姓名仅用于核对，不能作为匹配键。"))
            }
            if strictMatching && studentNumber == nil {
                rowIssues.append(ImportIssue(rowNumber: rowNumber, code: "missing_student_number", message: "严格匹配模式下必须填写学号。"))
            }

            let parsedStatus = parseStatus(rawStatus)
            if rawStatus != nil && parsedStatus == nil {
                rowIssues.append(ImportIssue(rowNumber: rowNumber, code: "invalid_score_status", message: "成绩状态只能是正常、缺考或免考。"))
            }

            var scoreValue: Double?
            if let rawScore {
                let normalizedScore = rawScore.replacingOccurrences(of: ",", with: "")
                if let score = Double(normalizedScore) {
                    scoreValue = score
                    if score < 0 {
                        rowIssues.append(ImportIssue(rowNumber: rowNumber, code: "negative_score", message: "成绩不能小于 0。"))
                    }
                    if parsedStatus == .absent || parsedStatus == .exempt {
                        rowIssues.append(ImportIssue(rowNumber: rowNumber, code: "status_has_score", message: "缺考或免考记录不能同时填写数值成绩。"))
                    }
                } else {
                    rowIssues.append(ImportIssue(rowNumber: rowNumber, code: "invalid_score", message: "成绩必须是数字；缺考或免考请使用状态列。"))
                }
            } else if parsedStatus == .scored {
                rowIssues.append(ImportIssue(rowNumber: rowNumber, code: "status_without_score", message: "正常成绩必须填写数值；空白成绩请留空状态。"))
            }

            issues.append(contentsOf: rowIssues)
            candidates.append(
                NormalizedGradeImportRow(
                    rowNumber: rowNumber,
                    studentID: studentID,
                    studentNumber: studentNumber,
                    name: name,
                    scoreValue: scoreValue,
                    scoreStatus: parsedStatus,
                    comment: comment
                )
            )
        }

        addDuplicateIssues(to: &issues, candidates: candidates)
        let rejectedRows = Set(issues.compactMap(\.rowNumber).filter { row in
            issues.contains { $0.rowNumber == row && $0.isBlocking }
        })

        return GradeImportPreview(
            document: document,
            mapping: mapping,
            classID: classID,
            className: className,
            assessmentID: assessmentID,
            assessmentTitle: ValueNormalizer.optionalText(assessmentTitle) ?? "",
            assessmentDate: ValueNormalizer.optionalText(assessmentDate),
            maximumScore: maximumScore,
            mode: mode,
            acceptedRows: candidates.filter { !rejectedRows.contains($0.rowNumber) },
            issues: issues,
            strictMatching: strictMatching
        )
    }

    private func mappingIssues(mapping: GradeImportMapping, headers: [String], mode: GradeImportMode, assessmentID: String?, title: String, maximumScore: Double) -> [ImportIssue] {
        var issues: [ImportIssue] = []
        if mapping.sourceColumns(for: .score).isEmpty {
            issues.append(ImportIssue(rowNumber: nil, code: "missing_score_mapping", message: "请将一个源数据列映射为成绩。"))
        }
        if mapping.sourceColumns(for: .studentNumber).isEmpty && mapping.sourceColumns(for: .studentID).isEmpty {
            issues.append(ImportIssue(rowNumber: nil, code: "missing_identity_mapping", message: "请将源数据列映射为学生 ID 或学号；姓名不能作为匹配键。"))
        }
        for field in GradeImportField.allCases where mapping.sourceColumns(for: field).count > 1 {
            issues.append(ImportIssue(rowNumber: nil, code: "ambiguous_grade_mapping", message: "字段“" + field.displayName + "”只能映射一个源数据列。"))
        }
        if mode == .update && ValueNormalizer.optionalText(assessmentID) == nil {
            issues.append(ImportIssue(rowNumber: nil, code: "missing_assessment_mapping", message: "更新测验时必须选择已有测验。"))
        }
        if ValueNormalizer.optionalText(title) == nil {
            issues.append(ImportIssue(rowNumber: nil, code: "missing_assessment_title", message: "请填写测验名称。"))
        }
        if maximumScore <= 0 || !maximumScore.isFinite {
            issues.append(ImportIssue(rowNumber: nil, code: "invalid_maximum_score", message: "最高分必须是大于 0 的数字。"))
        }
        let mappedHeaders = Set(mapping.sourceToField.keys)
        for header in headers where !mappedHeaders.contains(header) {
            issues.append(ImportIssue(rowNumber: nil, code: "unmapped_grade_column", message: "源数据列“" + header + "”未映射，导入时将忽略。", severity: .warning))
        }
        return issues
    }

    private func value(for field: GradeImportField, headers: [String], values: [String], mapping: GradeImportMapping) -> String? {
        guard let column = headers.first(where: { mapping.field(for: $0) == field }),
              let index = headers.firstIndex(of: column), values.indices.contains(index) else { return nil }
        return ValueNormalizer.optionalText(values[index])
    }

    private func parseStatus(_ value: String?) -> ScoreStatus? {
        guard let value = ValueNormalizer.optionalText(value)?.lowercased() else { return nil }
        switch value {
        case "缺考", "absent", "缺席": return .absent
        case "免考", "exempt", "免试": return .exempt
        case "正常", "已评分", "scored", "score", "有": return .scored
        default: return nil
        }
    }

    private func addDuplicateIssues(to issues: inout [ImportIssue], candidates: [NormalizedGradeImportRow]) {
        var groups: [String: [NormalizedGradeImportRow]] = [:]
        for candidate in candidates {
            if let studentID = ValueNormalizer.normalizedMatchValue(candidate.studentID) {
                groups["student-id:\(studentID)", default: []].append(candidate)
            } else if let studentNumber = ValueNormalizer.normalizedMatchValue(candidate.studentNumber) {
                groups["student-number:\(studentNumber)", default: []].append(candidate)
            }
        }
        for rows in groups.values where rows.count > 1 {
            let signatures = Set(rows.map { "\($0.scoreValue.map(format) ?? "")|\($0.scoreStatus?.rawValue ?? "")|\($0.comment ?? "")" })
            for row in signatures.count > 1 ? rows : Array(rows.dropFirst()) {
                issues.append(ImportIssue(rowNumber: row.rowNumber, code: signatures.count > 1 ? "conflicting_grade_duplicate" : "duplicate_grade_row", message: signatures.count > 1 ? "同一学生的重复成绩内容相互冲突。" : "发现重复成绩行，只使用第一行记录。"))
            }
        }
    }

    private func format(_ value: Double) -> String {
        value.rounded() == value ? String(Int(value)) : String(value)
    }
}

// MARK: - 已确认的列布局

/// 用户确认过一次的“表头 → 列角色”布局。同一学校/平台下次导出同样的表头时直接套用，
/// 避免重复推断；表头变了签名就变，不会误用旧布局。
public struct GradeImportLayoutProfile: Codable, Hashable, Sendable {
    public struct Definition: Codable, Hashable, Sendable {
        public var label: String
        public var kind: AssessmentKind
        public var maximumScore: Double
        public init(label: String, kind: AssessmentKind, maximumScore: Double) {
            self.label = label; self.kind = kind; self.maximumScore = maximumScore
        }
    }

    public var signature: String
    public var sheetName: String
    public var headerLabels: [String]
    public var roles: [String: GradeColumnRole]
    public var definitions: [String: Definition]
    public var savedAt: Date

    public init(signature: String, sheetName: String, headerLabels: [String], roles: [String: GradeColumnRole], definitions: [String: Definition], savedAt: Date) {
        self.signature = signature; self.sheetName = sheetName; self.headerLabels = headerLabels
        self.roles = roles; self.definitions = definitions; self.savedAt = savedAt
    }
}

public struct GradeImportLayoutStore {
    private let defaults: UserDefaults
    private let storageKey = "classvault.gradeLayoutProfiles.v1"
    private let limit = 30

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public static func signature(sheetName: String, columns: [SourceColumn]) -> String {
        let payload = ([sheetName] + columns.map(\.displayLabel)).joined(separator: "\u{1F}")
        return SHA256.hash(data: Data(payload.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    public func profile(for signature: String) -> GradeImportLayoutProfile? {
        load()[signature]
    }

    public func save(_ profile: GradeImportLayoutProfile) {
        var profiles = load()
        profiles[profile.signature] = profile
        let trimmed = profiles.values
            .sorted { $0.savedAt > $1.savedAt }
            .prefix(limit)
        let kept = Dictionary(uniqueKeysWithValues: trimmed.map { ($0.signature, $0) })
        guard let data = try? JSONEncoder().encode(kept) else { return }
        defaults.set(data, forKey: storageKey)
    }

    /// 只保存带成绩列的布局；没有成绩列的文件（名单、统计表）不值得记忆。
    public func makeProfile(plan: GradeImportMappingPlan, sheetName: String, columns: [SourceColumn]) -> GradeImportLayoutProfile? {
        let hasScore = plan.columnRoles.values.contains { role in
            if case .score = role { return true }
            return false
        }
        guard hasScore else { return nil }
        let definitions = Dictionary(uniqueKeysWithValues: plan.scoreDefinitions.map { definition in
            (definition.id, GradeImportLayoutProfile.Definition(label: definition.label, kind: definition.kind, maximumScore: definition.maximumScore))
        })
        return GradeImportLayoutProfile(
            signature: Self.signature(sheetName: sheetName, columns: columns),
            sheetName: sheetName,
            headerLabels: columns.map(\.displayLabel),
            roles: plan.columnRoles,
            definitions: definitions,
            savedAt: Date()
        )
    }

    /// 把旧布局套到新计划上；只覆盖布局里出现过的列，新增列保留自动识别结果。
    public func applying(_ profile: GradeImportLayoutProfile, to plan: GradeImportMappingPlan) -> GradeImportMappingPlan {
        var plan = plan
        var definitions = plan.scoreDefinitions
        for (id, snapshot) in profile.definitions {
            if let index = definitions.firstIndex(where: { $0.id == id }) {
                definitions[index].label = snapshot.label
                definitions[index].kind = snapshot.kind
                definitions[index].maximumScore = snapshot.maximumScore
            } else {
                definitions.append(ScoreDefinition(id: id, label: snapshot.label, kind: snapshot.kind, maximumScore: snapshot.maximumScore))
            }
        }
        var roles = plan.columnRoles
        for (columnID, role) in profile.roles {
            if case .score(let id) = role, !definitions.contains(where: { $0.id == id }) { continue }
            roles[columnID] = role
        }
        let usedDefinitionIDs = Set(roles.values.compactMap { role -> String? in
            switch role {
            case .score(let id), .status(let id), .comment(let id): return id
            default: return nil
            }
        })
        definitions.removeAll { !usedDefinitionIDs.contains($0.id) }
        plan.columnRoles = roles
        plan.scoreDefinitions = definitions
        var confidence = plan.columnConfidence ?? [:]
        for columnID in profile.roles.keys { confidence[columnID] = 1.0 }
        plan.columnConfidence = confidence
        return plan
    }

    private func load() -> [String: GradeImportLayoutProfile] {
        guard let data = defaults.data(forKey: storageKey),
              let profiles = try? JSONDecoder().decode([String: GradeImportLayoutProfile].self, from: data) else {
            return [:]
        }
        return profiles
    }
}
