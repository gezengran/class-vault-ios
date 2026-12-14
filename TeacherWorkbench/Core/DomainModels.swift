import Foundation

public struct StudentSummary: Identifiable, Codable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let className: String?
    public let studentNumber: String?
    public let gender: String?

    public init(
        id: String,
        name: String,
        className: String?,
        studentNumber: String?,
        gender: String? = nil
    ) {
        self.id = id
        self.name = name
        self.className = className
        self.studentNumber = studentNumber
        self.gender = gender
    }
}

public struct StudentDraft: Codable, Sendable, Equatable {
    public var name: String
    public var className: String?
    public var studentNumber: String?
    public var gender: String?
    public var idNumber: String?
    public var primarySchoolName: String?
    public var primarySchoolClass: String?
    public var familyAddress: String?

    public init(
        name: String = "",
        className: String? = nil,
        studentNumber: String? = nil,
        gender: String? = nil,
        idNumber: String? = nil,
        primarySchoolName: String? = nil,
        primarySchoolClass: String? = nil,
        familyAddress: String? = nil
    ) {
        self.name = name
        self.className = className
        self.studentNumber = studentNumber
        self.gender = gender
        self.idNumber = idNumber
        self.primarySchoolName = primarySchoolName
        self.primarySchoolClass = primarySchoolClass
        self.familyAddress = familyAddress
    }
}

public struct StudentDetails: Identifiable, Codable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let className: String?
    public let studentNumber: String?
    public let gender: String?
    public let idNumber: String?
    public let primarySchoolName: String?
    public let primarySchoolClass: String?
    public let familyAddress: String?
    public let contacts: [ParentContact]
    public let gradeHistory: [StudentGradeHistoryItem]

    public init(
        id: String,
        name: String,
        className: String?,
        studentNumber: String?,
        gender: String?,
        idNumber: String?,
        primarySchoolName: String?,
        primarySchoolClass: String?,
        familyAddress: String?,
        contacts: [ParentContact],
        gradeHistory: [StudentGradeHistoryItem] = []
    ) {
        self.id = id
        self.name = name
        self.className = className
        self.studentNumber = studentNumber
        self.gender = gender
        self.idNumber = idNumber
        self.primarySchoolName = primarySchoolName
        self.primarySchoolClass = primarySchoolClass
        self.familyAddress = familyAddress
        self.contacts = contacts
        self.gradeHistory = gradeHistory
    }

    public var bestAvailableClassName: String? {
        className
    }
}

public struct SchoolClassSummary: Identifiable, Codable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let schoolYear: String?
    public let gradeLevel: String?
    public let status: String

    public init(id: String, name: String, schoolYear: String? = nil, gradeLevel: String? = nil, status: String = "active") {
        self.id = id
        self.name = name
        self.schoolYear = schoolYear
        self.gradeLevel = gradeLevel
        self.status = status
    }
}

public struct AssessmentSummary: Identifiable, Codable, Hashable, Sendable {
    public let id: String
    public let examID: String?
    public let examTitle: String?
    public let classID: String
    public let title: String
    public let subject: String?
    public let kind: AssessmentKind
    public let assessmentDate: String?
    public let schoolTerm: String?
    public let maximumScore: Double
    public let status: String
    public let updatedAt: String?

    public init(id: String, classID: String, title: String, subject: String? = nil, assessmentDate: String? = nil, schoolTerm: String? = nil, maximumScore: Double = 100, status: String = "active", examID: String? = nil, examTitle: String? = nil, kind: AssessmentKind = .subjectScore, updatedAt: String? = nil) {
        self.id = id
        self.examID = examID
        self.examTitle = examTitle
        self.classID = classID
        self.title = title
        self.subject = subject
        self.kind = kind
        self.assessmentDate = assessmentDate
        self.schoolTerm = schoolTerm
        self.maximumScore = maximumScore
        self.status = status
        self.updatedAt = updatedAt
    }

