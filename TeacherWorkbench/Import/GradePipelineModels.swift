import Foundation

// MARK: - Workbook source

public struct RawCellAddress: Codable, Hashable, Comparable, Sendable {
    public let row: Int
    public let column: Int

    public init(row: Int, column: Int) { self.row = row; self.column = column }

    public static func < (lhs: RawCellAddress, rhs: RawCellAddress) -> Bool {
        lhs.row == rhs.row ? lhs.column < rhs.column : lhs.row < rhs.row
    }
}

public struct RawCell: Codable, Hashable, Sendable {
    public let address: RawCellAddress
    public let value: String
    public init(row: Int, column: Int, value: String) {
        address = RawCellAddress(row: row, column: column); self.value = value
    }
}

public struct MergedCellRange: Codable, Hashable, Sendable {
    public let firstRow: Int
    public let firstColumn: Int
    public let lastRow: Int
    public let lastColumn: Int
    public init(firstRow: Int, firstColumn: Int, lastRow: Int, lastColumn: Int) {
        self.firstRow = firstRow; self.firstColumn = firstColumn
        self.lastRow = lastRow; self.lastColumn = lastColumn
    }
    public func contains(row: Int, column: Int) -> Bool {
        (firstRow...lastRow).contains(row) && (firstColumn...lastColumn).contains(column)
    }
}

public struct RawWorksheet: Codable, Hashable, Sendable, Identifiable {
    public let id: String
    public let displayName: String
    public let cells: [RawCell]
    public let mergedRanges: [MergedCellRange]

    public init(id: String, displayName: String, cells: [RawCell], mergedRanges: [MergedCellRange] = []) {
        self.id = id; self.displayName = displayName; self.cells = cells.sorted { $0.address < $1.address }
        self.mergedRanges = mergedRanges
    }

    public func value(row: Int, column: Int) -> String? {
        let target = RawCellAddress(row: row, column: column)
        var low = 0
        var high = cells.count
        while low < high {
            let middle = (low + high) / 2
            if cells[middle].address < target { low = middle + 1 } else { high = middle }
        }
        return cells.indices.contains(low) && cells[low].address == target ? cells[low].value : nil
    }

    public var rowBounds: ClosedRange<Int>? {
        guard let min = cells.map(\.address.row).min(), let max = cells.map(\.address.row).max() else { return nil }
        return min...max
    }

    public var columnBounds: ClosedRange<Int>? {
        guard let min = cells.map(\.address.column).min(), let max = cells.map(\.address.column).max() else { return nil }
        return min...max
    }
}

public struct RawWorkbook: Codable, Hashable, Sendable {
    public let sourceFilename: String?
    public let contentHash: String
    public let worksheets: [RawWorksheet]
    public init(sourceFilename: String?, contentHash: String, worksheets: [RawWorksheet]) {
        self.sourceFilename = sourceFilename; self.contentHash = contentHash; self.worksheets = worksheets
    }
}

public struct SourceLocation: Codable, Hashable, Sendable {
    public let worksheetID: String
    public let row: Int
    public let column: Int
    public init(worksheetID: String, row: Int, column: Int) {
        self.worksheetID = worksheetID; self.row = row; self.column = column
    }
}

public struct SourceColumn: Codable, Hashable, Sendable, Identifiable {
    public let id: String
    public let worksheetID: String
    public let column: Int
    public let headerComponents: [String]
    public let displayLabel: String

    public init(worksheetID: String, column: Int, headerComponents: [String]) {
        self.worksheetID = worksheetID; self.column = column
        id = "\(worksheetID):c\(column)"
        self.headerComponents = headerComponents
        displayLabel = headerComponents.filter { !$0.isEmpty }.joined(separator: " / ")
    }
}

public struct TableSelection: Codable, Hashable, Sendable {
    public var worksheetID: String
    public var headerRows: ClosedRange<Int>
    public var dataRows: ClosedRange<Int>
    public var excludedRows: Set<Int>
    public var excludedColumns: Set<Int>
    public var inferredMetadata: [String: String]