    private enum CodingKeys: String, CodingKey { case id, examID, examTitle, classID, title, subject, kind, assessmentDate, schoolTerm, maximumScore, status, updatedAt }
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(String.self, forKey: .id)
        examID = try values.decodeIfPresent(String.self, forKey: .examID)
        examTitle = try values.decodeIfPresent(String.self, forKey: .examTitle)
        classID = try values.decode(String.self, forKey: .classID)
        title = try values.decode(String.self, forKey: .title)
        subject = try values.decodeIfPresent(String.self, forKey: .subject)
        kind = try values.decodeIfPresent(AssessmentKind.self, forKey: .kind) ?? .subjectScore
        assessmentDate = try values.decodeIfPresent(String.self, forKey: .assessmentDate)
        schoolTerm = try values.decodeIfPresent(String.self, forKey: .schoolTerm)
        maximumScore = try values.decodeIfPresent(Double.self, forKey: .maximumScore) ?? 100
        status = try values.decodeIfPresent(String.self, forKey: .status) ?? "active"
        updatedAt = try values.decodeIfPresent(String.self, forKey: .updatedAt)
    }
}

public struct ExamSummary: Identifiable, Codable, Hashable, Sendable {
    public let id: String
    public let classID: String
    public let title: String
    public let examDate: String?
    public let schoolTerm: String?
    public let status: String
    public let updatedAt: String?

    public init(id: String, classID: String, title: String, examDate: String? = nil, schoolTerm: String? = nil, status: String = "active", updatedAt: String? = nil) {
        self.id = id; self.classID = classID; self.title = title; self.examDate = examDate; self.schoolTerm = schoolTerm; self.status = status; self.updatedAt = updatedAt
    }
}

public enum ScoreStatus: String, CaseIterable, Codable, Hashable, Sendable {
    case scored
    case absent
    case exempt
    /// 扫描失败：文件里写作「未扫，不计排名」，没有分值，也不进排名与分母。
    case unscanned
    /// 被剔除：文件里写作「5，剔除」，保留原值信息但按不参与统计处理。
    case excluded
    case unscored

    public var displayName: String {
        switch self {
        case .scored: "已评分"
        case .absent: "缺考"
        case .exempt: "免考"
        case .unscanned: "未扫"
        case .excluded: "剔除"
        case .unscored: "未录入"
        }
    }

    /// 只有 `scored` 带分值，其余状态在库里必须是 NULL。
    public var isScored: Bool { self == .scored }

    /// 缺考/免考/未扫/剔除都不计入均分与及格率分母。
    public var isExcludedFromStatistics: Bool { self != .scored }
}

public enum GradeRankScope: String, CaseIterable, Codable, Hashable, Sendable {
    case overall
    case subject

    public var displayName: String {
        switch self {
        case .overall: "总排名"
        case .subject: "学科排名"
        }
    }
}

public struct StudentGradeHistoryItem: Identifiable, Codable, Hashable, Sendable {
    public let id: String
    public let assessmentID: String
    public let title: String
    public let subject: String?
    public let examID: String?
    public let examTitle: String?
    public let kind: AssessmentKind
    public let assessmentDate: String?
    public let scoreValue: Double?
    public let maximumScore: Double
    public let scoreStatus: ScoreStatus
    public let comment: String?
    public let classRank: Int?
    public let schoolRank: Int?
    public let classRankScope: GradeRankScope
    public let schoolRankScope: GradeRankScope

    public init(id: String, assessmentID: String, title: String, subject: String? = nil, assessmentDate: String? = nil, scoreValue: Double? = nil, maximumScore: Double = 100, scoreStatus: ScoreStatus = .scored, comment: String? = nil, examID: String? = nil, examTitle: String? = nil, kind: AssessmentKind = .subjectScore, classRank: Int? = nil, schoolRank: Int? = nil, classRankScope: GradeRankScope = .overall, schoolRankScope: GradeRankScope = .overall) {
        self.id = id
        self.assessmentID = assessmentID
        self.title = title
        self.subject = subject
        self.examID = examID
        self.examTitle = examTitle
        self.kind = kind
        self.classRank = classRank
        self.schoolRank = schoolRank
        self.classRankScope = classRankScope
        self.schoolRankScope = schoolRankScope
        self.assessmentDate = assessmentDate
        self.scoreValue = scoreValue
        self.maximumScore = maximumScore
        self.scoreStatus = scoreStatus
        self.comment = comment
    }

    public var displayScore: String {
        switch scoreStatus {
        case .absent, .exempt, .unscanned, .excluded:
            return scoreStatus.displayName
        case .unscored:
            return ""
        case .scored:
            guard let scoreValue else { return "未录入" }
            return Self.format(scoreValue)
        }
    }