    public init(worksheetID: String, headerRows: ClosedRange<Int>, dataRows: ClosedRange<Int>, excludedRows: Set<Int> = [], excludedColumns: Set<Int> = [], inferredMetadata: [String: String] = [:]) {
        self.worksheetID = worksheetID; self.headerRows = headerRows; self.dataRows = dataRows
        self.excludedRows = excludedRows; self.excludedColumns = excludedColumns; self.inferredMetadata = inferredMetadata
    }
}

public struct TableCandidate: Codable, Hashable, Sendable, Identifiable {
    public let selection: TableSelection
    public let score: Int
    public let reasons: [String]
    public var id: String { "\(selection.worksheetID):\(selection.headerRows.lowerBound)-\(selection.headerRows.upperBound):\(selection.dataRows.lowerBound)-\(selection.dataRows.upperBound)" }
}

public struct GradeWorkbookProposal: Codable, Hashable, Sendable, Identifiable {
    public let workbook: RawWorkbook
    public let candidates: [TableCandidate]
    public var id: String { workbook.contentHash }
    public init(workbook: RawWorkbook, candidates: [TableCandidate]) { self.workbook = workbook; self.candidates = candidates }
}

// MARK: - Editable mapping

public enum GradeIdentityField: String, Codable, CaseIterable, Hashable, Sendable {
    case studentID, studentNumber, name, className
}

public enum AssessmentKind: String, Codable, CaseIterable, Hashable, Sendable {
    case subjectScore = "subject_score"
    case total = "total"
}

public enum AssessmentImportAction: String, Codable, Hashable, Sendable { case create, update }

public struct ScoreDefinition: Codable, Hashable, Sendable, Identifiable {
    public let id: String
    public var label: String
    public var kind: AssessmentKind
    public var maximumScore: Double
    public var action: AssessmentImportAction
    public var targetAssessmentID: String?
    public var expectedTargetUpdatedAt: String?

    public init(id: String = UUID().uuidString, label: String, kind: AssessmentKind = .subjectScore, maximumScore: Double = 100, action: AssessmentImportAction = .create, targetAssessmentID: String? = nil, expectedTargetUpdatedAt: String? = nil) {
        self.id = id; self.label = label; self.kind = kind; self.maximumScore = maximumScore
        self.action = action; self.targetAssessmentID = targetAssessmentID; self.expectedTargetUpdatedAt = expectedTargetUpdatedAt
    }

    public mutating func setAction(_ action: AssessmentImportAction) {
        self.action = action
        expectedTargetUpdatedAt = nil
        if action == .create { targetAssessmentID = nil }
    }

    public mutating func setTargetAssessmentID(_ assessmentID: String?) {
        targetAssessmentID = assessmentID
        expectedTargetUpdatedAt = nil
    }

    public var canonicalTargetAssessmentID: String? {
        action == .update ? targetAssessmentID : nil
    }

    public var canonicalizedForCommit: ScoreDefinition {
        var copy = self
        if action == .create { copy.setAction(.create) }
        return copy
    }
}

public enum GradeColumnRole: Codable, Hashable, Sendable {
    case identity(GradeIdentityField)
    case score(scoreDefinitionID: String)
    case subject
    case classRank
    case schoolRank
    case subjectClassRank(subject: String?)
    case subjectSchoolRank(subject: String?)
    case status(scoreDefinitionID: String)
    case comment(scoreDefinitionID: String)
    case ignored
}

public struct GradeExamMetadata: Codable, Hashable, Sendable {
    public var examID: String?
    public var title: String
    public var assessmentDate: String?
    public var schoolTerm: String?
    public var confirmedClassID: String
    public var confirmedClassName: String?
    public var nameMatchingEnabled: Bool
    public var expectedExamUpdatedAt: String?

    public init(examID: String? = nil, title: String, assessmentDate: String? = nil, schoolTerm: String? = nil, confirmedClassID: String, confirmedClassName: String? = nil, nameMatchingEnabled: Bool = true, expectedExamUpdatedAt: String? = nil) {
        self.examID = examID; self.title = title; self.assessmentDate = assessmentDate; self.schoolTerm = schoolTerm
        self.confirmedClassID = confirmedClassID; self.confirmedClassName = confirmedClassName; self.nameMatchingEnabled = nameMatchingEnabled; self.expectedExamUpdatedAt = expectedExamUpdatedAt
    }
}

public struct GradeImportMappingPlan: Codable, Hashable, Sendable {
    public var selection: TableSelection
    public var columnRoles: [String: GradeColumnRole]
    public var scoreDefinitions: [ScoreDefinition]
    public var metadata: GradeExamMetadata
    /// 每列角色判定的把握（0–1）。缺失表示按 1.0 处理（旧数据/手动计划）。
    public var columnConfidence: [String: Double]?

    public init(selection: TableSelection, columnRoles: [String: GradeColumnRole] = [:], scoreDefinitions: [ScoreDefinition] = [], metadata: GradeExamMetadata, columnConfidence: [String: Double]? = nil) {
        self.selection = selection; self.columnRoles = columnRoles; self.scoreDefinitions = scoreDefinitions; self.metadata = metadata
        self.columnConfidence = columnConfidence
    }

    public mutating func removeScoreDefinition(id: String) {
        scoreDefinitions.removeAll { $0.id == id }
        let mappedColumns = columnRoles.compactMap { columnID, role -> String? in
            switch role {
            case .score(let definitionID), .status(let definitionID), .comment(let definitionID):
                return definitionID == id ? columnID : nil
            default:
                return nil
            }
        }
        for columnID in mappedColumns { columnRoles[columnID] = .ignored }
    }
}

public struct GradePipelineIssue: Codable, Hashable, Sendable, Identifiable {
    public enum Severity: String, Codable, Hashable, Sendable { case error, warning }
    public let id: String
    public let severity: Severity
    public let code: String
    public let message: String
    public let sourceLocations: [SourceLocation]
    public let recordID: String?
    public let scoreDefinitionID: String?
    public let rowLevel: Bool

    public init(severity: Severity = .error, code: String, message: String, sourceLocations: [SourceLocation] = [], recordID: String? = nil, scoreDefinitionID: String? = nil, rowLevel: Bool = false) {
        self.severity = severity; self.code = code; self.message = message; self.sourceLocations = sourceLocations
        self.recordID = recordID; self.scoreDefinitionID = scoreDefinitionID; self.rowLevel = rowLevel
        id = "\(code):\(recordID ?? "global"):\(sourceLocations.map { "\($0.worksheetID)-\($0.row)-\($0.column)" }.joined(separator: ","))"
    }
    public var isBlocking: Bool { severity == .error }
}

public struct GradeIdentityInput: Codable, Hashable, Sendable {
    public let studentID: String?
    public let studentNumber: String?
    public let name: String?
    public let className: String?
    public let sourceLocations: [SourceLocation]
}

public enum GradeRecordOperation: Codable, Hashable, Sendable {
    case setScore(Double)
    case setStatus(ScoreStatus)
    case noChange
}

public struct NormalizedGradeRecord: Codable, Hashable, Sendable, Identifiable {
    public let id: String
    public let sourceRowID: String
    public let identity: GradeIdentityInput
    public let scoreDefinitionID: String
    public let subject: String
    public let operation: GradeRecordOperation
    public let classRank: Int?
    public let schoolRank: Int?
    public let classRankScope: GradeRankScope
    public let schoolRankScope: GradeRankScope
    public let comment: String?
    public let sourceLocations: [SourceLocation]

    public init(id: String, sourceRowID: String, identity: GradeIdentityInput, scoreDefinitionID: String, subject: String = "", operation: GradeRecordOperation, classRank: Int? = nil, schoolRank: Int? = nil, classRankScope: GradeRankScope = .overall, schoolRankScope: GradeRankScope = .overall, comment: String? = nil, sourceLocations: [SourceLocation]) {
        self.id = id
        self.sourceRowID = sourceRowID
        self.identity = identity
        self.scoreDefinitionID = scoreDefinitionID
        self.subject = subject
        self.operation = operation
        self.classRank = classRank
        self.schoolRank = schoolRank
        self.classRankScope = classRankScope
        self.schoolRankScope = schoolRankScope
        self.comment = comment
        self.sourceLocations = sourceLocations
    }
}