    private enum CodingKeys: String, CodingKey { case id, assessmentID, title, subject, examID, examTitle, kind, assessmentDate, scoreValue, maximumScore, scoreStatus, comment, classRank, schoolRank, classRankScope, schoolRankScope }
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(id: try values.decode(String.self, forKey: .id), assessmentID: try values.decode(String.self, forKey: .assessmentID), title: try values.decode(String.self, forKey: .title), subject: try values.decodeIfPresent(String.self, forKey: .subject), assessmentDate: try values.decodeIfPresent(String.self, forKey: .assessmentDate), scoreValue: try values.decodeIfPresent(Double.self, forKey: .scoreValue), maximumScore: try values.decodeIfPresent(Double.self, forKey: .maximumScore) ?? 100, scoreStatus: try values.decodeIfPresent(ScoreStatus.self, forKey: .scoreStatus) ?? .scored, comment: try values.decodeIfPresent(String.self, forKey: .comment), examID: try values.decodeIfPresent(String.self, forKey: .examID), examTitle: try values.decodeIfPresent(String.self, forKey: .examTitle), kind: try values.decodeIfPresent(AssessmentKind.self, forKey: .kind) ?? .subjectScore, classRank: try values.decodeIfPresent(Int.self, forKey: .classRank), schoolRank: try values.decodeIfPresent(Int.self, forKey: .schoolRank), classRankScope: try values.decodeIfPresent(GradeRankScope.self, forKey: .classRankScope) ?? .overall, schoolRankScope: try values.decodeIfPresent(GradeRankScope.self, forKey: .schoolRankScope) ?? .overall)
    }

    private static func format(_ value: Double) -> String {
        value.rounded() == value ? String(Int(value)) : String(value)
    }
}

public struct GradebookCell: Codable, Hashable, Sendable {
    public let assessmentID: String
    public let scoreValue: Double?
    public let scoreStatus: ScoreStatus?
    public let comment: String?
    public let classRank: Int?
    public let schoolRank: Int?
    public let classRankScope: GradeRankScope
    public let schoolRankScope: GradeRankScope
    public let updatedAt: String?

    public init(assessmentID: String, scoreValue: Double?, scoreStatus: ScoreStatus?, comment: String? = nil, classRank: Int? = nil, schoolRank: Int? = nil, classRankScope: GradeRankScope = .overall, schoolRankScope: GradeRankScope = .overall, updatedAt: String? = nil) {
        self.assessmentID = assessmentID
        self.scoreValue = scoreValue
        self.scoreStatus = scoreStatus
        self.comment = comment
        self.classRank = classRank
        self.schoolRank = schoolRank
        self.classRankScope = classRankScope
        self.schoolRankScope = schoolRankScope
        self.updatedAt = updatedAt
    }

    public var displayValue: String {
        if let scoreStatus, scoreStatus.isExcludedFromStatistics { return scoreStatus.displayName }
        if scoreStatus == .unscored { return "" }
        guard let scoreValue else { return "" }
        return scoreValue.rounded() == scoreValue ? String(Int(scoreValue)) : String(scoreValue)
    }

    private enum CodingKeys: String, CodingKey { case assessmentID, scoreValue, scoreStatus, comment, classRank, schoolRank, classRankScope, schoolRankScope, updatedAt }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            assessmentID: try values.decode(String.self, forKey: .assessmentID),
            scoreValue: try values.decodeIfPresent(Double.self, forKey: .scoreValue),
            scoreStatus: try values.decodeIfPresent(ScoreStatus.self, forKey: .scoreStatus),
            comment: try values.decodeIfPresent(String.self, forKey: .comment),
            classRank: try values.decodeIfPresent(Int.self, forKey: .classRank),
            schoolRank: try values.decodeIfPresent(Int.self, forKey: .schoolRank),
            classRankScope: try values.decodeIfPresent(GradeRankScope.self, forKey: .classRankScope) ?? .overall,
            schoolRankScope: try values.decodeIfPresent(GradeRankScope.self, forKey: .schoolRankScope) ?? .overall,
            updatedAt: try values.decodeIfPresent(String.self, forKey: .updatedAt)
        )
    }
}

public struct GradeScoreEdit: Codable, Hashable, Sendable {
    public let assessmentID: String
    public let studentID: String
    public let scoreValue: Double?
    public let scoreStatus: ScoreStatus
    /// `nil` = 不修改已有评语；空字符串/纯空白 = 清除；非空 = 替换。
    /// 编辑器总是显式传入当前文本，其他调用方可以省略。
    public let comment: String?
    public let classRank: Int?
    public let schoolRank: Int?
    public let classRankScope: GradeRankScope
    public let schoolRankScope: GradeRankScope
    public let expectedUpdatedAt: String?