// MARK: - Resolution and confirmation

public struct GradeStudentCandidate: Codable, Hashable, Sendable, Identifiable {
    public let id: String
    public let studentNumber: String?
    public let name: String
    public init(id: String, studentNumber: String?, name: String) { self.id = id; self.studentNumber = studentNumber; self.name = name }
}

public enum GradeStudentResolution: Codable, Hashable, Sendable {
    case uniquelyResolved(studentID: String, method: String)
    case ambiguous(candidates: [GradeStudentCandidate])
    case unmatched
    case conflictingIdentity
}

public struct ResolvedGradeRecord: Codable, Hashable, Sendable, Identifiable {
    public let record: NormalizedGradeRecord
    public let studentID: String
    public let resolutionMethod: String
    public let sourceIdentity: GradeIdentityInput
    public var id: String { record.id }
}

public struct ExcludedGradeRecord: Codable, Hashable, Sendable, Identifiable {
    public let recordID: String
    public let reasonCode: String
    public let reason: String
    public let sourceLocations: [SourceLocation]
    public var id: String { "\(recordID):\(reasonCode)" }
}

public struct AssessmentCommitOperation: Codable, Hashable, Sendable, Identifiable {
    public let scoreDefinitionID: String
    public let assessmentID: String?
    public let action: AssessmentImportAction
    public let label: String
    public let kind: AssessmentKind
    public let maximumScore: Double
    public let expectedUpdatedAt: String?
    public var id: String { scoreDefinitionID }
}

public struct PlannedScoreOperation: Codable, Hashable, Sendable, Identifiable {
    public let scoreDefinitionID: String
    public let assessmentID: String?
    public let studentID: String
    public let operation: GradeRecordOperation
    public let classRank: Int?
    public let schoolRank: Int?
    public let classRankScope: GradeRankScope
    public let schoolRankScope: GradeRankScope
    public let comment: String?
    public let recordID: String
    public let sourceLocations: [SourceLocation]
    public var id: String { "\(scoreDefinitionID):\(studentID)" }

    public init(scoreDefinitionID: String, assessmentID: String?, studentID: String, operation: GradeRecordOperation, classRank: Int? = nil, schoolRank: Int? = nil, classRankScope: GradeRankScope = .overall, schoolRankScope: GradeRankScope = .overall, comment: String? = nil, recordID: String, sourceLocations: [SourceLocation]) {
        self.scoreDefinitionID = scoreDefinitionID
        self.assessmentID = assessmentID
        self.studentID = studentID
        self.operation = operation
        self.classRank = classRank
        self.schoolRank = schoolRank
        self.classRankScope = classRankScope
        self.schoolRankScope = schoolRankScope
        self.comment = comment
        self.recordID = recordID
        self.sourceLocations = sourceLocations
    }
}

public struct GradeImportCommitPlan: Codable, Hashable, Sendable {
    public let sourceFilename: String?
    public let sourceHash: String
    public let exam: GradeExamMetadata
    public let scoreDefinitions: [ScoreDefinition]
    public let assessments: [AssessmentCommitOperation]
    public let classID: String
    public let acceptedRecords: [ResolvedGradeRecord]
    public let scoreOperations: [PlannedScoreOperation]
    public let excludedRecords: [ExcludedGradeRecord]
    public let rejectedRecords: [ExcludedGradeRecord]
    public let issues: [GradePipelineIssue]
}

public struct GradeImportPipelinePreview: Codable, Hashable, Sendable {
    public let proposal: GradeWorkbookProposal
    public let mapping: GradeImportMappingPlan
    public let columns: [SourceColumn]
    public let normalizedRecords: [NormalizedGradeRecord]
    public let resolutions: [String: GradeStudentResolution]
    public let resolvedRecords: [ResolvedGradeRecord]
    public let excludedRecords: [ExcludedGradeRecord]
    public let issues: [GradePipelineIssue]
    public let commitPlan: GradeImportCommitPlan?
}