    public init(assessmentID: String, studentID: String, scoreValue: Double?, scoreStatus: ScoreStatus, comment: String? = nil, classRank: Int?, schoolRank: Int?, classRankScope: GradeRankScope = .overall, schoolRankScope: GradeRankScope = .overall, expectedUpdatedAt: String?) {
        self.assessmentID = assessmentID
        self.studentID = studentID
        self.scoreValue = scoreValue
        self.scoreStatus = scoreStatus
        self.comment = comment
        self.classRank = classRank
        self.schoolRank = schoolRank
        self.classRankScope = classRankScope
        self.schoolRankScope = schoolRankScope
        self.expectedUpdatedAt = expectedUpdatedAt
    }

    private enum CodingKeys: String, CodingKey { case assessmentID, studentID, scoreValue, scoreStatus, comment, classRank, schoolRank, classRankScope, schoolRankScope, expectedUpdatedAt }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            assessmentID: try values.decode(String.self, forKey: .assessmentID),
            studentID: try values.decode(String.self, forKey: .studentID),
            scoreValue: try values.decodeIfPresent(Double.self, forKey: .scoreValue),
            scoreStatus: try values.decode(ScoreStatus.self, forKey: .scoreStatus),
            comment: try values.decodeIfPresent(String.self, forKey: .comment),
            classRank: try values.decodeIfPresent(Int.self, forKey: .classRank),
            schoolRank: try values.decodeIfPresent(Int.self, forKey: .schoolRank),
            classRankScope: try values.decodeIfPresent(GradeRankScope.self, forKey: .classRankScope) ?? .overall,
            schoolRankScope: try values.decodeIfPresent(GradeRankScope.self, forKey: .schoolRankScope) ?? .overall,
            expectedUpdatedAt: try values.decodeIfPresent(String.self, forKey: .expectedUpdatedAt)
        )
    }
}

public struct ClassGradebookStudent: Identifiable, Codable, Hashable, Sendable {
    public let student: StudentSummary
    public let scores: [GradebookCell]

    public var id: String { student.id }

    public init(student: StudentSummary, scores: [GradebookCell] = []) {
        self.student = student
        self.scores = scores
    }
}

public struct ClassGradebook: Codable, Hashable, Sendable {
    public let schoolClass: SchoolClassSummary
    public let assessments: [AssessmentSummary]
    public let students: [ClassGradebookStudent]

    public init(schoolClass: SchoolClassSummary, assessments: [AssessmentSummary], students: [ClassGradebookStudent]) {
        self.schoolClass = schoolClass
        self.assessments = assessments
        self.students = students
    }
}

public struct ParentContact: Identifiable, Codable, Hashable, Sendable {
    public let id: String
    public let name: String?
    public let relation: String?
    public let phone: String?
    public let contactRole: String
    public let contactOrder: Int?
    public let sourceColumn: String?
    public let isPrimary: Bool

    public init(
        id: String,
        name: String?,
        relation: String?,
        phone: String?,
        contactRole: String,
        contactOrder: Int?,
        sourceColumn: String?,
        isPrimary: Bool
    ) {
        self.id = id
        self.name = name
        self.relation = relation
        self.phone = phone
        self.contactRole = contactRole
        self.contactOrder = contactOrder
        self.sourceColumn = sourceColumn
        self.isPrimary = isPrimary
    }

    public var displayName: String {
        name ?? "未命名联系人"
    }

    public var displaySourceLabel: String {
        sourceColumn ?? "联系人"
    }
}

public struct ParentContactDraft: Codable, Sendable, Equatable {
    public var name: String?
    public var relation: String?
    public var phone: String?
    public var contactRole: String
    public var isPrimary: Bool

    public init(
        name: String? = nil,
        relation: String? = nil,
        phone: String? = nil,
        contactRole: String = ContactRole.unknown.rawValue,
        isPrimary: Bool = false
    ) {
        self.name = name
        self.relation = relation
        self.phone = phone
        self.contactRole = contactRole
        self.isPrimary = isPrimary
    }
}

public enum ContactRole: String, CaseIterable, Codable, Hashable, Sendable {
    case parent
    case guardian
    case other
    case unknown

    public var displayName: String {
        switch self {
        case .parent: "家长"
        case .guardian: "监护人"
        case .other: "其他"
        case .unknown: "未分类"
        }
    }
}

/// A normalized student candidate produced by the import layer. It contains
/// only values that are about to be committed, and is never written to logs.
public struct ImportedStudentCandidate: Codable, Sendable, Equatable {
    public let studentID: String?
    public let name: String
    public let className: String?
    public let studentNumber: String?
    public let gender: String?
    public let idNumber: String?
    public let primarySchoolName: String?
    public let primarySchoolClass: String?
    public let familyAddress: String?

    public init(
        studentID: String?,
        name: String,
        className: String?,
        studentNumber: String?,
        gender: String?,
        idNumber: String?,
        primarySchoolName: String?,
        primarySchoolClass: String?,
        familyAddress: String?
    ) {
        self.studentID = studentID
        self.name = name
        self.className = className
        self.studentNumber = studentNumber
        self.gender = gender
        self.idNumber = idNumber
        self.primarySchoolName = primarySchoolName
        self.primarySchoolClass = primarySchoolClass
        self.familyAddress = familyAddress
    }
}

public struct ImportedContactCandidate: Codable, Sendable, Equatable {
    public let parentID: String?
    public let name: String?
    public let relation: String?
    public let phone: String
    public let contactRole: String?
    public let contactOrder: Int?
    public let sourceColumn: String?
    public let isPrimary: Bool?

    public init(
        parentID: String?,
        name: String?,
        relation: String?,
        phone: String,
        contactRole: String?,
        contactOrder: Int?,
        sourceColumn: String?,
        isPrimary: Bool?
    ) {
        self.parentID = parentID
        self.name = name
        self.relation = relation
        self.phone = phone
        self.contactRole = contactRole
        self.contactOrder = contactOrder
        self.sourceColumn = sourceColumn
        self.isPrimary = isPrimary
    }
}

public struct NormalizedImportRow: Codable, Sendable, Equatable {
    public let rowNumber: Int
    public let student: ImportedStudentCandidate
    public let contacts: [ImportedContactCandidate]

    public init(rowNumber: Int, student: ImportedStudentCandidate, contacts: [ImportedContactCandidate]) {
        self.rowNumber = rowNumber
        self.student = student
        self.contacts = contacts
    }
}

public struct ImportResult: Identifiable, Codable, Sendable, Equatable {
    public let importID: String
    public let sourceFilename: String?
    public let sourceHash: String
    public let insertedCount: Int
    public let updatedCount: Int
    public let rejectedCount: Int
    public let reviewedRowNumbers: [Int]

    public init(
        importID: String,
        sourceFilename: String?,
        sourceHash: String,
        insertedCount: Int,
        updatedCount: Int,
        rejectedCount: Int,
        reviewedRowNumbers: [Int] = []
    ) {
        self.importID = importID
        self.sourceFilename = sourceFilename
        self.sourceHash = sourceHash
        self.insertedCount = insertedCount
        self.updatedCount = updatedCount
        self.rejectedCount = rejectedCount
        self.reviewedRowNumbers = reviewedRowNumbers
    }

    public var id: String { importID }
}

public struct DatabaseImportRequest: Sendable {
    public let sourceFilename: String?
    public let sourceHash: String
    public let rows: [NormalizedImportRow]
    public let rejectedRowCount: Int
    public let schoolYear: String?

    public init(
        sourceFilename: String?,
        sourceHash: String,
        rows: [NormalizedImportRow],
        rejectedRowCount: Int,
        schoolYear: String? = nil
    ) {
        self.sourceFilename = sourceFilename
        self.sourceHash = sourceHash
        self.rows = rows
        self.rejectedRowCount = rejectedRowCount
        self.schoolYear = ValueNormalizer.optionalText(schoolYear)
    }
}

public struct ChangeEventRecord: Codable, Sendable, Equatable {
    public let eventID: String
    public let entityType: String
    public let entityID: String
    public let operation: String
    public let beforeJSON: String?
    public let afterJSON: String?
    public let importID: String?
    public let createdAt: String

    public init(
        eventID: String,
        entityType: String,
        entityID: String,
        operation: String,
        beforeJSON: String?,
        afterJSON: String?,
        importID: String?,
        createdAt: String
    ) {
        self.eventID = eventID
        self.entityType = entityType
        self.entityID = entityID
        self.operation = operation
        self.beforeJSON = beforeJSON
        self.afterJSON = afterJSON
        self.importID = importID
        self.createdAt = createdAt
    }
}
