import Foundation
import SQLCipher

public enum DatabaseError: LocalizedError, Equatable, Sendable {
    case openFailed(Int32)
    case keyRejected
    case sqlCipherUnavailable
    case databaseFailure(operation: String, code: Int32)
    case migrationFailed
    case recordNotFound
    case invalidPhone
    case invalidStudentName
    case duplicateStudentNumber
    case invalidImportedIdentifier
    case staleGradeImport
    case invalidGradeEdit
    case staleGradeEdit
    case ambiguousGradeTarget

    public var errorDescription: String? {
        switch self {
        case .openFailed: "加密数据库无法打开。"
        case .keyRejected: "加密数据库密钥无法通过验证。"
        case .sqlCipherUnavailable: "当前数据库连接未启用 SQLCipher。"
        case .databaseFailure: "本地数据库操作失败。"
        case .migrationFailed: "本地数据库结构迁移失败。"
        case .recordNotFound: "找不到请求的本地记录。"
        case .invalidPhone: "电话号码无效或格式可疑。"
        case .invalidStudentName: "学生姓名不能为空。"
        case .duplicateStudentNumber: "该学号已经存在，未新增重复学生。"
        case .invalidImportedIdentifier: "导入的标识符不是允许的不透明标识符。"
        case .staleGradeImport: "预览后班级、学生或目标测验发生了变化，请重新生成预览。"
        case .invalidGradeEdit: "成绩、状态或名次不符合要求，请检查后重试。"
        case .staleGradeEdit: "这条成绩已被其他操作修改，请刷新后再编辑。"
        case .ambiguousGradeTarget: "发现多个同名考试或科目，无法自动判断要更新哪一项；请先整理同名项目后再导入。"
        }
    }
}

public final class EncryptedDatabaseService: @unchecked Sendable {
    public let databaseURL: URL

    private let keyStore: DatabaseKeyStore
    private let logger: SafeLogger
    private let fileManager: FileManager
    private let lock = NSLock()
    private var database: OpaquePointer?

    public init(
        databaseURL: URL? = nil,
        keyStore: DatabaseKeyStore = KeychainDatabaseKeyStore(),
        logger: SafeLogger = .shared,
        fileManager: FileManager = .default
    ) throws {
        self.fileManager = fileManager
        self.keyStore = keyStore
        self.logger = logger

        if let databaseURL {
            self.databaseURL = databaseURL
        } else {
            let applicationSupport = try fileManager.url(
                for: .applicationSupportDirectory,
                in: .userDomainMask,
                appropriateFor: nil,
                create: true
            )
            self.databaseURL = applicationSupport
                .appendingPathComponent("TeacherWorkbench", isDirectory: true)
                .appendingPathComponent("teacher_workbench.sqlite")
        }

        try openAndMigrate()
    }

    deinit {
        lock.lock()
        closeLocked()
        lock.unlock()
    }

    public func cipherVersion() throws -> String? {
        try synchronized { try scalarTextLocked(sql: "PRAGMA cipher_version;") }
    }

    public func databaseSchemaVersion() throws -> Int {
        try synchronized { Int(try scalarIntegerLocked(sql: "PRAGMA user_version") ?? 0) }
    }

    /// Returns domain records for external export. SQL remains confined to
    /// this service; callers never need to know table names.
    public func studentDetailsForExport(filters: ExportFilters) throws -> [StudentDetails] {
        try synchronized {
            var sql = """
                SELECT student_id, class_name, name, student_number, gender,
                       id_number, primary_school_name, primary_school_class,
                       family_address, status, created_at, updated_at
                FROM student
                WHERE 1 = 1
                """
            var arguments: [SQLiteValue] = []

            if !filters.includeArchived {
                sql += " AND status = 'active'"
            }
            if let className = ValueNormalizer.optionalText(filters.className) {
                sql += " AND NULLIF(class_name, '') = ?"
                arguments.append(.text(className))
            }
            if !filters.studentIDs.isEmpty {
                let sortedIDs = filters.studentIDs.sorted()
                sql += " AND student_id IN (\(sortedIDs.map { _ in "?" }.joined(separator: ",")))"
                arguments.append(contentsOf: sortedIDs.map { .text($0) })
            }
            sql += " ORDER BY name COLLATE NOCASE, student_id"

            return try queryLocked(sql: sql, arguments: arguments).compactMap { row in
                guard let student = decodeStudent(row) else { return nil }
                let contacts = try fetchContactsLocked(
                    studentID: student.id,
                    includeArchived: filters.includeArchived
                )
                let gradeHistory = try fetchGradeHistoryLocked(studentID: student.id)
                return StudentDetails(
                    id: student.id,
                    name: student.name,
                    className: student.className,
                    studentNumber: student.studentNumber,
                    gender: student.gender,
                    idNumber: student.idNumber,
                    primarySchoolName: student.primarySchoolName,
                    primarySchoolClass: student.primarySchoolClass,
                    familyAddress: student.familyAddress,
                    contacts: contacts.map(toPublicContact),
                    gradeHistory: gradeHistory.map(toPublicGradeHistory)
                )
            }
        }
    }

    /// Creates a logically consistent SQLCipher snapshot encrypted with the
    /// supplied key. The portability layer supplies a password-derived key
    /// for backups and the device key when re-keying a restored database.
    public func createEncryptedSnapshot(to destinationURL: URL, encryptionKey: Data) throws {
        guard encryptionKey.count == 32 else { throw DatabaseError.keyRejected }
        try synchronized {
            let directory = destinationURL.deletingLastPathComponent()
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            if fileManager.fileExists(atPath: destinationURL.path) {
                try fileManager.removeItem(at: destinationURL)
            }

            var isAttached = false
            do {
                try executeLocked(
                    // Bind the raw key as a BLOB. Passing x'...' as a bound
                    // string would make the literal characters part of the
                    // key instead of using the supplied 32 bytes.
                    sql: "ATTACH DATABASE ? AS portability_backup KEY ?",
                    arguments: [.text(destinationURL.path), .blob(encryptionKey)]
                )
                isAttached = true
                _ = try queryLocked(sql: "SELECT sqlcipher_export('portability_backup')")
                let schemaVersion = try scalarIntegerLocked(sql: "PRAGMA user_version") ?? 0
                try executeLocked(sql: "PRAGMA portability_backup.user_version = \(schemaVersion)")
                try executeLocked(sql: "DETACH DATABASE portability_backup")
                isAttached = false
                try? fileManager.setAttributes(
                    [.protectionKey: FileProtectionType.complete],
                    ofItemAtPath: destinationURL.path
                )
            } catch {
                if isAttached { try? executeLocked(sql: "DETACH DATABASE portability_backup") }
                try? fileManager.removeItem(at: destinationURL)
                throw error
            }
        }
    }

    /// Returns a safety-copy URL after replacing the live database. The
    /// incoming snapshot must already be encrypted with the device key.
    @discardableResult
    public func replaceDatabase(with snapshotURL: URL) throws -> URL {
        try synchronized {
            guard fileManager.fileExists(atPath: snapshotURL.path) else {
                throw DatabaseError.databaseFailure(operation: "restore_missing_snapshot", code: SQLITE_NOTFOUND)
            }

            let safetyCopyURL = databaseURL.deletingLastPathComponent()
                .appendingPathComponent("teacher_workbench.pre-restore-\(UUID().uuidString).sqlite")
            closeLocked()

            do {
                try fileManager.copyItem(at: databaseURL, to: safetyCopyURL)
                do {
                    try fileManager.removeItem(at: databaseURL)
                    try fileManager.moveItem(at: snapshotURL, to: databaseURL)
                } catch {
                    if !fileManager.fileExists(atPath: databaseURL.path) {
                        try? fileManager.moveItem(at: safetyCopyURL, to: databaseURL)
                    }
                    throw error
                }
                do {
                    try openAndMigrateLocked()
                } catch {
                    try? fileManager.removeItem(at: databaseURL)
                    try? fileManager.moveItem(at: safetyCopyURL, to: databaseURL)
                    try? openAndMigrateLocked()
                    throw error
                }
                return safetyCopyURL
            } catch {
                if database == nil {
                    try? openAndMigrateLocked()
                }
                throw error
            }
        }
    }

    func currentKeyForPortability() throws -> Data {
        try keyStore.loadOrCreateKey()
    }

    func portabilityRecordCounts() throws -> (students: Int, contacts: Int) {
        try synchronized {
            (
                Int(try scalarIntegerLocked(sql: "SELECT COUNT(*) FROM student") ?? 0),
                Int(try scalarIntegerLocked(sql: "SELECT COUNT(*) FROM parent_contact") ?? 0)
            )
        }
    }

    public func listStudents(search: String?, className: String?) throws -> [StudentSummary] {
        try synchronized {
            var sql = """
                SELECT s.student_id, s.name,
                       COALESCE((SELECT c.name FROM student_class_membership m JOIN school_class c ON c.class_id = m.class_id WHERE m.student_id = s.student_id AND m.status = 'active' AND c.status = 'active' LIMIT 1), NULLIF(s.class_name, '')) AS display_class,
                       s.student_number, s.gender
                FROM student s
                WHERE s.status = 'active'
                """
            var arguments: [SQLiteValue] = []

            if let className = ValueNormalizer.optionalText(className) {
                sql += " AND (EXISTS (SELECT 1 FROM student_class_membership m JOIN school_class c ON c.class_id = m.class_id WHERE m.student_id = s.student_id AND m.status = 'active' AND c.status = 'active' AND c.name = ?) OR NULLIF(s.class_name, '') = ?)"
                arguments.append(.text(className))
                arguments.append(.text(className))
            }
            if let search = ValueNormalizer.optionalText(search) {
                let pattern = "%\(Self.escapeLike(search))%"
                sql += " AND (name LIKE ? ESCAPE '\\' OR COALESCE(student_number, '') LIKE ? ESCAPE '\\')"
                arguments.append(.text(pattern))
                arguments.append(.text(pattern))
            }
            sql += " ORDER BY name COLLATE NOCASE, student_number COLLATE NOCASE"

            let students: [StudentSummary] = try queryLocked(sql: sql, arguments: arguments).compactMap { row in
                guard let id = text(row, "student_id"), let name = text(row, "name") else { return nil }
                return StudentSummary(
                    id: id,
                    name: name,
                    className: text(row, "display_class"),
                    studentNumber: text(row, "student_number"),
                    gender: text(row, "gender")
                )
            }
            return students.sorted {
                ValueNormalizer.isOrderedBeforeByPinyin(
                    nameA: $0.name, numberA: $0.studentNumber,
                    nameB: $1.name, numberB: $1.studentNumber
                )
            }
        }
    }

    public func availableClassNames() throws -> [String] {
        try synchronized {
            try queryLocked(
                sql: """
                    SELECT DISTINCT c.name AS display_class
                    FROM school_class c
                    JOIN student_class_membership m ON m.class_id = c.class_id AND m.status = 'active'
                    JOIN student s ON s.student_id = m.student_id AND s.status = 'active'
                    WHERE c.status = 'active'
                    ORDER BY display_class COLLATE NOCASE
                    """
            ).compactMap { text($0, "display_class") }
        }
    }

    public func getStudentDetails(studentID: String) throws -> StudentDetails {
        try synchronized {
            guard let row = try fetchStudentLocked(studentID: studentID),
                  let student = decodeStudent(row),
                  student.status == "active" else {
                throw DatabaseError.recordNotFound
            }
            let contacts = try fetchContactsLocked(studentID: studentID)
            let gradeHistory = try fetchGradeHistoryLocked(studentID: studentID)
            guard let id = text(row, "student_id"), let name = text(row, "name") else {
                throw DatabaseError.databaseFailure(operation: "decode_student", code: SQLITE_CORRUPT)
            }
            return StudentDetails(
                id: id,
                name: name,
                className: try currentClassNameLocked(studentID: studentID, fallback: text(row, "class_name")),
                studentNumber: text(row, "student_number"),
                gender: text(row, "gender"),
                idNumber: text(row, "id_number"),
                primarySchoolName: text(row, "primary_school_name"),
                primarySchoolClass: text(row, "primary_school_class"),
                familyAddress: text(row, "family_address"),
                contacts: contacts.map(toPublicContact),
                gradeHistory: gradeHistory.map(toPublicGradeHistory)
            )
        }
    }

    public func listClasses() throws -> [SchoolClassSummary] {
        try synchronized {
            // Older installs may already report schema v2 while their roster
            // was imported before class memberships were materialized. Repair
            // that legacy projection before the Grades tab reads it.
            try backfillClassIdentityLocked()
            return try queryLocked(
                sql: """
                    SELECT c.class_id, c.name, c.school_year, c.grade_level, c.status, c.created_at, c.updated_at
                    FROM school_class c
                    WHERE c.status = 'active'
                      AND EXISTS (
                          SELECT 1
                          FROM student_class_membership m
                          JOIN student s ON s.student_id = m.student_id AND s.status = 'active'
                          WHERE m.class_id = c.class_id AND m.status = 'active'
                      )
                    ORDER BY c.school_year DESC, c.name COLLATE NOCASE
                    """
            ).compactMap { row in decodeClass(row).map(toPublicClass) }
        }
    }

    public func listAssessments(classID: String) throws -> [AssessmentSummary] {
        try synchronized {
            try queryLocked(
                sql: "SELECT a.assessment_id, a.class_id, a.title, a.subject, a.assessment_date, a.school_term, a.maximum_score, a.status, a.created_at, a.updated_at, a.exam_id, a.kind, e.title AS exam_title FROM assessment a LEFT JOIN exam e ON e.exam_id = a.exam_id WHERE a.class_id = ? AND a.status = 'active' ORDER BY a.assessment_date IS NULL, a.assessment_date, a.created_at",
                arguments: [.text(classID)]
            ).compactMap { row in decodeAssessment(row).map(toPublicAssessment) }
        }
    }

    public func archivedAssessments(classID: String) throws -> [AssessmentSummary] {
        try synchronized {
            try fetchAssessmentRecordsLocked(classID: classID, includeArchived: true)
                .filter { $0.status == "archived" }
                .map(toPublicAssessment)
        }
    }

    public func saveGradeScore(_ edit: GradeScoreEdit) throws {
        try synchronized {
            try transactionLocked {
                guard let assessment = try fetchAssessmentLocked(assessmentID: edit.assessmentID), assessment.status == "active",
                      try studentBelongsToClassLocked(studentID: edit.studentID, classID: assessment.classID) else {
                    throw DatabaseError.recordNotFound
                }
                guard edit.classRank.map({ $0 > 0 }) ?? true,
                      edit.schoolRank.map({ $0 > 0 }) ?? true else {
                    throw DatabaseError.invalidGradeEdit
                }
                switch edit.scoreStatus {
                case .scored:
                    guard let value = edit.scoreValue, value.isFinite, value >= 0 else {
                        throw DatabaseError.invalidGradeEdit
                    }
                case .absent, .exempt, .unscanned, .excluded, .unscored:
                    guard edit.scoreValue == nil else { throw DatabaseError.invalidGradeEdit }
                }

                let stored = try fetchScoreLocked(assessmentID: edit.assessmentID, studentID: edit.studentID)
                let activeBefore = stored?.deletedAt == nil ? stored : nil
                guard activeBefore?.updatedAt == edit.expectedUpdatedAt else { throw DatabaseError.staleGradeEdit }
                let now = Self.timestamp()

                if edit.scoreStatus == .unscored, edit.classRank == nil, edit.schoolRank == nil {
                    guard let activeBefore else { return }
                    let deleted = StoredScoreRecord(
                        id: activeBefore.id, assessmentID: activeBefore.assessmentID, studentID: activeBefore.studentID,
                        scoreValue: nil, scoreStatus: ScoreStatus.unscored.rawValue, comment: activeBefore.comment,
                        sourceRowNumber: activeBefore.sourceRowNumber, createdAt: activeBefore.createdAt, updatedAt: now,
                        sourceLocations: activeBefore.sourceLocations, classRank: nil, schoolRank: nil, classRankScope: activeBefore.classRankScope, schoolRankScope: activeBefore.schoolRankScope, deletedAt: now
                    )
                    try updateScoreLocked(deleted)
                    try recordScoreChangeLocked(before: activeBefore, after: deleted, operation: "delete", importID: nil)
                    return
                }

                let resolvedComment: String?
                if let raw = edit.comment {
                    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                    resolvedComment = trimmed.isEmpty ? nil : trimmed
                } else {
                    resolvedComment = stored?.comment
                }

                let updated = StoredScoreRecord(
                    id: stored?.id ?? Self.opaqueIdentifier(prefix: "scr_"), assessmentID: edit.assessmentID, studentID: edit.studentID,
                    scoreValue: edit.scoreValue, scoreStatus: edit.scoreStatus.rawValue, comment: resolvedComment,
                    sourceRowNumber: stored?.sourceRowNumber, createdAt: stored?.createdAt ?? now, updatedAt: now,
                    sourceLocations: stored?.sourceLocations ?? [], classRank: edit.classRank, schoolRank: edit.schoolRank,
                    classRankScope: edit.classRankScope, schoolRankScope: edit.schoolRankScope
                )
                if let stored {
                    try updateScoreLocked(updated)
                    try recordScoreChangeLocked(before: stored, after: updated, operation: stored.deletedAt == nil ? "update" : "restore", importID: nil)
                } else {
                    try insertScoreLocked(updated)
                    try recordScoreChangeLocked(before: nil, after: updated, operation: "insert", importID: nil)
                }
            }
        }
    }

    public func deleteGradeScore(assessmentID: String, studentID: String, expectedUpdatedAt: String?) throws {
        try synchronized {
            try transactionLocked {
                guard let existing = try fetchScoreLocked(assessmentID: assessmentID, studentID: studentID), existing.deletedAt == nil else {
                    throw DatabaseError.recordNotFound
                }
                guard existing.updatedAt == expectedUpdatedAt else { throw DatabaseError.staleGradeEdit }
                let now = Self.timestamp()
                let deleted = StoredScoreRecord(
                    id: existing.id, assessmentID: existing.assessmentID, studentID: existing.studentID,
                    scoreValue: existing.scoreValue, scoreStatus: existing.scoreStatus, comment: existing.comment,
                    sourceRowNumber: existing.sourceRowNumber, createdAt: existing.createdAt, updatedAt: now,
                    sourceLocations: existing.sourceLocations, classRank: existing.classRank, schoolRank: existing.schoolRank,
                    classRankScope: existing.classRankScope, schoolRankScope: existing.schoolRankScope,
                    deletedAt: now
                )
                try updateScoreLocked(deleted)
                try recordScoreChangeLocked(before: existing, after: deleted, operation: "delete", importID: nil)
            }
        }
    }

    public func setAssessmentArchived(_ assessmentID: String, isArchived: Bool, expectedUpdatedAt: String?) throws {
        try synchronized {
            try transactionLocked {
                guard let existing = try fetchAssessmentLocked(assessmentID: assessmentID) else { throw DatabaseError.recordNotFound }
                guard existing.updatedAt == expectedUpdatedAt else { throw DatabaseError.staleGradeEdit }
                let expectedStatus = isArchived ? "active" : "archived"
                guard existing.status == expectedStatus else { throw DatabaseError.recordNotFound }
                let updated = StoredAssessmentRecord(
                    id: existing.id, classID: existing.classID, title: existing.title, subject: existing.subject,
                    assessmentDate: existing.assessmentDate, schoolTerm: existing.schoolTerm, maximumScore: existing.maximumScore,
                    status: isArchived ? "archived" : "active", createdAt: existing.createdAt, updatedAt: Self.timestamp(),
                    examID: existing.examID, examTitle: existing.examTitle, kind: existing.kind
                )
                try updateAssessmentLocked(updated)
                try recordAssessmentChangeLocked(before: existing, after: updated, operation: isArchived ? "archive" : "restore", importID: nil)
            }
        }
    }

    @discardableResult
    public func permanentlyDeleteArchivedAssessment(_ assessmentID: String, expectedUpdatedAt: String?) throws -> Int {
        try synchronized {
            try transactionLocked {
                guard let assessment = try fetchAssessmentLocked(assessmentID: assessmentID), assessment.status == "archived" else {
                    throw DatabaseError.recordNotFound
                }
                guard assessment.updatedAt == expectedUpdatedAt else { throw DatabaseError.staleGradeEdit }

                let scoreIDs = try queryLocked(
                    sql: "SELECT score_id FROM student_score WHERE assessment_id = ?",
                    arguments: [.text(assessmentID)]
                ).compactMap { text($0, "score_id") }

                if !scoreIDs.isEmpty {
                    let placeholders = Array(repeating: "?", count: scoreIDs.count).joined(separator: ",")
                    try executeLocked(
                        sql: "UPDATE change_event SET before_json = NULL, after_json = NULL, source_locations_json = NULL WHERE entity_type = 'student_score' AND entity_id IN (\(placeholders))",
                        arguments: scoreIDs.map(SQLiteValue.text)
                    )
                }
                try executeLocked(sql: "DELETE FROM student_score WHERE assessment_id = ?", arguments: [.text(assessmentID)])
                try executeLocked(sql: "DELETE FROM import_batch_assessment WHERE assessment_id = ?", arguments: [.text(assessmentID)])
                try executeLocked(sql: "UPDATE import_batch SET assessment_id = NULL WHERE assessment_id = ?", arguments: [.text(assessmentID)])
                try executeLocked(
                    sql: "UPDATE change_event SET before_json = NULL, after_json = NULL, source_locations_json = NULL WHERE entity_type = 'assessment' AND entity_id = ?",
                    arguments: [.text(assessmentID)]
                )
                try executeLocked(sql: "DELETE FROM assessment WHERE assessment_id = ?", arguments: [.text(assessmentID)])
                try insertChangeEventLocked(
                    entityType: "assessment",
                    entityID: assessmentID,
                    operation: "permanent_delete",
                    beforeJSON: nil,
                    afterJSON: "{\"deletedScoreCount\":\(scoreIDs.count)}",
                    importID: nil
                )
                return scoreIDs.count
            }
        }
    }

    public func listExams(classID: String) throws -> [ExamSummary] {
        try synchronized {
            try queryLocked(sql: "SELECT exam_id, class_id, title, exam_date, school_term, status, updated_at FROM exam WHERE class_id = ? AND status = 'active' ORDER BY exam_date IS NULL, exam_date, created_at", arguments: [.text(classID)]).compactMap { row in
                guard let id = text(row, "exam_id"), let classID = text(row, "class_id"), let title = text(row, "title"), let status = text(row, "status") else { return nil }
                return ExamSummary(id: id, classID: classID, title: title, examDate: text(row, "exam_date"), schoolTerm: text(row, "school_term"), status: status, updatedAt: text(row, "updated_at"))
            }
        }
    }

    /// Deletes an active exam only when it has no assessment rows. Orphan exams
    /// left behind by older imports are otherwise invisible to cleanup because
    /// `listExams` still shows them. History tables (import_batch, change_event)
    /// are intentionally left untouched.
    public func deleteExamIfEmpty(examID: String) throws {
        try synchronized {
            try transactionLocked {
                guard try scalarTextLocked(
                    sql: "SELECT status FROM exam WHERE exam_id = ?",
                    arguments: [.text(examID)]
                ) == "active" else {
                    throw DatabaseError.recordNotFound
                }
                let assessmentCount = try scalarIntegerLocked(
                    sql: "SELECT COUNT(*) FROM assessment WHERE exam_id = ?",
                    arguments: [.text(examID)]
                ) ?? 0
                guard assessmentCount == 0 else { throw DatabaseError.invalidGradeEdit }
                try executeLocked(
                    sql: "DELETE FROM exam_participation WHERE exam_id = ?",
                    arguments: [.text(examID)]
                )
                try executeLocked(
                    sql: "DELETE FROM exam WHERE exam_id = ?",
                    arguments: [.text(examID)]
                )
            }
        }
    }

    public func gradeResolutionStudents(classID: String) throws -> [GradeStudentCandidate] {
        try synchronized { try gradeResolutionStudentsLocked(classID: classID) }
    }

    public func studentGradeHistory(studentID: String) throws -> [StudentGradeHistoryItem] {
        try synchronized { try fetchGradeHistoryLocked(studentID: studentID).map(toPublicGradeHistory) }
    }

    public func classGradebook(classID: String) throws -> ClassGradebook {
        try synchronized {
            guard let classRecord = try fetchClassLocked(classID: classID), classRecord.status == "active" else {
                throw DatabaseError.recordNotFound
            }
            let assessments = try fetchAssessmentRecordsLocked(classID: classID, includeArchived: false)
            let students: [ClassGradebookStudent] = try queryLocked(
                sql: """
                    SELECT s.student_id, s.name, COALESCE(NULLIF(sc.name, ''), NULLIF(s.class_name, '')) AS display_class,
                           s.student_number, s.gender
                    FROM student s
                    LEFT JOIN student_class_membership m ON m.student_id = s.student_id AND m.class_id = ? AND m.status = 'active'
                    LEFT JOIN school_class sc ON sc.class_id = m.class_id
                    WHERE s.status = 'active' AND m.membership_id IS NOT NULL
                    ORDER BY s.name COLLATE NOCASE, s.student_number COLLATE NOCASE
                    """,
                arguments: [.text(classID)]
            ).compactMap { row -> ClassGradebookStudent? in
                guard let id = text(row, "student_id"), let name = text(row, "name") else { return nil }
                let student = StudentSummary(id: id, name: name, className: text(row, "display_class"), studentNumber: text(row, "student_number"), gender: text(row, "gender"))
                let scores = try? fetchGradebookCellsLocked(studentID: id, assessments: assessments)
                return ClassGradebookStudent(student: student, scores: scores ?? [])
            }
            let sortedStudents = students.sorted {
                ValueNormalizer.isOrderedBeforeByPinyin(
                    nameA: $0.student.name, numberA: $0.student.studentNumber,
                    nameB: $1.student.name, numberB: $1.student.studentNumber
                )
            }
            return ClassGradebook(
                schoolClass: toPublicClass(classRecord),
                assessments: assessments.map(toPublicAssessment),
                students: sortedStudents
            )
        }
    }

    public func preflightGradeImport(_ request: GradeImportRequest) throws -> [ImportIssue] {
        try synchronized {
            var issues: [ImportIssue] = []
            if request.mode == .update {
                guard let assessmentID = request.assessmentID,
                      let assessment = try fetchAssessmentLocked(assessmentID: assessmentID),
                      assessment.classID == request.classID,
                      assessment.status == "active" else {
                    issues.append(ImportIssue(rowNumber: nil, code: "assessment_not_found", message: "找不到所选测验，或测验不属于所选班级。"))
                    return issues
                }
            } else if try fetchClassLocked(classID: request.classID) == nil {
                issues.append(ImportIssue(rowNumber: nil, code: "class_not_found", message: "找不到所选班级。"))
                return issues
            }
            for row in request.rows {
                if case .review = try findMatchingGradeStudentLocked(row: row, classID: request.classID) {
                    issues.append(ImportIssue(rowNumber: row.rowNumber, code: "unmatched_grade_student", message: "无法在所选班级中唯一匹配此学生，成绩不会写入学生档案。"))
                }
            }
            return issues
        }
    }

    public func applyGradeImport(_ request: GradeImportRequest) throws -> GradeImportResult {
        try synchronized {
            try transactionLocked {
                guard let classRecord = try fetchClassLocked(classID: request.classID), classRecord.status == "active" else {
                    throw DatabaseError.recordNotFound
                }
                let importID = Self.opaqueIdentifier(prefix: "imp_")
                let now = Self.timestamp()
                let assessment: StoredAssessmentRecord
                if request.mode == .create {
                    let assessmentID = Self.opaqueIdentifier(prefix: "asm_")
                    assessment = StoredAssessmentRecord(
                        id: assessmentID,
                        classID: request.classID,
                        title: ValueNormalizer.optionalText(request.assessmentTitle) ?? "未命名测验",
                        subject: nil,
                        assessmentDate: ValueNormalizer.optionalText(request.assessmentDate),
                        schoolTerm: nil,
                        maximumScore: request.maximumScore,
                        status: "active",
                        createdAt: now,
                        updatedAt: now
                    )
                    try insertAssessmentLocked(assessment)
                    try recordAssessmentChangeLocked(before: nil, after: assessment, operation: "insert", importID: importID)
                } else {
                    guard let assessmentID = request.assessmentID,
                          let existing = try fetchAssessmentLocked(assessmentID: assessmentID),
                          existing.classID == request.classID,
                          existing.status == "active" else {
                        throw DatabaseError.recordNotFound
                    }
                    assessment = StoredAssessmentRecord(
                        id: existing.id,
                        classID: existing.classID,
                        title: ValueNormalizer.optionalText(request.assessmentTitle) ?? existing.title,
                        subject: existing.subject,
                        assessmentDate: ValueNormalizer.optionalText(request.assessmentDate) ?? existing.assessmentDate,
                        schoolTerm: existing.schoolTerm,
                        maximumScore: request.maximumScore,
                        status: existing.status,
                        createdAt: existing.createdAt,
                        updatedAt: now
                    )
                    try updateAssessmentLocked(assessment)
                    try recordAssessmentChangeLocked(before: existing, after: assessment, operation: "update", importID: importID)
                }

                var insertedCount = 0
                var updatedCount = 0
                var skippedCount = 0
                var rejectedCount = request.rejectedRowCount
                var reviewedRows: [Int] = []
                for row in request.rows {
                    guard let student = try matchingGradeStudentOrNil(row: row, classID: request.classID) else {
                        rejectedCount += 1
                        reviewedRows.append(row.rowNumber)
                        continue
                    }
                    guard row.hasScoreValue else {
                        skippedCount += 1
                        continue
                    }
                    let status = row.scoreStatus ?? .scored
                    if status == .scored {
                        guard let score = row.scoreValue, score.isFinite, score >= 0 else {
                            rejectedCount += 1
                            reviewedRows.append(row.rowNumber)
                            continue
                        }
                    }
                    let storedScore = try fetchScoreLocked(assessmentID: assessment.id, studentID: student.id)
                    let existing = storedScore?.deletedAt == nil ? storedScore : nil
                    let score = StoredScoreRecord(
                        id: storedScore?.id ?? Self.opaqueIdentifier(prefix: "scr_"),
                        assessmentID: assessment.id,
                        studentID: student.id,
                        scoreValue: status == .scored ? row.scoreValue : nil,
                        scoreStatus: status.rawValue,
                        comment: row.comment ?? existing?.comment,
                        sourceRowNumber: row.rowNumber,
                        createdAt: storedScore?.createdAt ?? now,
                        updatedAt: now,
                        classRank: existing?.classRank,
                        schoolRank: existing?.schoolRank,
                        classRankScope: existing?.classRankScope ?? .overall,
                        schoolRankScope: existing?.schoolRankScope ?? .overall
                    )
                    if let storedScore {
                        try updateScoreLocked(score)
                        try recordScoreChangeLocked(before: storedScore, after: score, operation: storedScore.deletedAt == nil ? "update" : "restore", importID: importID)
                        updatedCount += 1
                    } else {
                        try insertScoreLocked(score)
                        try recordScoreChangeLocked(before: nil, after: score, operation: "insert", importID: importID)
                        insertedCount += 1
                    }
                }

                try insertImportBatchLocked(
                    importID: importID,
                    sourceFilename: request.sourceFilename,
                    sourceHash: request.sourceHash,
                    insertedCount: insertedCount,
                    updatedCount: updatedCount,
                    rejectedCount: rejectedCount,
                    importKind: "student_grade",
                    classID: request.classID,
                    assessmentID: assessment.id
                )
                try insertImportBatchAssessmentLocked(importID: importID, assessmentID: assessment.id, scoreDefinitionID: "legacy-single-score")
                logger.record(operation: "grade_import_commit", rowCount: request.rows.count, insertedCount: insertedCount, updatedCount: updatedCount, rejectedCount: rejectedCount, importID: importID, sourceHash: request.sourceHash)
                return GradeImportResult(importID: importID, assessmentID: assessment.id, sourceFilename: request.sourceFilename, sourceHash: request.sourceHash, insertedCount: insertedCount, updatedCount: updatedCount, skippedCount: skippedCount, rejectedCount: rejectedCount, reviewedRowNumbers: reviewedRows.sorted())
            }
        }
    }

    /// Persists a fully resolved, immutable long-form plan in one transaction.
    /// A stale target, changed membership or unexpected SQL failure rolls back
    /// exam, assessment, score, batch-link and change-event writes together.
    public func applyGradeImport(_ plan: GradeImportCommitPlan) throws -> GradeImportResult {
        try synchronized {
            try transactionLocked {
                guard !plan.issues.contains(where: { $0.isBlocking && $0.recordID == nil }),
                      plan.classID == plan.exam.confirmedClassID,
                      let classRecord = try fetchClassLocked(classID: plan.classID), classRecord.status == "active" else {
                    throw DatabaseError.staleGradeImport
                }

                var existingTargets: [String: StoredAssessmentRecord] = [:]
                var priorExamIDs = Set<String>()
                for operation in plan.assessments where operation.action == .update {
                    guard let targetID = ValueNormalizer.optionalText(operation.assessmentID),
                          let target = try fetchAssessmentLocked(assessmentID: targetID),
                          target.classID == plan.classID, target.status == "active",
                          operation.expectedUpdatedAt == nil || operation.expectedUpdatedAt == target.updatedAt else {
                        throw DatabaseError.staleGradeImport
                    }
                    existingTargets[targetID] = target
                    if let examID = target.examID { priorExamIDs.insert(examID) }
                }
                guard priorExamIDs.count <= 1 else { throw DatabaseError.staleGradeImport }
                var selectedExamID = plan.exam.examID ?? priorExamIDs.first
                if selectedExamID == nil, let title = ValueNormalizer.optionalText(plan.exam.title) {
                    let normalizedTitle = ValueNormalizer.normalizedHeader(title)
                    let titleMatches = try fetchExamRecordsLocked(classID: plan.classID).filter {
                        ValueNormalizer.normalizedHeader($0.title) == normalizedTitle
                    }
                    guard titleMatches.count <= 1 else { throw DatabaseError.ambiguousGradeTarget }
                    selectedExamID = titleMatches.first?.id
                }
                if let selectedExamID, let previous = priorExamIDs.first, selectedExamID != previous {
                    throw DatabaseError.staleGradeImport
                }

                let currentStudents = try gradeResolutionStudentsLocked(classID: plan.classID)
                let recordsByID = Dictionary(grouping: plan.acceptedRecords, by: { $0.record.id }).compactMapValues(\.first)
                let definitionsByID = Dictionary(grouping: plan.scoreDefinitions, by: \.id).compactMapValues(\.first)
                let assessmentOperationsByID = Dictionary(grouping: plan.assessments, by: \.scoreDefinitionID).compactMapValues(\.first)
                guard definitionsByID.count == plan.scoreDefinitions.count,
                      assessmentOperationsByID.count == plan.assessments.count,
                      Set(definitionsByID.keys) == Set(assessmentOperationsByID.keys) else {
                    throw DatabaseError.staleGradeImport
                }
                for record in plan.acceptedRecords {
                    guard try studentBelongsToClassLocked(studentID: record.studentID, classID: plan.classID),
                          currentStudents.contains(where: { $0.id == record.studentID }) else { throw DatabaseError.staleGradeImport }
                    if record.resolutionMethod != "manual" {
                        let outcome = GradeImportPipeline().resolve(records: [record.record], students: currentStudents, metadata: plan.exam)[record.record.sourceRowID]
                        guard let outcome, case .uniquelyResolved(let currentID, _) = outcome, currentID == record.studentID else { throw DatabaseError.staleGradeImport }
                    }
                }
                var confirmedTargets = Set<String>()
                for operation in plan.scoreOperations {
                    guard let accepted = recordsByID[operation.recordID], accepted.studentID == operation.studentID,
                          accepted.record.scoreDefinitionID == operation.scoreDefinitionID,
                          let definition = definitionsByID[operation.scoreDefinitionID],
                          let assessmentOperation = assessmentOperationsByID[operation.scoreDefinitionID],
                          operation.assessmentID == assessmentOperation.assessmentID,
                          definition.action == assessmentOperation.action,
                          definition.label == assessmentOperation.label,
                          definition.kind == assessmentOperation.kind,
                          definition.maximumScore == assessmentOperation.maximumScore,
                          definition.expectedTargetUpdatedAt == assessmentOperation.expectedUpdatedAt,
                          (definition.action != .update || definition.targetAssessmentID == assessmentOperation.assessmentID) else { throw DatabaseError.staleGradeImport }
                    let key = "\(operation.assessmentID ?? operation.scoreDefinitionID):\(operation.studentID)"
                    guard confirmedTargets.insert(key).inserted else { throw DatabaseError.staleGradeImport }
                    switch operation.operation {
                    case .setScore(let value):
                        guard value.isFinite, value >= 0 else { throw DatabaseError.staleGradeImport }
                    case .setStatus(let value):
                        guard value.isExcludedFromStatistics, value != .unscored else { throw DatabaseError.staleGradeImport }
                    case .noChange: break
                    }
                    guard operation.classRank.map({ $0 > 0 }) ?? true,
                          operation.schoolRank.map({ $0 > 0 }) ?? true,
                          accepted.record.classRank == operation.classRank,
                          accepted.record.schoolRank == operation.schoolRank,
                          accepted.record.classRankScope == operation.classRankScope,
                          accepted.record.schoolRankScope == operation.schoolRankScope else { throw DatabaseError.staleGradeImport }
                }

                let importID = Self.opaqueIdentifier(prefix: "imp_")
                let now = Self.timestamp()
                let exam: StoredExamRecord
                if let selectedExamID {
                    guard let existing = try fetchExamLocked(examID: selectedExamID), existing.classID == plan.classID, existing.status == "active",
                          plan.exam.expectedExamUpdatedAt == nil || plan.exam.expectedExamUpdatedAt == existing.updatedAt else {
                        throw DatabaseError.staleGradeImport
                    }
                    exam = StoredExamRecord(id: existing.id, classID: existing.classID, title: ValueNormalizer.optionalText(plan.exam.title) ?? existing.title, examDate: ValueNormalizer.optionalText(plan.exam.assessmentDate) ?? existing.examDate, schoolTerm: ValueNormalizer.optionalText(plan.exam.schoolTerm) ?? existing.schoolTerm, status: existing.status, createdAt: existing.createdAt, updatedAt: now)
                    try updateExamLocked(exam)
                    try recordExamChangeLocked(before: existing, after: exam, operation: "update", importID: importID)
                } else {
                    exam = StoredExamRecord(id: Self.opaqueIdentifier(prefix: "exm_"), classID: plan.classID, title: ValueNormalizer.optionalText(plan.exam.title) ?? "未命名考试", examDate: ValueNormalizer.optionalText(plan.exam.assessmentDate), schoolTerm: ValueNormalizer.optionalText(plan.exam.schoolTerm), status: "active", createdAt: now, updatedAt: now)
                    try insertExamLocked(exam)
                    try recordExamChangeLocked(before: nil, after: exam, operation: "insert", importID: importID)
                }

                let activeAssessments = try fetchAssessmentRecordsLocked(classID: plan.classID, includeArchived: false)
                var automaticAssessmentTargets: [String: StoredAssessmentRecord] = [:]
                for operation in plan.assessments where operation.action == .create {
                    let label = ValueNormalizer.normalizedHeader(operation.label)
                    let matches = activeAssessments.filter {
                        $0.examID == exam.id && $0.kind == operation.kind && ValueNormalizer.normalizedHeader($0.title) == label
                    }
                    guard matches.count <= 1 else { throw DatabaseError.ambiguousGradeTarget }
                    if let match = matches.first { automaticAssessmentTargets[operation.scoreDefinitionID] = match }
                }

                var assessmentIDsByDefinition: [String: String] = [:]
                var assessmentRecords: [String: StoredAssessmentRecord] = [:]
                for operation in plan.assessments {
                    let assessment: StoredAssessmentRecord
                    if operation.action == .create {
                        if let existing = automaticAssessmentTargets[operation.scoreDefinitionID] {
                            assessment = StoredAssessmentRecord(id: existing.id, classID: existing.classID, title: operation.label, subject: operation.kind == .subjectScore ? operation.label : nil, assessmentDate: exam.examDate ?? existing.assessmentDate, schoolTerm: exam.schoolTerm ?? existing.schoolTerm, maximumScore: max(existing.maximumScore, operation.maximumScore), status: existing.status, createdAt: existing.createdAt, updatedAt: now, examID: exam.id, examTitle: exam.title, kind: operation.kind)
                            try updateAssessmentLocked(assessment)
                            try recordAssessmentChangeLocked(before: existing, after: assessment, operation: "update", importID: importID)
                        } else {
                            assessment = StoredAssessmentRecord(id: Self.opaqueIdentifier(prefix: "asm_"), classID: plan.classID, title: operation.label, subject: operation.kind == .subjectScore ? operation.label : nil, assessmentDate: exam.examDate, schoolTerm: exam.schoolTerm, maximumScore: operation.maximumScore, status: "active", createdAt: now, updatedAt: now, examID: exam.id, examTitle: exam.title, kind: operation.kind)
                            try insertAssessmentLocked(assessment)
                            try recordAssessmentChangeLocked(before: nil, after: assessment, operation: "insert", importID: importID)
                        }
                    } else {
                        guard let targetID = operation.assessmentID, let existing = existingTargets[targetID] else { throw DatabaseError.staleGradeImport }
                        assessment = StoredAssessmentRecord(id: existing.id, classID: existing.classID, title: operation.label, subject: operation.kind == .subjectScore ? operation.label : nil, assessmentDate: exam.examDate ?? existing.assessmentDate, schoolTerm: exam.schoolTerm ?? existing.schoolTerm, maximumScore: operation.maximumScore, status: existing.status, createdAt: existing.createdAt, updatedAt: now, examID: exam.id, examTitle: exam.title, kind: operation.kind)
                        try updateAssessmentLocked(assessment)
                        try recordAssessmentChangeLocked(before: existing, after: assessment, operation: "update", importID: importID)
                    }
                    assessmentIDsByDefinition[operation.scoreDefinitionID] = assessment.id
                    assessmentRecords[assessment.id] = assessment
                }

                var seenTargets = Set<String>()
                var insertedCount = 0
                var updatedCount = 0
                var skippedCount = 0
                for operation in plan.scoreOperations {
                    guard let acceptedRecord = recordsByID[operation.recordID], acceptedRecord.studentID == operation.studentID,
                          acceptedRecord.record.scoreDefinitionID == operation.scoreDefinitionID,
                          let assessmentID = assessmentIDsByDefinition[operation.scoreDefinitionID],
                          operation.assessmentID == nil || operation.assessmentID == assessmentID else {
                        throw DatabaseError.staleGradeImport
                    }
                    let targetKey = "\(assessmentID):\(operation.studentID)"
                    guard seenTargets.insert(targetKey).inserted else { throw DatabaseError.staleGradeImport }
                    guard let assessment = assessmentRecords[assessmentID] else { throw DatabaseError.staleGradeImport }
                    let storedScore = try fetchScoreLocked(assessmentID: assessmentID, studentID: operation.studentID)
                    let existing = storedScore?.deletedAt == nil ? storedScore : nil
                    let scoreValue: Double?
                    let status: ScoreStatus
                    switch operation.operation {
                    case .setScore(let value):
                        guard value.isFinite, value >= 0 else { throw DatabaseError.staleGradeImport }
                        scoreValue = value; status = .scored
                    case .setStatus(let value):
                        guard value.isExcludedFromStatistics, value != .unscored else { throw DatabaseError.staleGradeImport }
                        scoreValue = nil; status = value
                    case .noChange:
                        guard operation.classRank != nil || operation.schoolRank != nil else {
                            skippedCount += 1
                            continue
                        }
                        scoreValue = existing?.scoreValue
                        status = existing.flatMap { ScoreStatus(rawValue: $0.scoreStatus) } ?? .unscored
                    }
                    let sourceRow = operation.sourceLocations.first?.row
                    let scoreRecord = StoredScoreRecord(id: storedScore?.id ?? Self.opaqueIdentifier(prefix: "scr_"), assessmentID: assessmentID, studentID: operation.studentID, scoreValue: scoreValue, scoreStatus: status.rawValue, comment: operation.comment ?? existing?.comment, sourceRowNumber: sourceRow, createdAt: storedScore?.createdAt ?? now, updatedAt: now, sourceLocations: operation.sourceLocations, classRank: operation.classRank ?? existing?.classRank, schoolRank: operation.schoolRank ?? existing?.schoolRank, classRankScope: operation.classRank == nil ? (existing?.classRankScope ?? operation.classRankScope) : operation.classRankScope, schoolRankScope: operation.schoolRank == nil ? (existing?.schoolRankScope ?? operation.schoolRankScope) : operation.schoolRankScope)
                    if let storedScore {
                        try updateScoreLocked(scoreRecord)
                        try recordScoreChangeLocked(before: storedScore, after: scoreRecord, operation: storedScore.deletedAt == nil ? "update" : "restore", importID: importID)
                        updatedCount += 1
                    } else {
                        try insertScoreLocked(scoreRecord)
                        try recordScoreChangeLocked(before: nil, after: scoreRecord, operation: "insert", importID: importID)
                        insertedCount += 1
                    }
                }

                let orderedAssessmentIDs = plan.assessments.compactMap { assessmentIDsByDefinition[$0.scoreDefinitionID] }
                let rejectedCount = Set(plan.rejectedRecords.map(\.recordID)).count
                try insertImportBatchLocked(importID: importID, sourceFilename: plan.sourceFilename, sourceHash: plan.sourceHash, insertedCount: insertedCount, updatedCount: updatedCount, rejectedCount: rejectedCount, importKind: "student_grade", classID: plan.classID, assessmentID: orderedAssessmentIDs.first)
                for operation in plan.assessments {
                    guard let assessmentID = assessmentIDsByDefinition[operation.scoreDefinitionID] else { throw DatabaseError.staleGradeImport }
                    try insertImportBatchAssessmentLocked(importID: importID, assessmentID: assessmentID, scoreDefinitionID: operation.scoreDefinitionID)
                }
                // v8 keeps the review queue in the database, not just in the
                // preview: rejected rows and pipeline warnings must survive the
                // import so a teacher can audit them later.
                for record in plan.rejectedRecords {
                    try insertImportIssueLocked(
                        importID: importID,
                        severity: "error",
                        code: record.reasonCode,
                        message: record.reason,
                        rowNumber: record.sourceLocations.first?.row,
                        entityID: record.recordID
                    )
                }
                for issue in plan.issues {
                    try insertImportIssueLocked(
                        importID: importID,
                        severity: issue.severity == .error ? "error" : "warning",
                        code: issue.code,
                        message: issue.message,
                        rowNumber: issue.sourceLocations.first?.row,
                        entityID: issue.recordID
                    )
                }
                let reviewedRows = Set(plan.rejectedRecords.flatMap { $0.sourceLocations.map(\.row) }).sorted()
                logger.record(operation: "grade_import_commit", rowCount: plan.acceptedRecords.count, insertedCount: insertedCount, updatedCount: updatedCount, rejectedCount: rejectedCount, importID: importID, sourceHash: plan.sourceHash)
                guard let firstAssessmentID = orderedAssessmentIDs.first else { throw DatabaseError.staleGradeImport }
                return GradeImportResult(importID: importID, assessmentID: firstAssessmentID, sourceFilename: plan.sourceFilename, sourceHash: plan.sourceHash, insertedCount: insertedCount, updatedCount: updatedCount, skippedCount: skippedCount, rejectedCount: rejectedCount, reviewedRowNumbers: reviewedRows, assessmentIDs: orderedAssessmentIDs)
            }
        }
    }

    public func addStudent(draft: StudentDraft) throws -> StudentSummary {
        try synchronized {
            try transactionLocked {
                guard let name = ValueNormalizer.optionalText(draft.name) else {
                    throw DatabaseError.invalidStudentName
                }

                let studentNumber = ValueNormalizer.optionalText(draft.studentNumber)
                if let studentNumber {
                    let matches = try fetchStudentRecordsLocked(studentNumber: studentNumber)
                    if !matches.isEmpty {
                        throw DatabaseError.duplicateStudentNumber
                    }
                }

                let now = Self.timestamp()
                let record = StoredStudentRecord(
                    id: Self.opaqueIdentifier(prefix: "stu_"),
                    className: ValueNormalizer.optionalText(draft.className),
                    name: name,
                    studentNumber: studentNumber,
                    gender: ValueNormalizer.optionalText(draft.gender),
                    idNumber: ValueNormalizer.optionalText(draft.idNumber),
                    primarySchoolName: ValueNormalizer.optionalText(draft.primarySchoolName),
                    primarySchoolClass: ValueNormalizer.optionalText(draft.primarySchoolClass),
                    familyAddress: ValueNormalizer.optionalText(draft.familyAddress),
                    status: "active",
                    createdAt: now,
                    updatedAt: now
                )
                try insertStudentLocked(record)
                if let className = record.className {
                    let schoolClass = try ensureClassLocked(name: className)
                    try syncMembershipLocked(studentID: record.id, classID: schoolClass.id, studentStatus: record.status)
                }
                try recordStudentChangeLocked(before: nil, after: record, operation: "insert", importID: nil)
                return StudentSummary(
                    id: record.id,
                    name: record.name,
                    className: record.className,
                    studentNumber: record.studentNumber,
                    gender: record.gender
                )
            }
        }
    }

    /// Archives a student and its active contacts in one transaction. The
    /// records remain in the encrypted database and change history, but are
    /// no longer shown in the active student list.
    public func archiveStudent(studentID: String) throws {
        try synchronized {
            try transactionLocked {
                guard let row = try fetchStudentLocked(studentID: studentID),
                      let existing = decodeStudent(row),
                      existing.status == "active" else {
                    throw DatabaseError.recordNotFound
                }

                let archivedStudent = StoredStudentRecord(
                    id: existing.id,
                    className: existing.className,
                    name: existing.name,
                    studentNumber: existing.studentNumber,
                    gender: existing.gender,
                    idNumber: existing.idNumber,
                    primarySchoolName: existing.primarySchoolName,
                    primarySchoolClass: existing.primarySchoolClass,
                    familyAddress: existing.familyAddress,
                    status: "archived",
                    createdAt: existing.createdAt,
                    updatedAt: Self.timestamp()
                )
                try updateStudentLocked(archivedStudent)
                try updateMembershipStatusLocked(studentID: studentID, status: "archived", endedOn: Self.timestamp())
                try recordStudentChangeLocked(
                    before: existing,
                    after: archivedStudent,
                    operation: "archive",
                    importID: nil
                )

                for contact in try fetchContactsLocked(studentID: studentID) {
                    let archivedContact = StoredContactRecord(
                        id: contact.id,
                        studentID: contact.studentID,
                        name: contact.name,
                        relation: contact.relation,
                        phone: contact.phone,
                        contactRole: contact.contactRole,
                        contactOrder: contact.contactOrder,
                        sourceColumn: contact.sourceColumn,
                        isPrimary: contact.isPrimary,
                        status: "archived",
                        createdAt: contact.createdAt,
                        updatedAt: Self.timestamp()
                    )
                    try updateContactLocked(archivedContact)
                    try recordContactChangeLocked(
                        before: contact,
                        after: archivedContact,
                        operation: "archive",
                        importID: nil
                    )
                }
            }
        }
    }

    public func applyImport(_ request: DatabaseImportRequest) throws -> ImportResult {
        try synchronized {
            try transactionLocked {
                let importID = Self.opaqueIdentifier(prefix: "imp_")
                var insertedCount = 0
                var updatedCount = 0
                var rejectedCount = request.rejectedRowCount
                var reviewedRows: [Int] = []

                for row in request.rows {
                    switch try findMatchingStudentLocked(candidate: row.student) {
                    case .review:
                        reviewedRows.append(row.rowNumber)
                        rejectedCount += 1
                        continue
                    case .new(let forcedID):
                        let record = try makeNewStudentRecord(candidate: row.student, forcedID: forcedID)
                        try insertStudentLocked(record)
                        if let className = record.className {
                            let schoolClass = try ensureClassLocked(name: className, schoolYear: request.schoolYear)
                            try syncMembershipLocked(studentID: record.id, classID: schoolClass.id, studentStatus: record.status, importID: importID)
                        }
                        try recordStudentChangeLocked(before: nil, after: record, operation: "insert", importID: importID)
                        insertedCount += 1
                        try importContactsLocked(row.contacts, studentID: record.id, importID: importID)
                    case .existing(let existing):
                        let merged = merge(existing: existing, candidate: row.student)
                        try updateStudentLocked(merged)
                        if let className = merged.className {
                            let schoolClass = try ensureClassLocked(name: className, schoolYear: request.schoolYear)
                            try syncMembershipLocked(studentID: merged.id, classID: schoolClass.id, studentStatus: merged.status, importID: importID)
                        }
                        try recordStudentChangeLocked(before: existing, after: merged, operation: "update", importID: importID)
                        updatedCount += 1
                        try importContactsLocked(row.contacts, studentID: existing.id, importID: importID)
                    }
                }

                try insertImportBatchLocked(
                    importID: importID,
                    sourceFilename: request.sourceFilename,
                    sourceHash: request.sourceHash,
                    insertedCount: insertedCount,
                    updatedCount: updatedCount,
                    rejectedCount: rejectedCount
                )
                logger.record(
                    operation: "import_commit",
                    rowCount: request.rows.count,
                    insertedCount: insertedCount,
                    updatedCount: updatedCount,
                    rejectedCount: rejectedCount,
                    importID: importID,
                    sourceHash: request.sourceHash
                )
                return ImportResult(
                    importID: importID,
                    sourceFilename: request.sourceFilename,
                    sourceHash: request.sourceHash,
                    insertedCount: insertedCount,
                    updatedCount: updatedCount,
                    rejectedCount: rejectedCount,
                    reviewedRowNumbers: reviewedRows.sorted()
                )
            }
        }
    }

    /// Read-only preflight for conflicts that depend on the existing local
    /// database. No data is changed by this method.
    public func preflightImport(_ rows: [NormalizedImportRow]) throws -> [ImportIssue] {
        synchronized {
            var issues: [ImportIssue] = []
            for row in rows {
                do {
                    let match = try findMatchingStudentLocked(candidate: row.student)
                    switch match {
                    case .review:
                        issues.append(ImportIssue(rowNumber: row.rowNumber, code: "database_match_review", message: "现有学生记录使这一行无法唯一匹配，需要人工复核。"))
                    case .existing(let existing):
                        issues.append(contentsOf: try preflightContactIssuesLocked(
                            row.contacts,
                            rowNumber: row.rowNumber,
                            existingStudentID: existing.id
                        ))
                    case .new(_):
                        issues.append(contentsOf: try preflightContactIssuesLocked(
                            row.contacts,
                            rowNumber: row.rowNumber,
                            existingStudentID: nil
                        ))
                    }
                } catch {
                    issues.append(ImportIssue(rowNumber: row.rowNumber, code: "database_match_error", message: "无法使用本地数据库检查这一行。"))
                }
            }
            return issues
        }
    }

    public func addParentContact(studentID: String, draft: ParentContactDraft) throws -> ParentContact {
        try synchronized {
            try transactionLocked {
                guard let studentRow = try fetchStudentLocked(studentID: studentID),
                      let student = decodeStudent(studentRow),
                      student.status == "active" else {
                    throw DatabaseError.recordNotFound
                }
                let normalized = try normalizedDraft(draft)
                let now = Self.timestamp()
                let record = StoredContactRecord(
                    id: Self.opaqueIdentifier(prefix: "par_"),
                    studentID: studentID,
                    name: normalized.name,
                    relation: normalized.relation,
                    phone: normalized.phone,
                    contactRole: normalized.contactRole,
                    contactOrder: nil,
                    sourceColumn: nil,
                    isPrimary: normalized.isPrimary,
                    status: "active",
                    createdAt: now,
                    updatedAt: now
                )
                try insertContactLocked(record)
                try recordContactChangeLocked(before: nil, after: record, operation: "insert", importID: nil)
                return toPublicContact(record)
            }
        }
    }

    public func updateParentContact(contactID: String, draft: ParentContactDraft) throws -> ParentContact {
        try synchronized {
            try transactionLocked {
                guard let existing = try fetchContactLocked(contactID: contactID, includeArchived: false) else {
                    throw DatabaseError.recordNotFound
                }
                let normalized = try normalizedDraft(draft)
                let updated = StoredContactRecord(
                    id: existing.id,
                    studentID: existing.studentID,
                    name: normalized.name,
                    relation: normalized.relation,
                    phone: normalized.phone,
                    contactRole: normalized.contactRole,
                    contactOrder: existing.contactOrder,
                    sourceColumn: existing.sourceColumn,
                    isPrimary: normalized.isPrimary,
                    status: existing.status,
                    createdAt: existing.createdAt,
                    updatedAt: Self.timestamp()
                )
                try updateContactLocked(updated)
                try recordContactChangeLocked(before: existing, after: updated, operation: "update", importID: nil)
                return toPublicContact(updated)
            }
        }
    }

    public func archiveParentContact(contactID: String) throws {
        try synchronized {
            try transactionLocked {
                guard let existing = try fetchContactLocked(contactID: contactID, includeArchived: false) else {
                    throw DatabaseError.recordNotFound
                }
                let archived = StoredContactRecord(
                    id: existing.id,
                    studentID: existing.studentID,
                    name: existing.name,
                    relation: existing.relation,
                    phone: existing.phone,
                    contactRole: existing.contactRole,
                    contactOrder: existing.contactOrder,
                    sourceColumn: existing.sourceColumn,
                    isPrimary: existing.isPrimary,
                    status: "archived",
                    createdAt: existing.createdAt,
                    updatedAt: Self.timestamp()
                )
                try updateContactLocked(archived)
                try recordContactChangeLocked(before: existing, after: archived, operation: "archive", importID: nil)
            }
        }
    }

    public func tableNames() throws -> [String] {
        try synchronized {
            try queryLocked(
                sql: "SELECT name FROM sqlite_master WHERE type = 'table' ORDER BY name"
            ).compactMap { text($0, "name") }
        }
    }

    public func changeEventCount() throws -> Int {
        try synchronized { Int(try scalarIntegerLocked(sql: "SELECT COUNT(*) FROM change_event") ?? 0) }
    }

    public func studentCount() throws -> Int {
        try synchronized { Int(try scalarIntegerLocked(sql: "SELECT COUNT(*) FROM student WHERE status = 'active'") ?? 0) }
    }

    public func activeContactCount(studentID: String) throws -> Int {
        try synchronized {
            Int(try scalarIntegerLocked(
                sql: "SELECT COUNT(*) FROM parent_contact WHERE student_id = ? AND status = 'active'",
                arguments: [.text(studentID)]
            ) ?? 0)
        }
    }

    #if DEBUG
    /// Allows invariant tests to install a SQLite trigger that forces a write
    /// failure after the import transaction has begun.
    func executeSQLForTesting(_ sql: String) throws {
        try synchronized {
            var errorMessage: UnsafeMutablePointer<CChar>?
            let code = sqlite3_exec(database, sql, nil, nil, &errorMessage)
            if let errorMessage {
                let message = String(cString: errorMessage)
                sqlite3_free(errorMessage)
                throw DatabaseError.databaseFailure(operation: "execute script: \(message)", code: code)
            }
            guard code == SQLITE_OK else {
                throw DatabaseError.databaseFailure(operation: "execute script", code: code)
            }
        }
    }

    /// Migration DDL is fileprivate by design; tests that rebuild a legacy
    /// schema need it verbatim rather than a hand-copied duplicate.
    func migrationStatementsForTesting(upTo version: Int) -> [String] {
        let all = [SQL.migrationOne, SQL.migrationTwo, SQL.migrationThree, SQL.migrationFour, SQL.migrationFive, SQL.migrationSix, SQL.migrationSeven]
        return all.prefix(version).flatMap { $0 }
    }

    /// v8 invariants are about row shape, so tests need a narrow read hook.
    func rowCountForTesting(_ sql: String, arguments: [String] = []) throws -> Int {
        try synchronized { Int(try scalarIntegerLocked(sql: sql, arguments: arguments.map { .text($0) }) ?? 0) }
    }

    func scalarTextForTesting(_ sql: String, arguments: [String] = []) throws -> String? {
        try synchronized { try scalarTextLocked(sql: sql, arguments: arguments.map { .text($0) }) }
    }

    func migrateForTesting() throws {
        try synchronized { try migrateLocked() }
    }

    public func seedSyntheticData() throws {
        try synchronized {
            try transactionLocked {
                let student = StoredStudentRecord(
                    id: "stu_ui_demo",
                    className: "八年级1班",
                    name: "Synthetic Student",
                    studentNumber: "SYNTH-001",
                    gender: nil,
                    idNumber: nil,
                    primarySchoolName: nil,
                    primarySchoolClass: nil,
                    familyAddress: nil,
                    status: "active",
                    createdAt: Self.timestamp(),
                    updatedAt: Self.timestamp()
                )
                if try fetchStudentLocked(studentID: student.id) == nil {
                    try insertStudentLocked(student)
                }
                let contact = StoredContactRecord(
                    id: "par_ui_demo",
                    studentID: student.id,
                    name: "Synthetic Parent",
                    relation: "家长",
                    phone: "13800000000",
                    contactRole: ContactRole.parent.rawValue,
                    contactOrder: nil,
                    sourceColumn: nil,
                    isPrimary: true,
                    status: "active",
                    createdAt: Self.timestamp(),
                    updatedAt: Self.timestamp()
                )
                if try fetchContactLocked(contactID: contact.id, includeArchived: true) == nil {
                    try insertContactLocked(contact)
                }
            }
        }
    }
    #endif
}

private extension EncryptedDatabaseService {
    enum SQLiteValue {
        case null
        case text(String)
        case integer(Int64)
        case real(Double)
        case blob(Data)
    }

    struct StoredStudentRecord: Codable, Equatable {
        let id: String
        let className: String?
        let name: String
        let studentNumber: String?
        let gender: String?
        let idNumber: String?
        let primarySchoolName: String?
        let primarySchoolClass: String?
        let familyAddress: String?
        let status: String
        let createdAt: String
        let updatedAt: String
    }

    struct StoredContactRecord: Codable, Equatable {
        let id: String
        let studentID: String
        let name: String?
        let relation: String?
        let phone: String?
        let contactRole: String
        let contactOrder: Int?
        let sourceColumn: String?
        let isPrimary: Bool
        let status: String
        let createdAt: String
        let updatedAt: String
    }

    struct StoredClassRecord: Codable, Equatable {
        let id: String
        let name: String
        let schoolYear: String?
        let gradeLevel: String?
        let status: String
        let createdAt: String
        let updatedAt: String
    }

    struct StoredExamRecord: Codable, Equatable {
        let id: String
        let classID: String
        let title: String
        let examDate: String?
        let schoolTerm: String?
        let status: String
        let createdAt: String
        let updatedAt: String
    }

    struct StoredAssessmentRecord: Codable, Equatable {
        let id: String
        let classID: String
        let title: String
        let subject: String?
        let assessmentDate: String?
        let schoolTerm: String?
        let maximumScore: Double
        let examID: String?
        let examTitle: String?
        let kind: AssessmentKind
        let status: String
        let createdAt: String
        let updatedAt: String

        init(id: String, classID: String, title: String, subject: String?, assessmentDate: String?, schoolTerm: String?, maximumScore: Double, status: String, createdAt: String, updatedAt: String, examID: String? = nil, examTitle: String? = nil, kind: AssessmentKind = .subjectScore) {
            self.id = id; self.classID = classID; self.title = title; self.subject = subject; self.assessmentDate = assessmentDate
            self.schoolTerm = schoolTerm; self.maximumScore = maximumScore; self.status = status; self.createdAt = createdAt; self.updatedAt = updatedAt
            self.examID = examID; self.examTitle = examTitle; self.kind = kind
        }

        private enum CodingKeys: String, CodingKey { case id, classID, title, subject, assessmentDate, schoolTerm, maximumScore, status, createdAt, updatedAt, examID, examTitle, kind }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            self.init(id: try c.decode(String.self, forKey: .id), classID: try c.decode(String.self, forKey: .classID), title: try c.decode(String.self, forKey: .title), subject: try c.decodeIfPresent(String.self, forKey: .subject), assessmentDate: try c.decodeIfPresent(String.self, forKey: .assessmentDate), schoolTerm: try c.decodeIfPresent(String.self, forKey: .schoolTerm), maximumScore: try c.decode(Double.self, forKey: .maximumScore), status: try c.decode(String.self, forKey: .status), createdAt: try c.decode(String.self, forKey: .createdAt), updatedAt: try c.decode(String.self, forKey: .updatedAt), examID: try c.decodeIfPresent(String.self, forKey: .examID), examTitle: try c.decodeIfPresent(String.self, forKey: .examTitle), kind: try c.decodeIfPresent(AssessmentKind.self, forKey: .kind) ?? .subjectScore)
        }
    }

    struct StoredScoreRecord: Codable, Equatable {
        let id: String
        let assessmentID: String
        let studentID: String
        /// v8: the participation row this score belongs to. Resolved from
        /// (assessment.exam_id, student_id) on write; nil for assessments with
        /// no exam and for legacy rows that predate migration 7's backfill.
        let participationID: String?
        let scoreValue: Double?
        let scoreStatus: String
        let comment: String?
        let classRank: Int?
        let schoolRank: Int?
        let classRankScope: GradeRankScope
        let schoolRankScope: GradeRankScope
        let sourceRowNumber: Int?
        let sourceLocations: [SourceLocation]
        let createdAt: String
        let updatedAt: String
        let deletedAt: String?
        /// v8: where the stored rank came from — the imported file or a local
        /// computation. Ranks live only here; RankSnapshot is gone.
        let rankOrigin: String

        init(id: String, assessmentID: String, studentID: String, scoreValue: Double?, scoreStatus: String, comment: String?, sourceRowNumber: Int?, createdAt: String, updatedAt: String, sourceLocations: [SourceLocation] = [], classRank: Int? = nil, schoolRank: Int? = nil, classRankScope: GradeRankScope = .overall, schoolRankScope: GradeRankScope = .overall, deletedAt: String? = nil, participationID: String? = nil, rankOrigin: String = "imported") {
            self.id = id; self.assessmentID = assessmentID; self.studentID = studentID; self.participationID = participationID; self.scoreValue = scoreValue; self.scoreStatus = scoreStatus
            self.comment = comment; self.classRank = classRank; self.schoolRank = schoolRank; self.classRankScope = classRankScope; self.schoolRankScope = schoolRankScope; self.sourceRowNumber = sourceRowNumber; self.createdAt = createdAt; self.updatedAt = updatedAt; self.sourceLocations = sourceLocations; self.deletedAt = deletedAt; self.rankOrigin = rankOrigin
        }

        private enum CodingKeys: String, CodingKey { case id, assessmentID, studentID, scoreValue, scoreStatus, comment, classRank, schoolRank, classRankScope, schoolRankScope, sourceRowNumber, createdAt, updatedAt, sourceLocations, deletedAt }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            self.init(id: try c.decode(String.self, forKey: .id), assessmentID: try c.decode(String.self, forKey: .assessmentID), studentID: try c.decode(String.self, forKey: .studentID), scoreValue: try c.decodeIfPresent(Double.self, forKey: .scoreValue), scoreStatus: try c.decode(String.self, forKey: .scoreStatus), comment: try c.decodeIfPresent(String.self, forKey: .comment), sourceRowNumber: try c.decodeIfPresent(Int.self, forKey: .sourceRowNumber), createdAt: try c.decode(String.self, forKey: .createdAt), updatedAt: try c.decode(String.self, forKey: .updatedAt), sourceLocations: try c.decodeIfPresent([SourceLocation].self, forKey: .sourceLocations) ?? [], classRank: try c.decodeIfPresent(Int.self, forKey: .classRank), schoolRank: try c.decodeIfPresent(Int.self, forKey: .schoolRank), classRankScope: try c.decodeIfPresent(GradeRankScope.self, forKey: .classRankScope) ?? .overall, schoolRankScope: try c.decodeIfPresent(GradeRankScope.self, forKey: .schoolRankScope) ?? .overall, deletedAt: try c.decodeIfPresent(String.self, forKey: .deletedAt))
        }
    }

    struct StoredGradeHistoryRecord: Codable, Equatable {
        let id: String
        let assessmentID: String
        let title: String
        let subject: String?
        let assessmentDate: String?
        let scoreValue: Double?
        let maximumScore: Double
        let scoreStatus: String
        let comment: String?
        let classRank: Int?
        let schoolRank: Int?
        let classRankScope: GradeRankScope
        let schoolRankScope: GradeRankScope
        let examID: String?
        let examTitle: String?
        let kind: AssessmentKind

        init(id: String, assessmentID: String, title: String, subject: String?, assessmentDate: String?, scoreValue: Double?, maximumScore: Double, scoreStatus: String, comment: String?, examID: String? = nil, examTitle: String? = nil, kind: AssessmentKind = .subjectScore, classRank: Int? = nil, schoolRank: Int? = nil, classRankScope: GradeRankScope = .overall, schoolRankScope: GradeRankScope = .overall) {
            self.id = id; self.assessmentID = assessmentID; self.title = title; self.subject = subject; self.assessmentDate = assessmentDate
            self.scoreValue = scoreValue; self.maximumScore = maximumScore; self.scoreStatus = scoreStatus; self.comment = comment; self.examID = examID; self.examTitle = examTitle; self.kind = kind; self.classRank = classRank; self.schoolRank = schoolRank; self.classRankScope = classRankScope; self.schoolRankScope = schoolRankScope
        }
    }

    enum StudentMatch {
        case new(forcedID: String?)
        case existing(StoredStudentRecord)
        case review
    }

    enum ContactMatch {
        case none
        case existing(StoredContactRecord)
        case review
    }

    enum GradeStudentMatch {
        case existing(StoredStudentRecord)
        case review
    }

    struct NormalizedDraft {
        let name: String?
        let relation: String?
        let phone: String?
        let contactRole: String
        let isPrimary: Bool
    }

    enum SQL {
        static let migrationOne: [String] = [
            """
            CREATE TABLE IF NOT EXISTS student (
                student_id TEXT PRIMARY KEY,
                class_name TEXT,
                name TEXT NOT NULL,
                student_number TEXT,
                gender TEXT,
                id_number TEXT,
                primary_school_name TEXT,
                primary_school_class TEXT,
                family_address TEXT,
                status TEXT NOT NULL DEFAULT 'active',
                created_at TEXT NOT NULL,
                updated_at TEXT NOT NULL
            )
            """,
            """
            CREATE TABLE IF NOT EXISTS parent_contact (
                parent_id TEXT PRIMARY KEY,
                student_id TEXT NOT NULL,
                parent_name TEXT,
                relation TEXT,
                phone TEXT,
                contact_role TEXT NOT NULL DEFAULT 'unknown',
                contact_order INTEGER,
                source_column TEXT,
                is_primary INTEGER NOT NULL DEFAULT 0,
                status TEXT NOT NULL DEFAULT 'active',
                created_at TEXT NOT NULL,
                updated_at TEXT NOT NULL,
                FOREIGN KEY(student_id) REFERENCES student(student_id)
            )
            """,
            """
            CREATE TABLE IF NOT EXISTS import_batch (
                import_id TEXT PRIMARY KEY,
                source_filename TEXT,
                source_hash TEXT NOT NULL,
                imported_at TEXT NOT NULL,
                inserted_count INTEGER NOT NULL,
                updated_count INTEGER NOT NULL,
                rejected_count INTEGER NOT NULL
            )
            """,
            """
            CREATE TABLE IF NOT EXISTS change_event (
                event_id TEXT PRIMARY KEY,
                entity_type TEXT NOT NULL,
                entity_id TEXT NOT NULL,
                operation TEXT NOT NULL,
                before_json TEXT,
                after_json TEXT,
                import_id TEXT,
                created_at TEXT NOT NULL
            )
            """,
            "CREATE INDEX IF NOT EXISTS idx_student_number ON student(student_number)",
            "CREATE INDEX IF NOT EXISTS idx_student_name_class ON student(name, class_name, primary_school_class)",
            "CREATE INDEX IF NOT EXISTS idx_parent_contact_student ON parent_contact(student_id, status)",
            "CREATE INDEX IF NOT EXISTS idx_parent_contact_phone ON parent_contact(student_id, phone)",
            "CREATE INDEX IF NOT EXISTS idx_parent_contact_source ON parent_contact(student_id, source_column, contact_order)"
        ]

        static let migrationTwo: [String] = [
            """
            CREATE TABLE IF NOT EXISTS school_class (
                class_id TEXT PRIMARY KEY,
                name TEXT NOT NULL,
                school_year TEXT,
                grade_level TEXT,
                status TEXT NOT NULL DEFAULT 'active',
                created_at TEXT NOT NULL,
                updated_at TEXT NOT NULL
            )
            """,
            """
            CREATE TABLE IF NOT EXISTS student_class_membership (
                membership_id TEXT PRIMARY KEY,
                student_id TEXT NOT NULL,
                class_id TEXT NOT NULL,
                status TEXT NOT NULL DEFAULT 'active',
                started_on TEXT,
                ended_on TEXT,
                created_at TEXT NOT NULL,
                updated_at TEXT NOT NULL,
                UNIQUE(student_id, class_id),
                FOREIGN KEY(student_id) REFERENCES student(student_id),
                FOREIGN KEY(class_id) REFERENCES school_class(class_id)
            )
            """,
            """
            CREATE TABLE IF NOT EXISTS assessment (
                assessment_id TEXT PRIMARY KEY,
                class_id TEXT NOT NULL,
                title TEXT NOT NULL,
                subject TEXT,
                assessment_date TEXT,
                school_term TEXT,
                maximum_score REAL NOT NULL DEFAULT 100,
                status TEXT NOT NULL DEFAULT 'active',
                created_at TEXT NOT NULL,
                updated_at TEXT NOT NULL,
                FOREIGN KEY(class_id) REFERENCES school_class(class_id)
            )
            """,
            """
            CREATE TABLE IF NOT EXISTS student_score (
                score_id TEXT PRIMARY KEY,
                assessment_id TEXT NOT NULL,
                student_id TEXT NOT NULL,
                score_value REAL,
                score_status TEXT NOT NULL DEFAULT 'scored',
                comment TEXT,
                source_row_number INTEGER,
                created_at TEXT NOT NULL,
                updated_at TEXT NOT NULL,
                UNIQUE(assessment_id, student_id),
                CHECK (
                    (score_status = 'scored' AND score_value IS NOT NULL)
                    OR (score_status IN ('absent', 'exempt') AND score_value IS NULL)
                ),
                FOREIGN KEY(assessment_id) REFERENCES assessment(assessment_id),
                FOREIGN KEY(student_id) REFERENCES student(student_id)
            )
            """,
            "ALTER TABLE import_batch ADD COLUMN import_kind TEXT NOT NULL DEFAULT 'student_roster'",
            "ALTER TABLE import_batch ADD COLUMN class_id TEXT",
            "ALTER TABLE import_batch ADD COLUMN assessment_id TEXT",
            "CREATE INDEX IF NOT EXISTS idx_assessment_class_date ON assessment(class_id, assessment_date)",
            "CREATE INDEX IF NOT EXISTS idx_student_score_student ON student_score(student_id, assessment_id)",
            "CREATE INDEX IF NOT EXISTS idx_membership_class_student ON student_class_membership(class_id, student_id, status)",
            "CREATE INDEX IF NOT EXISTS idx_import_batch_context ON import_batch(import_kind, assessment_id, source_hash)"
        ]

        static let migrationThree: [String] = [
            """
            CREATE TABLE IF NOT EXISTS exam (
                exam_id TEXT PRIMARY KEY,
                class_id TEXT NOT NULL,
                title TEXT NOT NULL,
                exam_date TEXT,
                school_term TEXT,
                status TEXT NOT NULL DEFAULT 'active',
                created_at TEXT NOT NULL,
                updated_at TEXT NOT NULL,
                FOREIGN KEY(class_id) REFERENCES school_class(class_id)
            )
            """,
            "ALTER TABLE assessment ADD COLUMN exam_id TEXT REFERENCES exam(exam_id)",
            "ALTER TABLE assessment ADD COLUMN kind TEXT NOT NULL DEFAULT 'subject_score' CHECK (kind IN ('subject_score', 'total'))",
            "ALTER TABLE student_score ADD COLUMN source_locations_json TEXT",
            "ALTER TABLE change_event ADD COLUMN source_locations_json TEXT",
            """
            CREATE TABLE IF NOT EXISTS import_batch_assessment (
                import_id TEXT NOT NULL,
                assessment_id TEXT NOT NULL,
                score_definition_id TEXT NOT NULL,
                PRIMARY KEY(import_id, assessment_id),
                FOREIGN KEY(import_id) REFERENCES import_batch(import_id),
                FOREIGN KEY(assessment_id) REFERENCES assessment(assessment_id)
            )
            """,
            "CREATE INDEX IF NOT EXISTS idx_exam_class_date ON exam(class_id, exam_date)",
            "CREATE INDEX IF NOT EXISTS idx_assessment_exam ON assessment(exam_id, kind)",
            "CREATE INDEX IF NOT EXISTS idx_import_batch_assessment_assessment ON import_batch_assessment(assessment_id, import_id)"
        ]

        static let migrationFour: [String] = [
            "ALTER TABLE student_score RENAME TO student_score_v3",
            """
            CREATE TABLE student_score (
                score_id TEXT PRIMARY KEY,
                assessment_id TEXT NOT NULL,
                student_id TEXT NOT NULL,
                score_value REAL,
                score_status TEXT NOT NULL DEFAULT 'scored' CHECK (score_status IN ('scored', 'absent', 'exempt', 'unscored')),
                comment TEXT,
                class_rank INTEGER CHECK (class_rank IS NULL OR class_rank > 0),
                school_rank INTEGER CHECK (school_rank IS NULL OR school_rank > 0),
                source_row_number INTEGER,
                created_at TEXT NOT NULL,
                updated_at TEXT NOT NULL,
                source_locations_json TEXT,
                UNIQUE(assessment_id, student_id),
                CHECK (
                    (score_status = 'scored' AND score_value IS NOT NULL)
                    OR (score_status IN ('absent', 'exempt', 'unscored') AND score_value IS NULL)
                ),
                FOREIGN KEY(assessment_id) REFERENCES assessment(assessment_id),
                FOREIGN KEY(student_id) REFERENCES student(student_id)
            )
            """,
            "INSERT INTO student_score (score_id, assessment_id, student_id, score_value, score_status, comment, source_row_number, created_at, updated_at, source_locations_json) SELECT score_id, assessment_id, student_id, score_value, score_status, comment, source_row_number, created_at, updated_at, source_locations_json FROM student_score_v3",
            "DROP TABLE student_score_v3",
            "CREATE INDEX IF NOT EXISTS idx_student_score_student ON student_score(student_id, assessment_id)"
        ]

        static let migrationFive: [String] = [
            "ALTER TABLE student_score ADD COLUMN deleted_at TEXT",
            "CREATE INDEX IF NOT EXISTS idx_student_score_active ON student_score(student_id, assessment_id, deleted_at)"
        ]

        static let migrationSix: [String] = [
            "ALTER TABLE student_score ADD COLUMN class_rank_scope TEXT NOT NULL DEFAULT 'overall' CHECK (class_rank_scope IN ('overall', 'subject'))",
            "ALTER TABLE student_score ADD COLUMN school_rank_scope TEXT NOT NULL DEFAULT 'overall' CHECK (school_rank_scope IN ('overall', 'subject'))"
        ]

        /// v8 (Stage 0): identity per exam, frozen class, rank origin, import audit,
        /// subject dictionary, and the assessment/exam knobs that decide how totals
        /// and averages are computed.
        static let migrationSeven: [String] = [
            """
            CREATE TABLE IF NOT EXISTS subject (
                subject_id TEXT PRIMARY KEY,
                name TEXT NOT NULL,
                short_name TEXT,
                sort_order INTEGER,
                status TEXT NOT NULL DEFAULT 'active',
                created_at TEXT NOT NULL,
                updated_at TEXT NOT NULL
            )
            """,
            "CREATE UNIQUE INDEX IF NOT EXISTS ux_subject_name ON subject(name)",
            """
            CREATE TABLE IF NOT EXISTS subject_alias (
                alias_id TEXT PRIMARY KEY,
                subject_id TEXT NOT NULL,
                alias TEXT NOT NULL,
                normalized_alias TEXT NOT NULL,
                created_at TEXT NOT NULL,
                FOREIGN KEY(subject_id) REFERENCES subject(subject_id)
            )
            """,
            "CREATE UNIQUE INDEX IF NOT EXISTS ux_subject_alias_normalized ON subject_alias(normalized_alias)",
            """
            CREATE TABLE IF NOT EXISTS exam_participation (
                participation_id TEXT PRIMARY KEY,
                exam_id TEXT NOT NULL,
                student_id TEXT NOT NULL,
                exam_number TEXT,
                admission_ticket TEXT,
                class_id_at_exam TEXT,
                attendance TEXT NOT NULL DEFAULT 'full'
                    CHECK (attendance IN ('full', 'partial', 'none')),
                created_at TEXT NOT NULL,
                updated_at TEXT NOT NULL,
                UNIQUE(exam_id, student_id),
                UNIQUE(exam_id, admission_ticket),
                FOREIGN KEY(exam_id) REFERENCES exam(exam_id),
                FOREIGN KEY(student_id) REFERENCES student(student_id),
                FOREIGN KEY(class_id_at_exam) REFERENCES school_class(class_id)
            )
            """,
            """
            CREATE TABLE IF NOT EXISTS import_issue (
                issue_id TEXT PRIMARY KEY,
                import_id TEXT,
                exam_id TEXT,
                assessment_id TEXT,
                entity_id TEXT,
                row_number INTEGER,
                severity TEXT NOT NULL DEFAULT 'error'
                    CHECK (severity IN ('info', 'warning', 'error')),
                code TEXT NOT NULL,
                message TEXT NOT NULL,
                payload_json TEXT,
                resolved_at TEXT,
                created_at TEXT NOT NULL,
                FOREIGN KEY(import_id) REFERENCES import_batch(import_id)
            )
            """,
            "CREATE INDEX IF NOT EXISTS idx_import_issue_import ON import_issue(import_id, severity)",
            "CREATE INDEX IF NOT EXISTS idx_import_issue_row ON import_issue(row_number)",
            "ALTER TABLE exam ADD COLUMN kind TEXT NOT NULL DEFAULT 'school' CHECK (kind IN ('school', 'grade', 'district', 'league'))",
            "ALTER TABLE exam ADD COLUMN scope TEXT NOT NULL DEFAULT 'class' CHECK (scope IN ('class', 'grade', 'multi_school'))",
            "ALTER TABLE exam ADD COLUMN baseline_exam_id TEXT REFERENCES exam(exam_id)",
            "ALTER TABLE exam ADD COLUMN total_source TEXT NOT NULL DEFAULT 'computed' CHECK (total_source IN ('computed', 'imported', 'both'))",
            "ALTER TABLE exam ADD COLUMN partial_absent_in_rank INTEGER NOT NULL DEFAULT 1 CHECK (partial_absent_in_rank IN (0, 1))",
            "ALTER TABLE exam ADD COLUMN absent_in_denominator INTEGER NOT NULL DEFAULT 0 CHECK (absent_in_denominator IN (0, 1))",
            "ALTER TABLE exam ADD COLUMN unscanned_in_denominator INTEGER NOT NULL DEFAULT 0 CHECK (unscanned_in_denominator IN (0, 1))",
            "ALTER TABLE assessment ADD COLUMN subject_id TEXT REFERENCES subject(subject_id)",
            "ALTER TABLE assessment ADD COLUMN pass_score REAL",
            "ALTER TABLE assessment ADD COLUMN excellent_score REAL",
            "ALTER TABLE assessment ADD COLUMN counts_in_total INTEGER NOT NULL DEFAULT 1 CHECK (counts_in_total IN (0, 1))",
            "ALTER TABLE student_score RENAME TO student_score_v6",
            """
            CREATE TABLE student_score (
                score_id TEXT PRIMARY KEY,
                assessment_id TEXT NOT NULL,
                participation_id TEXT,
                student_id TEXT NOT NULL,
                score_value REAL,
                score_status TEXT NOT NULL DEFAULT 'scored' CHECK (score_status IN ('scored', 'absent', 'exempt', 'unscanned', 'excluded', 'unscored')),
                comment TEXT,
                class_rank INTEGER CHECK (class_rank IS NULL OR class_rank > 0),
                school_rank INTEGER CHECK (school_rank IS NULL OR school_rank > 0),
                class_rank_scope TEXT NOT NULL DEFAULT 'overall' CHECK (class_rank_scope IN ('overall', 'subject')),
                school_rank_scope TEXT NOT NULL DEFAULT 'overall' CHECK (school_rank_scope IN ('overall', 'subject')),
                rank_origin TEXT NOT NULL DEFAULT 'imported' CHECK (rank_origin IN ('imported', 'computed')),
                source_row_number INTEGER,
                source_locations_json TEXT,
                created_at TEXT NOT NULL,
                updated_at TEXT NOT NULL,
                deleted_at TEXT,
                UNIQUE(assessment_id, student_id),
                CHECK (
                    (score_status = 'scored' AND score_value IS NOT NULL)
                    OR (score_status IN ('absent', 'exempt', 'unscanned', 'excluded', 'unscored') AND score_value IS NULL)
                ),
                FOREIGN KEY(assessment_id) REFERENCES assessment(assessment_id),
                FOREIGN KEY(student_id) REFERENCES student(student_id),
                FOREIGN KEY(participation_id) REFERENCES exam_participation(participation_id)
            )
            """,
            """
            INSERT INTO student_score (score_id, assessment_id, student_id, score_value, score_status, comment, class_rank, school_rank, class_rank_scope, school_rank_scope, rank_origin, source_row_number, source_locations_json, created_at, updated_at, deleted_at)
            SELECT score_id, assessment_id, student_id, score_value, score_status, comment, class_rank, school_rank, class_rank_scope, school_rank_scope, 'imported', source_row_number, source_locations_json, created_at, updated_at, deleted_at
            FROM student_score_v6
            """,
            "DROP TABLE student_score_v6",
            "CREATE INDEX IF NOT EXISTS idx_student_score_student ON student_score(student_id, assessment_id)",
            "CREATE INDEX IF NOT EXISTS idx_student_score_active ON student_score(student_id, assessment_id, deleted_at)",
            "CREATE INDEX IF NOT EXISTS idx_student_score_class_rank ON student_score(assessment_id, class_rank)",
            "CREATE UNIQUE INDEX IF NOT EXISTS ux_student_score_participation ON student_score(participation_id, assessment_id) WHERE participation_id IS NOT NULL",
            // Backfill one participation per (exam, student) that already has scores.
            """
            INSERT OR IGNORE INTO exam_participation (participation_id, exam_id, student_id, class_id_at_exam, attendance, created_at, updated_at)
            SELECT 'par_legacy_' || lower(hex(randomblob(8))), a.exam_id, sc.student_id, a.class_id, 'full', datetime('now'), datetime('now')
            FROM student_score sc
            JOIN assessment a ON a.assessment_id = sc.assessment_id
            WHERE a.exam_id IS NOT NULL
            GROUP BY a.exam_id, sc.student_id
            """,
            """
            UPDATE student_score SET participation_id = (
                SELECT p.participation_id
                FROM exam_participation p
                JOIN assessment a ON a.exam_id = p.exam_id
                WHERE a.assessment_id = student_score.assessment_id
                  AND p.student_id = student_score.student_id
            )
            WHERE participation_id IS NULL
              AND assessment_id IN (SELECT assessment_id FROM assessment WHERE exam_id IS NOT NULL)
            """,
            // Derive attendance from the subject states that were just backfilled.
            """
            UPDATE exam_participation SET attendance = (
                SELECT CASE
                    WHEN COUNT(*) = 0 THEN 'full'
                    WHEN SUM(CASE WHEN sc.score_status = 'absent' THEN 1 ELSE 0 END) = COUNT(*) THEN 'none'
                    WHEN SUM(CASE WHEN sc.score_status = 'absent' THEN 1 ELSE 0 END) = 0 THEN 'full'
                    ELSE 'partial'
                END
                FROM student_score sc
                JOIN assessment a ON a.assessment_id = sc.assessment_id
                WHERE a.exam_id = exam_participation.exam_id
                  AND sc.student_id = exam_participation.student_id
                  AND sc.deleted_at IS NULL
            )
            """
        ]
    }

    func openAndMigrate() throws {
        try synchronized { try openAndMigrateLocked() }
    }

    func openAndMigrateLocked() throws {
        let directory = databaseURL.deletingLastPathComponent()
        try fileManager.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.complete]
        )

        var handle: OpaquePointer?
        let openCode = databaseURL.path.withCString { path in
            sqlite3_open_v2(
                path,
                &handle,
                SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX,
                nil
            )
        }
        guard openCode == SQLITE_OK, let handle else {
            if let handle { sqlite3_close(handle) }
            throw DatabaseError.openFailed(openCode)
        }
        database = handle

        do {
            let key = try keyStore.loadOrCreateKey()
            let keyCode = key.withUnsafeBytes { bytes in
                sqlite3_key(handle, bytes.baseAddress, Int32(key.count))
            }
            guard keyCode == SQLITE_OK else { throw DatabaseError.keyRejected }

            try executeLocked(sql: "PRAGMA foreign_keys = ON;")
            try executeLocked(sql: "PRAGMA cipher_memory_security = ON;")
            guard try scalarTextLocked(sql: "PRAGMA cipher_version;") != nil else {
                throw DatabaseError.sqlCipherUnavailable
            }
            do {
                _ = try scalarIntegerLocked(sql: "SELECT COUNT(*) FROM sqlite_master")
            } catch {
                // SQLCipher reports a wrong key as a failure while reading the
                // encrypted catalog. Treat a damaged catalog the same way at
                // the import boundary; callers must not mistake it for a
                // schema migration failure.
                throw DatabaseError.keyRejected
            }
            try migrateLocked()
            try fileManager.setAttributes(
                [.protectionKey: FileProtectionType.complete],
                ofItemAtPath: databaseURL.path
            )
            excludeFromAutomaticBackup(at: directory)
            excludeFromAutomaticBackup(at: databaseURL)
        } catch {
            closeLocked()
            throw error
        }
    }

    func excludeFromAutomaticBackup(at url: URL) {
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var securedURL = url
        try? securedURL.setResourceValues(values)
    }

    func migrateLocked() throws {
        let currentVersion = Int(try scalarIntegerLocked(sql: "PRAGMA user_version") ?? 0)
        guard currentVersion <= 7 else {
            throw DatabaseError.migrationFailed
        }

        if currentVersion < 1 {
            do {
                try executeLocked(sql: "BEGIN IMMEDIATE")
                for statement in SQL.migrationOne {
                    try executeLocked(sql: statement)
                }
                try executeLocked(sql: "PRAGMA user_version = 1")
                try executeLocked(sql: "COMMIT")
            } catch {
                try? executeLocked(sql: "ROLLBACK")
                throw DatabaseError.migrationFailed
            }
        }

        if currentVersion < 2 {
            do {
                try executeLocked(sql: "BEGIN IMMEDIATE")
                for statement in SQL.migrationTwo { try executeLocked(sql: statement) }
                try backfillClassIdentityLocked()
                try executeLocked(sql: "PRAGMA user_version = 2")
                try executeLocked(sql: "COMMIT")
            } catch {
                try? executeLocked(sql: "ROLLBACK")
                throw DatabaseError.migrationFailed
            }
        }

        let migratedVersion = Int(try scalarIntegerLocked(sql: "PRAGMA user_version") ?? 0)
        if migratedVersion < 3 {
            do {
                try executeLocked(sql: "BEGIN IMMEDIATE")
                for statement in SQL.migrationThree { try executeLocked(sql: statement) }
                try executeLocked(sql: "PRAGMA user_version = 3")
                try executeLocked(sql: "COMMIT")
            } catch {
                try? executeLocked(sql: "ROLLBACK")
                throw DatabaseError.migrationFailed
            }
        }

        let finalVersion = Int(try scalarIntegerLocked(sql: "PRAGMA user_version") ?? 0)
        if finalVersion < 4 {
            do {
                try executeLocked(sql: "BEGIN IMMEDIATE")
                for statement in SQL.migrationFour { try executeLocked(sql: statement) }
                try executeLocked(sql: "PRAGMA user_version = 4")
                try executeLocked(sql: "COMMIT")
            } catch {
                try? executeLocked(sql: "ROLLBACK")
                throw DatabaseError.migrationFailed
            }
        }

        let postGradebookVersion = Int(try scalarIntegerLocked(sql: "PRAGMA user_version") ?? 0)
        if postGradebookVersion < 5 {
            do {
                try executeLocked(sql: "BEGIN IMMEDIATE")
                for statement in SQL.migrationFive { try executeLocked(sql: statement) }
                try executeLocked(sql: "PRAGMA user_version = 5")
                try executeLocked(sql: "COMMIT")
            } catch {
                try? executeLocked(sql: "ROLLBACK")
                throw DatabaseError.migrationFailed
            }
        }

        let rankScopeVersion = Int(try scalarIntegerLocked(sql: "PRAGMA user_version") ?? 0)
        if rankScopeVersion < 6 {
            do {
                try executeLocked(sql: "BEGIN IMMEDIATE")
                for statement in SQL.migrationSix { try executeLocked(sql: statement) }
                try executeLocked(sql: "PRAGMA user_version = 6")
                try executeLocked(sql: "COMMIT")
            } catch {
                try? executeLocked(sql: "ROLLBACK")
                throw DatabaseError.migrationFailed
            }
        }

        let v8Version = Int(try scalarIntegerLocked(sql: "PRAGMA user_version") ?? 0)
        if v8Version < 7 {
            do {
                try executeLocked(sql: "BEGIN IMMEDIATE")
                for statement in SQL.migrationSeven { try executeLocked(sql: statement) }
                try executeLocked(sql: "PRAGMA user_version = 7")
                try executeLocked(sql: "COMMIT")
            } catch {
                try? executeLocked(sql: "ROLLBACK")
                throw DatabaseError.migrationFailed
            }
        }
    }

    func backfillClassIdentityLocked() throws {
        let classRows = try queryLocked(
            sql: "SELECT DISTINCT NULLIF(class_name, '') AS name FROM student WHERE NULLIF(class_name, '') IS NOT NULL"
        )
        for row in classRows {
            guard let name = text(row, "name") else { continue }
            // A roster imported with school-year metadata may already have a
            // class row whose school_year is non-NULL. Do not create a second
            // year-less class just because the legacy student row has only a
            // class name.
            if try fetchClassByNameLocked(name: name, schoolYear: nil) == nil,
               try fetchAnyClassByNameLocked(name: name) == nil {
                _ = try ensureClassLocked(name: name)
            }
        }

        let students = try queryLocked(
            sql: "SELECT student_id, class_name, status FROM student WHERE NULLIF(class_name, '') IS NOT NULL"
        )
        for row in students {
            guard let studentID = text(row, "student_id"), let className = text(row, "class_name") else { continue }
            let activeMemberships = try queryLocked(
                sql: """
                    SELECT m.membership_id
                    FROM student_class_membership m
                    JOIN school_class c ON c.class_id = m.class_id
                    WHERE m.student_id = ? AND m.status = 'active'
                    ORDER BY CASE WHEN c.name COLLATE NOCASE = ? THEN 0 ELSE 1 END, c.created_at, m.created_at, c.class_id
                    """,
                arguments: [.text(studentID), .text(className)]
            )
            if let retainedMembershipID = activeMemberships.first.flatMap({ text($0, "membership_id") }) {
                // A student has one current class. Prefer the link matching the
                // roster class name, then keep the oldest when duplicate rows remain.
                for membership in activeMemberships.dropFirst() {
                    guard let membershipID = text(membership, "membership_id"), membershipID != retainedMembershipID else { continue }
                    let now = Self.timestamp()
                    try executeLocked(
                        sql: "UPDATE student_class_membership SET status = 'inactive', ended_on = ?, updated_at = ? WHERE membership_id = ? AND status = 'active'",
                        arguments: [.text(now), .text(now), .text(membershipID)]
                    )
                }
                continue
            }
            guard let schoolClass = try fetchClassByNameLocked(name: className, schoolYear: nil) ?? fetchAnyClassByNameLocked(name: className) else { continue }
            let now = Self.timestamp()
            try executeLocked(
                sql: "INSERT OR IGNORE INTO student_class_membership (membership_id, student_id, class_id, status, started_on, ended_on, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
                arguments: [
                    .text(Self.opaqueIdentifier(prefix: "mem_")), .text(studentID), .text(schoolClass.id),
                    .text(text(row, "status") == "active" ? "active" : "archived"), .null, .null, .text(now), .text(now)
                ]
            )
        }
    }

    func closeLocked() {
        if let database {
            sqlite3_close_v2(database)
            self.database = nil
        }
    }

    func synchronized<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    func transactionLocked<T>(_ body: () throws -> T) throws -> T {
        try executeLocked(sql: "BEGIN IMMEDIATE")
        do {
            let result = try body()
            try executeLocked(sql: "COMMIT")
            return result
        } catch {
            try? executeLocked(sql: "ROLLBACK")
            throw error
        }
    }

    func executeLocked(sql: String, arguments: [SQLiteValue] = []) throws {
        let statement = try prepareLocked(sql: sql, arguments: arguments)
        defer { sqlite3_finalize(statement) }
        let code = sqlite3_step(statement)
        guard code == SQLITE_DONE else {
            throw DatabaseError.databaseFailure(operation: "execute", code: code)
        }
    }

    func queryLocked(sql: String, arguments: [SQLiteValue] = []) throws -> [[String: SQLiteValue]] {
        let statement = try prepareLocked(sql: sql, arguments: arguments)
        defer { sqlite3_finalize(statement) }

        let columnCount = sqlite3_column_count(statement)
        var rows: [[String: SQLiteValue]] = []
        while true {
            let code = sqlite3_step(statement)
            if code == SQLITE_DONE { break }
            guard code == SQLITE_ROW else {
                throw DatabaseError.databaseFailure(operation: "query", code: code)
            }
            var row: [String: SQLiteValue] = [:]
            for index in 0..<columnCount {
                let name = sqlite3_column_name(statement, index).map { String(cString: $0) } ?? "column\(index)"
                row[name] = columnValue(statement: statement, index: index)
            }
            rows.append(row)
        }
        return rows
    }

    func prepareLocked(sql: String, arguments: [SQLiteValue]) throws -> OpaquePointer {
        guard let database else {
            throw DatabaseError.databaseFailure(operation: "prepare_without_database", code: SQLITE_MISUSE)
        }
        var statement: OpaquePointer?
        let prepareCode = sql.withCString { sqlPointer in
            sqlite3_prepare_v2(database, sqlPointer, -1, &statement, nil)
        }
        guard prepareCode == SQLITE_OK, let statement else {
            throw DatabaseError.databaseFailure(operation: "prepare", code: prepareCode)
        }
        do {
            for (offset, argument) in arguments.enumerated() {
                let code = try bind(argument, to: Int32(offset + 1), in: statement)
                guard code == SQLITE_OK else {
                    throw DatabaseError.databaseFailure(operation: "bind", code: code)
                }
            }
            return statement
        } catch {
            sqlite3_finalize(statement)
            throw error
        }
    }

    func bind(_ value: SQLiteValue, to index: Int32, in statement: OpaquePointer) throws -> Int32 {
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        switch value {
        case .null:
            return sqlite3_bind_null(statement, index)
        case .text(let value):
            return value.withCString { pointer in
                sqlite3_bind_text(statement, index, pointer, -1, transient)
            }
        case .integer(let value):
            return sqlite3_bind_int64(statement, index, value)
        case .real(let value):
            return sqlite3_bind_double(statement, index, value)
        case .blob(let value):
            return value.withUnsafeBytes { bytes in
                sqlite3_bind_blob(statement, index, bytes.baseAddress, Int32(value.count), transient)
            }
        }
    }

    func columnValue(statement: OpaquePointer, index: Int32) -> SQLiteValue {
        switch sqlite3_column_type(statement, index) {
        case SQLITE_INTEGER:
            return .integer(sqlite3_column_int64(statement, index))
        case SQLITE_FLOAT:
            return .real(sqlite3_column_double(statement, index))
        case SQLITE_TEXT:
            guard let pointer = sqlite3_column_text(statement, index) else { return .null }
            let byteCount = Int(sqlite3_column_bytes(statement, index))
            return .text(String(decoding: UnsafeBufferPointer(start: pointer, count: byteCount), as: UTF8.self))
        case SQLITE_BLOB:
            let byteCount = Int(sqlite3_column_bytes(statement, index))
            guard let pointer = sqlite3_column_blob(statement, index), byteCount > 0 else { return .blob(Data()) }
            return .blob(Data(bytes: pointer, count: byteCount))
        default:
            return .null
        }
    }

    func scalarTextLocked(sql: String, arguments: [SQLiteValue] = []) throws -> String? {
        guard let row = try queryLocked(sql: sql, arguments: arguments).first else { return nil }
        return row.values.first.flatMap { value in
            if case .text(let text) = value { return text }
            return nil
        }
    }

    func scalarIntegerLocked(sql: String, arguments: [SQLiteValue] = []) throws -> Int64? {
        guard let row = try queryLocked(sql: sql, arguments: arguments).first else { return nil }
        return row.values.first.flatMap { value in
            if case .integer(let integer) = value { return integer }
            if case .text(let text) = value { return Int64(text) }
            return nil
        }
    }

    func text(_ row: [String: SQLiteValue], _ key: String) -> String? {
        guard let value = row[key] else { return nil }
        if case .text(let text) = value { return text }
        return nil
    }

    func integer(_ row: [String: SQLiteValue], _ key: String) -> Int64? {
        guard let value = row[key] else { return nil }
        if case .integer(let integer) = value { return integer }
        if case .text(let text) = value { return Int64(text) }
        return nil
    }

    func real(_ row: [String: SQLiteValue], _ key: String) -> Double? {
        guard let value = row[key] else { return nil }
        if case .real(let real) = value { return real }
        if case .integer(let integer) = value { return Double(integer) }
        if case .text(let text) = value { return Double(text) }
        return nil
    }

    func bool(_ row: [String: SQLiteValue], _ key: String) -> Bool {
        (integer(row, key) ?? 0) != 0
    }

    func fetchStudentLocked(studentID: String) throws -> [String: SQLiteValue]? {
        try queryLocked(
            sql: "SELECT student_id, class_name, name, student_number, gender, id_number, primary_school_name, primary_school_class, family_address, status, created_at, updated_at FROM student WHERE student_id = ? LIMIT 1",
            arguments: [.text(studentID)]
        ).first
    }

    func fetchStudentRecordsLocked(studentNumber: String) throws -> [StoredStudentRecord] {
        try queryLocked(
            sql: "SELECT student_id, class_name, name, student_number, gender, id_number, primary_school_name, primary_school_class, family_address, status, created_at, updated_at FROM student WHERE student_number = ? AND status = 'active'",
            arguments: [.text(studentNumber)]
        ).compactMap(decodeStudent)
    }

    func fetchStudentRecordsLocked(name: String, classValue: String, useCurrentClass: Bool) throws -> [StoredStudentRecord] {
        let classColumn = useCurrentClass ? "class_name" : "primary_school_class"
        return try queryLocked(
            sql: "SELECT student_id, class_name, name, student_number, gender, id_number, primary_school_name, primary_school_class, family_address, status, created_at, updated_at FROM student WHERE name = ? COLLATE NOCASE AND \(classColumn) = ? COLLATE NOCASE AND status = 'active'",
            arguments: [.text(name), .text(classValue)]
        ).compactMap(decodeStudent)
    }

    func fetchClassLocked(classID: String) throws -> StoredClassRecord? {
        try queryLocked(
            sql: "SELECT class_id, name, school_year, grade_level, status, created_at, updated_at FROM school_class WHERE class_id = ? LIMIT 1",
            arguments: [.text(classID)]
        ).compactMap(decodeClass).first
    }

    func fetchClassByNameLocked(name: String, schoolYear: String?) throws -> StoredClassRecord? {
        try queryLocked(
            sql: "SELECT class_id, name, school_year, grade_level, status, created_at, updated_at FROM school_class WHERE name = ? COLLATE NOCASE AND school_year IS ? LIMIT 1",
            arguments: [.text(name), schoolYear.map(SQLiteValue.text) ?? .null]
        ).compactMap(decodeClass).first
    }

    func fetchAnyClassByNameLocked(name: String) throws -> StoredClassRecord? {
        try queryLocked(
            sql: "SELECT class_id, name, school_year, grade_level, status, created_at, updated_at FROM school_class WHERE name = ? COLLATE NOCASE ORDER BY school_year IS NULL, school_year DESC LIMIT 1",
            arguments: [.text(name)]
        ).compactMap(decodeClass).first
    }

    func ensureClassLocked(name: String, schoolYear: String? = nil, gradeLevel: String? = nil) throws -> SchoolClassSummary {
        let normalizedName = ValueNormalizer.optionalText(name) ?? "未命名班级"
        if let existing = try fetchClassByNameLocked(name: normalizedName, schoolYear: schoolYear) {
            return toPublicClass(existing)
        }
        let now = Self.timestamp()
        let record = StoredClassRecord(
            id: Self.opaqueIdentifier(prefix: "cls_"),
            name: normalizedName,
            schoolYear: ValueNormalizer.optionalText(schoolYear),
            gradeLevel: ValueNormalizer.optionalText(gradeLevel),
            status: "active",
            createdAt: now,
            updatedAt: now
        )
        try executeLocked(
            sql: "INSERT INTO school_class (class_id, name, school_year, grade_level, status, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?)",
            arguments: [.text(record.id), .text(record.name), optional(record.schoolYear), optional(record.gradeLevel), .text(record.status), .text(record.createdAt), .text(record.updatedAt)]
        )
        return toPublicClass(record)
    }

    func syncMembershipLocked(studentID: String, classID: String, studentStatus: String, importID: String? = nil) throws {
        let now = Self.timestamp()
        let activeMemberships = try queryLocked(
            sql: "SELECT membership_id, class_id FROM student_class_membership WHERE student_id = ? AND status = 'active'",
            arguments: [.text(studentID)]
        )
        for membership in activeMemberships {
            guard let membershipID = text(membership, "membership_id"), let existingClassID = text(membership, "class_id"), existingClassID != classID else { continue }
            try executeLocked(
                sql: "UPDATE student_class_membership SET status = 'inactive', ended_on = ?, updated_at = ? WHERE membership_id = ?",
                arguments: [.text(now), .text(now), .text(membershipID)]
            )
            try recordMembershipChangeLocked(membershipID: membershipID, studentID: studentID, classID: existingClassID, status: "inactive", operation: "end", importID: importID)
        }

        if let existing = try queryLocked(
            sql: "SELECT membership_id FROM student_class_membership WHERE student_id = ? AND class_id = ? LIMIT 1",
            arguments: [.text(studentID), .text(classID)]
        ).first, let membershipID = text(existing, "membership_id") {
            try executeLocked(
                sql: "UPDATE student_class_membership SET status = ?, ended_on = NULL, updated_at = ? WHERE membership_id = ?",
                arguments: [.text(studentStatus == "active" ? "active" : "archived"), .text(now), .text(membershipID)]
            )
            try recordMembershipChangeLocked(membershipID: membershipID, studentID: studentID, classID: classID, status: studentStatus == "active" ? "active" : "archived", operation: "update", importID: importID)
            return
        }

        let membershipID = Self.opaqueIdentifier(prefix: "mem_")
        try executeLocked(
            sql: "INSERT INTO student_class_membership (membership_id, student_id, class_id, status, started_on, ended_on, created_at, updated_at) VALUES (?, ?, ?, ?, ?, NULL, ?, ?)",
            arguments: [.text(membershipID), .text(studentID), .text(classID), .text(studentStatus == "active" ? "active" : "archived"), .text(String(now.prefix(10))), .text(now), .text(now)]
        )
        try recordMembershipChangeLocked(membershipID: membershipID, studentID: studentID, classID: classID, status: studentStatus == "active" ? "active" : "archived", operation: "insert", importID: importID)
    }

    func currentClassNameLocked(studentID: String, fallback: String?) throws -> String? {
        if let name = try scalarTextLocked(
            sql: "SELECT c.name FROM student_class_membership m JOIN school_class c ON c.class_id = m.class_id WHERE m.student_id = ? AND m.status = 'active' AND c.status = 'active' ORDER BY m.updated_at DESC LIMIT 1",
            arguments: [.text(studentID)]
        ) {
            return name
        }
        return ValueNormalizer.optionalText(fallback)
    }

    func updateMembershipStatusLocked(studentID: String, status: String, endedOn: String?) throws {
        let memberships = try queryLocked(
            sql: "SELECT membership_id, class_id FROM student_class_membership WHERE student_id = ? AND status = 'active'",
            arguments: [.text(studentID)]
        )
        try executeLocked(
            sql: "UPDATE student_class_membership SET status = ?, ended_on = ?, updated_at = ? WHERE student_id = ? AND status = 'active'",
            arguments: [.text(status), optional(endedOn), .text(Self.timestamp()), .text(studentID)]
        )
        for membership in memberships {
            if let membershipID = text(membership, "membership_id"), let classID = text(membership, "class_id") {
                try recordMembershipChangeLocked(membershipID: membershipID, studentID: studentID, classID: classID, status: status, operation: "update", importID: nil)
            }
        }
    }

    func fetchGradeHistoryLocked(studentID: String) throws -> [StoredGradeHistoryRecord] {
        try queryLocked(
            sql: """
                SELECT sc.score_id, a.assessment_id, a.title, a.subject, a.assessment_date,
                       sc.score_value, a.maximum_score, sc.score_status, sc.comment, sc.class_rank, sc.school_rank,
                       sc.class_rank_scope, sc.school_rank_scope, a.exam_id, a.kind, e.title AS exam_title
                FROM student_score sc
                JOIN assessment a ON a.assessment_id = sc.assessment_id
                LEFT JOIN exam e ON e.exam_id = a.exam_id
                WHERE sc.student_id = ? AND sc.deleted_at IS NULL AND a.status = 'active'
                ORDER BY a.assessment_date IS NULL, a.assessment_date, a.created_at
                """,
            arguments: [.text(studentID)]
        ).compactMap { row in
            guard let id = text(row, "score_id"), let assessmentID = text(row, "assessment_id"), let title = text(row, "title"), let status = text(row, "score_status") else { return nil }
            return StoredGradeHistoryRecord(id: id, assessmentID: assessmentID, title: title, subject: text(row, "subject"), assessmentDate: text(row, "assessment_date"), scoreValue: real(row, "score_value"), maximumScore: real(row, "maximum_score") ?? 100, scoreStatus: status, comment: text(row, "comment"), examID: text(row, "exam_id"), examTitle: text(row, "exam_title"), kind: text(row, "kind").flatMap(AssessmentKind.init(rawValue:)) ?? .subjectScore, classRank: integer(row, "class_rank").map(Int.init), schoolRank: integer(row, "school_rank").map(Int.init), classRankScope: text(row, "class_rank_scope").flatMap(GradeRankScope.init(rawValue:)) ?? .overall, schoolRankScope: text(row, "school_rank_scope").flatMap(GradeRankScope.init(rawValue:)) ?? .overall)
        }
    }

    func fetchAssessmentRecordsLocked(classID: String, includeArchived: Bool) throws -> [StoredAssessmentRecord] {
        let statusClause = includeArchived ? "" : " AND a.status = 'active'"
        return try queryLocked(
            sql: "SELECT a.assessment_id, a.class_id, a.title, a.subject, a.assessment_date, a.school_term, a.maximum_score, a.status, a.created_at, a.updated_at, a.exam_id, a.kind, e.title AS exam_title FROM assessment a LEFT JOIN exam e ON e.exam_id = a.exam_id WHERE a.class_id = ?\(statusClause) ORDER BY a.assessment_date IS NULL, a.assessment_date, a.created_at",
            arguments: [.text(classID)]
        ).compactMap(decodeAssessment)
    }

    func fetchAssessmentLocked(assessmentID: String) throws -> StoredAssessmentRecord? {
        try queryLocked(
            sql: "SELECT a.assessment_id, a.class_id, a.title, a.subject, a.assessment_date, a.school_term, a.maximum_score, a.status, a.created_at, a.updated_at, a.exam_id, a.kind, e.title AS exam_title FROM assessment a LEFT JOIN exam e ON e.exam_id = a.exam_id WHERE a.assessment_id = ? LIMIT 1",
            arguments: [.text(assessmentID)]
        ).compactMap(decodeAssessment).first
    }

    func fetchExamLocked(examID: String) throws -> StoredExamRecord? {
        try queryLocked(sql: "SELECT exam_id, class_id, title, exam_date, school_term, status, created_at, updated_at FROM exam WHERE exam_id = ? LIMIT 1", arguments: [.text(examID)]).compactMap { row -> StoredExamRecord? in
            guard let id = text(row, "exam_id"), let classID = text(row, "class_id"), let title = text(row, "title"), let status = text(row, "status"), let createdAt = text(row, "created_at"), let updatedAt = text(row, "updated_at") else { return nil }
            return StoredExamRecord(id: id, classID: classID, title: title, examDate: text(row, "exam_date"), schoolTerm: text(row, "school_term"), status: status, createdAt: createdAt, updatedAt: updatedAt)
        }.first
    }

    func fetchExamRecordsLocked(classID: String) throws -> [StoredExamRecord] {
        try queryLocked(sql: "SELECT exam_id, class_id, title, exam_date, school_term, status, created_at, updated_at FROM exam WHERE class_id = ? AND status = 'active' ORDER BY created_at", arguments: [.text(classID)]).compactMap { row in
            guard let id = text(row, "exam_id"), let classID = text(row, "class_id"), let title = text(row, "title"), let status = text(row, "status"), let createdAt = text(row, "created_at"), let updatedAt = text(row, "updated_at") else { return nil }
            return StoredExamRecord(id: id, classID: classID, title: title, examDate: text(row, "exam_date"), schoolTerm: text(row, "school_term"), status: status, createdAt: createdAt, updatedAt: updatedAt)
        }
    }

    func fetchScoreLocked(assessmentID: String, studentID: String) throws -> StoredScoreRecord? {
        try queryLocked(
            sql: "SELECT score_id, assessment_id, participation_id, student_id, score_value, score_status, comment, class_rank, school_rank, class_rank_scope, school_rank_scope, source_row_number, source_locations_json, created_at, updated_at, deleted_at, rank_origin FROM student_score WHERE assessment_id = ? AND student_id = ? LIMIT 1",
            arguments: [.text(assessmentID), .text(studentID)]
        ).compactMap(decodeScore).first
    }

    func fetchGradebookCellsLocked(studentID: String, assessments: [StoredAssessmentRecord]) throws -> [GradebookCell] {
        let scores = try queryLocked(
            sql: "SELECT assessment_id, score_value, score_status, comment, class_rank, school_rank, class_rank_scope, school_rank_scope, updated_at FROM student_score WHERE student_id = ? AND deleted_at IS NULL",
            arguments: [.text(studentID)]
        )
        var byAssessment: [String: GradebookCell] = [:]
        for row in scores {
            guard let assessmentID = text(row, "assessment_id") else { continue }
            byAssessment[assessmentID] = GradebookCell(assessmentID: assessmentID, scoreValue: real(row, "score_value"), scoreStatus: text(row, "score_status").flatMap(ScoreStatus.init(rawValue:)), comment: text(row, "comment"), classRank: integer(row, "class_rank").map(Int.init), schoolRank: integer(row, "school_rank").map(Int.init), classRankScope: text(row, "class_rank_scope").flatMap(GradeRankScope.init(rawValue:)) ?? .overall, schoolRankScope: text(row, "school_rank_scope").flatMap(GradeRankScope.init(rawValue:)) ?? .overall, updatedAt: text(row, "updated_at"))
        }
        return assessments.map { byAssessment[$0.id] ?? GradebookCell(assessmentID: $0.id, scoreValue: nil, scoreStatus: nil, updatedAt: nil) }
    }

    func findMatchingGradeStudentLocked(row: NormalizedGradeImportRow, classID: String) throws -> GradeStudentMatch {
        if let importedID = ValueNormalizer.optionalText(row.studentID) {
            guard let studentRow = try fetchStudentLocked(studentID: importedID), let student = decodeStudent(studentRow), student.status == "active", try studentBelongsToClassLocked(studentID: student.id, classID: classID) else { return .review }
            return .existing(student)
        }
        if let studentNumber = ValueNormalizer.optionalText(row.studentNumber) {
            let students = try fetchStudentRecordsLocked(studentNumber: studentNumber)
            guard students.count == 1, let student = students.first, try studentBelongsToClassLocked(studentID: student.id, classID: classID) else { return .review }
            return .existing(student)
        }
        // Names are retained for display and human review only. They are not
        // a safe gradebook key because classmates can share the same name.
        return .review
    }

    func gradeResolutionStudentsLocked(classID: String) throws -> [GradeStudentCandidate] {
        try queryLocked(sql: """
            SELECT s.student_id, s.student_number, s.name
            FROM student s
            JOIN student_class_membership m ON m.student_id = s.student_id AND m.class_id = ? AND m.status = 'active'
            JOIN school_class c ON c.class_id = m.class_id AND c.status = 'active'
            WHERE s.status = 'active'
            ORDER BY s.name COLLATE NOCASE, s.student_number COLLATE NOCASE, s.student_id
            """, arguments: [.text(classID)]).compactMap { row in
                guard let id = text(row, "student_id"), let name = text(row, "name") else { return nil }
                return GradeStudentCandidate(id: id, studentNumber: text(row, "student_number"), name: name)
            }
    }

    func matchingGradeStudentOrNil(row: NormalizedGradeImportRow, classID: String) throws -> StoredStudentRecord? {
        guard case .existing(let student) = try findMatchingGradeStudentLocked(row: row, classID: classID) else { return nil }
        return student
    }

    func studentBelongsToClassLocked(studentID: String, classID: String) throws -> Bool {
        (try scalarIntegerLocked(sql: "SELECT COUNT(*) FROM student_class_membership WHERE student_id = ? AND class_id = ? AND status = 'active'", arguments: [.text(studentID), .text(classID)]) ?? 0) > 0
    }

    func insertAssessmentLocked(_ record: StoredAssessmentRecord) throws {
        try executeLocked(
            sql: "INSERT INTO assessment (assessment_id, class_id, title, subject, assessment_date, school_term, maximum_score, status, created_at, updated_at, exam_id, kind) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
            arguments: [.text(record.id), .text(record.classID), .text(record.title), optional(record.subject), optional(record.assessmentDate), optional(record.schoolTerm), .real(record.maximumScore), .text(record.status), .text(record.createdAt), .text(record.updatedAt), optional(record.examID), .text(record.kind.rawValue)]
        )
    }

    func insertExamLocked(_ record: StoredExamRecord) throws {
        try executeLocked(sql: "INSERT INTO exam (exam_id, class_id, title, exam_date, school_term, status, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?)", arguments: [.text(record.id), .text(record.classID), .text(record.title), optional(record.examDate), optional(record.schoolTerm), .text(record.status), .text(record.createdAt), .text(record.updatedAt)])
    }

    func updateExamLocked(_ record: StoredExamRecord) throws {
        try executeLocked(sql: "UPDATE exam SET title = ?, exam_date = ?, school_term = ?, status = ?, updated_at = ? WHERE exam_id = ?", arguments: [.text(record.title), optional(record.examDate), optional(record.schoolTerm), .text(record.status), .text(record.updatedAt), .text(record.id)])
    }

    func updateAssessmentLocked(_ record: StoredAssessmentRecord) throws {
        try executeLocked(
            sql: "UPDATE assessment SET title = ?, subject = ?, assessment_date = ?, school_term = ?, maximum_score = ?, status = ?, updated_at = ?, exam_id = ?, kind = ? WHERE assessment_id = ?",
            arguments: [.text(record.title), optional(record.subject), optional(record.assessmentDate), optional(record.schoolTerm), .real(record.maximumScore), .text(record.status), .text(record.updatedAt), optional(record.examID), .text(record.kind.rawValue), .text(record.id)]
        )
    }

    func insertScoreLocked(_ record: StoredScoreRecord) throws {
        let record = try scoreWithParticipationLocked(record)
        try executeLocked(
            sql: "INSERT INTO student_score (score_id, assessment_id, participation_id, student_id, score_value, score_status, comment, class_rank, school_rank, class_rank_scope, school_rank_scope, source_row_number, created_at, updated_at, source_locations_json, deleted_at, rank_origin) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
            arguments: [.text(record.id), .text(record.assessmentID), optional(record.participationID), .text(record.studentID), record.scoreValue.map(SQLiteValue.real) ?? .null, .text(record.scoreStatus), optional(record.comment), optional(record.classRank), optional(record.schoolRank), .text(record.classRankScope.rawValue), .text(record.schoolRankScope.rawValue), optional(record.sourceRowNumber), .text(record.createdAt), .text(record.updatedAt), optional(try encode(record.sourceLocations)), optional(record.deletedAt), .text(record.rankOrigin)]
        )
        try refreshAttendanceLocked(participationID: record.participationID)
    }

    func updateScoreLocked(_ record: StoredScoreRecord) throws {
        let record = try scoreWithParticipationLocked(record)
        try executeLocked(
            sql: "UPDATE student_score SET participation_id = ?, score_value = ?, score_status = ?, comment = ?, class_rank = ?, school_rank = ?, class_rank_scope = ?, school_rank_scope = ?, source_row_number = ?, updated_at = ?, source_locations_json = ?, deleted_at = ?, rank_origin = ? WHERE score_id = ?",
            arguments: [optional(record.participationID), record.scoreValue.map(SQLiteValue.real) ?? .null, .text(record.scoreStatus), optional(record.comment), optional(record.classRank), optional(record.schoolRank), .text(record.classRankScope.rawValue), .text(record.schoolRankScope.rawValue), optional(record.sourceRowNumber), .text(record.updatedAt), optional(try encode(record.sourceLocations)), optional(record.deletedAt), .text(record.rankOrigin), .text(record.id)]
        )
        try refreshAttendanceLocked(participationID: record.participationID)
    }

    /// v8: every score written against an exam-backed assessment must carry a
    /// participation row. The exam itself is frozen into `class_id_at_exam`, so
    /// later class moves cannot rewrite history.
    func scoreWithParticipationLocked(_ record: StoredScoreRecord) throws -> StoredScoreRecord {
        if record.participationID != nil { return record }
        guard let assessment = try fetchAssessmentLocked(assessmentID: record.assessmentID),
              let examID = assessment.examID else { return record }
        let participationID = try ensureParticipationLocked(
            examID: examID,
            studentID: record.studentID,
            classID: assessment.classID,
            now: record.updatedAt
        )
        return StoredScoreRecord(
            id: record.id, assessmentID: record.assessmentID, studentID: record.studentID,
            scoreValue: record.scoreValue, scoreStatus: record.scoreStatus, comment: record.comment,
            sourceRowNumber: record.sourceRowNumber, createdAt: record.createdAt, updatedAt: record.updatedAt,
            sourceLocations: record.sourceLocations, classRank: record.classRank, schoolRank: record.schoolRank,
            classRankScope: record.classRankScope, schoolRankScope: record.schoolRankScope,
            deletedAt: record.deletedAt, participationID: participationID, rankOrigin: record.rankOrigin
        )
    }

    func ensureParticipationLocked(examID: String, studentID: String, classID: String?, now: String) throws -> String {
        if let row = try queryLocked(
            sql: "SELECT participation_id FROM exam_participation WHERE exam_id = ? AND student_id = ?",
            arguments: [.text(examID), .text(studentID)]
        ).first, let existing = text(row, "participation_id") {
            return existing
        }
        let participationID = Self.opaqueIdentifier(prefix: "par_")
        try executeLocked(
            sql: "INSERT INTO exam_participation (participation_id, exam_id, student_id, class_id_at_exam, attendance, created_at, updated_at) VALUES (?, ?, ?, ?, 'full', ?, ?)",
            arguments: [.text(participationID), .text(examID), .text(studentID), optional(classID), .text(now), .text(now)]
        )
        return participationID
    }

    /// `attendance` is derived from the per-subject states: exempt, unscanned and
    /// excluded are *not* absences, so only `absent` moves a student off `full`.
    func refreshAttendanceLocked(participationID: String?) throws {
        guard let participationID else { return }
        let rows = try queryLocked(
            sql: """
                SELECT COUNT(*) AS total,
                       SUM(CASE WHEN sc.score_status = 'absent' THEN 1 ELSE 0 END) AS absent_count,
                       SUM(CASE WHEN sc.score_status = 'scored' THEN 1 ELSE 0 END) AS scored_count
                FROM student_score sc
                JOIN assessment a ON a.assessment_id = sc.assessment_id
                JOIN exam_participation p ON p.exam_id = a.exam_id AND p.student_id = sc.student_id
                WHERE p.participation_id = ? AND sc.deleted_at IS NULL AND a.status = 'active'
                """,
            arguments: [.text(participationID)]
        )
        guard let row = rows.first else { return }
        let total = integer(row, "total").map(Int.init) ?? 0
        let absent = integer(row, "absent_count").map(Int.init) ?? 0
        guard total > 0 else { return }
        let attendance: String
        if absent == 0 {
            attendance = "full"
        } else if absent >= total {
            attendance = "none"
        } else {
            attendance = "partial"
        }
        try executeLocked(
            sql: "UPDATE exam_participation SET attendance = ?, updated_at = ? WHERE participation_id = ?",
            arguments: [.text(attendance), .text(Self.timestamp()), .text(participationID)]
        )
    }

    func decodeClass(_ row: [String: SQLiteValue]) -> StoredClassRecord? {
        guard let id = text(row, "class_id"), let name = text(row, "name"), let status = text(row, "status"), let createdAt = text(row, "created_at"), let updatedAt = text(row, "updated_at") else { return nil }
        return StoredClassRecord(id: id, name: name, schoolYear: text(row, "school_year"), gradeLevel: text(row, "grade_level"), status: status, createdAt: createdAt, updatedAt: updatedAt)
    }

    func decodeAssessment(_ row: [String: SQLiteValue]) -> StoredAssessmentRecord? {
        guard let id = text(row, "assessment_id"), let classID = text(row, "class_id"), let title = text(row, "title"), let status = text(row, "status"), let createdAt = text(row, "created_at"), let updatedAt = text(row, "updated_at") else { return nil }
        return StoredAssessmentRecord(id: id, classID: classID, title: title, subject: text(row, "subject"), assessmentDate: text(row, "assessment_date"), schoolTerm: text(row, "school_term"), maximumScore: real(row, "maximum_score") ?? 100, status: status, createdAt: createdAt, updatedAt: updatedAt, examID: text(row, "exam_id"), examTitle: text(row, "exam_title"), kind: text(row, "kind").flatMap(AssessmentKind.init(rawValue:)) ?? .subjectScore)
    }

    func recordExamChangeLocked(before: StoredExamRecord?, after: StoredExamRecord?, operation: String, importID: String?) throws {
        try insertChangeEventLocked(entityType: "exam", entityID: after?.id ?? before?.id ?? "unknown", operation: operation, beforeJSON: try encode(before), afterJSON: try encode(after), importID: importID)
    }

    func decodeScore(_ row: [String: SQLiteValue]) -> StoredScoreRecord? {
        guard let id = text(row, "score_id"), let assessmentID = text(row, "assessment_id"), let studentID = text(row, "student_id"), let status = text(row, "score_status"), let createdAt = text(row, "created_at"), let updatedAt = text(row, "updated_at") else { return nil }
        let locations = text(row, "source_locations_json").flatMap { try? JSONDecoder().decode([SourceLocation].self, from: Data($0.utf8)) } ?? []
        return StoredScoreRecord(id: id, assessmentID: assessmentID, studentID: studentID, scoreValue: real(row, "score_value"), scoreStatus: status, comment: text(row, "comment"), sourceRowNumber: integer(row, "source_row_number").map(Int.init), createdAt: createdAt, updatedAt: updatedAt, sourceLocations: locations, classRank: integer(row, "class_rank").map(Int.init), schoolRank: integer(row, "school_rank").map(Int.init), classRankScope: text(row, "class_rank_scope").flatMap(GradeRankScope.init(rawValue:)) ?? .overall, schoolRankScope: text(row, "school_rank_scope").flatMap(GradeRankScope.init(rawValue:)) ?? .overall, deletedAt: text(row, "deleted_at"), participationID: text(row, "participation_id"), rankOrigin: text(row, "rank_origin") ?? "imported")
    }

    func toPublicClass(_ record: StoredClassRecord) -> SchoolClassSummary {
        SchoolClassSummary(id: record.id, name: record.name, schoolYear: record.schoolYear, gradeLevel: record.gradeLevel, status: record.status)
    }

    func toPublicAssessment(_ record: StoredAssessmentRecord) -> AssessmentSummary {
        AssessmentSummary(id: record.id, classID: record.classID, title: record.title, subject: record.subject, assessmentDate: record.assessmentDate, schoolTerm: record.schoolTerm, maximumScore: record.maximumScore, status: record.status, examID: record.examID, examTitle: record.examTitle, kind: record.kind, updatedAt: record.updatedAt)
    }

    func toPublicGradeHistory(_ record: StoredGradeHistoryRecord) -> StudentGradeHistoryItem {
        StudentGradeHistoryItem(id: record.id, assessmentID: record.assessmentID, title: record.title, subject: record.subject, assessmentDate: record.assessmentDate, scoreValue: record.scoreValue, maximumScore: record.maximumScore, scoreStatus: ScoreStatus(rawValue: record.scoreStatus) ?? .scored, comment: record.comment, examID: record.examID, examTitle: record.examTitle, kind: record.kind, classRank: record.classRank, schoolRank: record.schoolRank, classRankScope: record.classRankScope, schoolRankScope: record.schoolRankScope)
    }

    func decodeStudent(_ row: [String: SQLiteValue]) -> StoredStudentRecord? {
        guard let id = text(row, "student_id"), let name = text(row, "name"),
              let status = text(row, "status"), let createdAt = text(row, "created_at"),
              let updatedAt = text(row, "updated_at") else { return nil }
        return StoredStudentRecord(
            id: id,
            className: text(row, "class_name"),
            name: name,
            studentNumber: text(row, "student_number"),
            gender: text(row, "gender"),
            idNumber: text(row, "id_number"),
            primarySchoolName: text(row, "primary_school_name"),
            primarySchoolClass: text(row, "primary_school_class"),
            familyAddress: text(row, "family_address"),
            status: status,
            createdAt: createdAt,
            updatedAt: updatedAt
        )
    }

    func fetchContactsLocked(studentID: String, includeArchived: Bool = false) throws -> [StoredContactRecord] {
        let statusClause = includeArchived ? "" : " AND status = 'active'"
        return try queryLocked(
            sql: "SELECT parent_id, student_id, parent_name, relation, phone, contact_role, contact_order, source_column, is_primary, status, created_at, updated_at FROM parent_contact WHERE student_id = ?\(statusClause) ORDER BY is_primary DESC, CASE WHEN contact_order IS NULL THEN 999999 ELSE contact_order END, created_at",
            arguments: [.text(studentID)]
        ).compactMap(decodeContact)
    }

    func fetchContactLocked(contactID: String, includeArchived: Bool) throws -> StoredContactRecord? {
        let suffix = includeArchived ? "" : " AND status = 'active'"
        return try queryLocked(
            sql: "SELECT parent_id, student_id, parent_name, relation, phone, contact_role, contact_order, source_column, is_primary, status, created_at, updated_at FROM parent_contact WHERE parent_id = ?\(suffix) LIMIT 1",
            arguments: [.text(contactID)]
        ).compactMap(decodeContact).first
    }

    func matchImportedContactLocked(studentID: String, candidate: ImportedContactCandidate) throws -> ContactMatch {
        if let parentID = ValueNormalizer.optionalText(candidate.parentID),
           let safeParentID = safeImportedParentID(parentID),
           let contact = try fetchContactLocked(contactID: safeParentID, includeArchived: true) {
            guard contact.status == "active", contact.studentID == studentID else { return .review }
            return .existing(contact)
        }

        let phoneMatches = try queryLocked(
            sql: "SELECT parent_id, student_id, parent_name, relation, phone, contact_role, contact_order, source_column, is_primary, status, created_at, updated_at FROM parent_contact WHERE student_id = ? AND phone = ? AND status = 'active'",
            arguments: [.text(studentID), .text(candidate.phone)]
        ).compactMap(decodeContact)
        if phoneMatches.count > 1 { return .review }
        if let contact = phoneMatches.first {
            return .existing(contact)
        }

        if let sourceColumn = candidate.sourceColumn, let order = candidate.contactOrder {
            let sourceMatches = try queryLocked(
                sql: "SELECT parent_id, student_id, parent_name, relation, phone, contact_role, contact_order, source_column, is_primary, status, created_at, updated_at FROM parent_contact WHERE student_id = ? AND source_column = ? AND contact_order = ? AND status = 'active'",
                arguments: [.text(studentID), .text(sourceColumn), .integer(Int64(order))]
            ).compactMap(decodeContact)
            if sourceMatches.count > 1 { return .review }
            if let contact = sourceMatches.first {
                return .existing(contact)
            }
        }
        return .none
    }

    func decodeContact(_ row: [String: SQLiteValue]) -> StoredContactRecord? {
        guard let id = text(row, "parent_id"), let studentID = text(row, "student_id"),
              let role = text(row, "contact_role"), let status = text(row, "status"),
              let createdAt = text(row, "created_at"), let updatedAt = text(row, "updated_at") else { return nil }
        return StoredContactRecord(
            id: id,
            studentID: studentID,
            name: text(row, "parent_name"),
            relation: text(row, "relation"),
            phone: text(row, "phone"),
            contactRole: role,
            contactOrder: integer(row, "contact_order").map(Int.init),
            sourceColumn: text(row, "source_column"),
            isPrimary: bool(row, "is_primary"),
            status: status,
            createdAt: createdAt,
            updatedAt: updatedAt
        )
    }

    func findMatchingStudentLocked(candidate: ImportedStudentCandidate) throws -> StudentMatch {
        var canCreateUsingStudentNumber = false
        if let studentNumber = candidate.studentNumber {
            let matches = try fetchStudentRecordsLocked(studentNumber: studentNumber)
            if matches.count > 1 { return .review }
            if let existing = matches.first {
                guard ValueNormalizer.normalizedMatchValue(existing.name) == ValueNormalizer.normalizedMatchValue(candidate.name) else {
                    return .review
                }
                return .existing(existing)
            }
            canCreateUsingStudentNumber = true
        }

        let importedID = ValueNormalizer.optionalText(candidate.studentID)
        let safeImportedID = importedID.flatMap(safeImportedStudentID)
        if let importedID, let importedRow = try fetchStudentLocked(studentID: importedID),
           let existing = decodeStudent(importedRow) {
            return existing.status == "active" ? .existing(existing) : .review
        }

        if canCreateUsingStudentNumber {
            return .new(forcedID: safeImportedID)
        }

        if let safeImportedID {
            return .new(forcedID: safeImportedID)
        }

        if let classValue = candidate.className ?? candidate.primarySchoolClass {
            let useCurrentClass = candidate.className != nil
            let matches = try fetchStudentRecordsLocked(name: candidate.name, classValue: classValue, useCurrentClass: useCurrentClass)
            if matches.count > 1 { return .review }
            if let existing = matches.first { return .existing(existing) }
            return .new(forcedID: safeImportedStudentID(candidate.studentID))
        }

        return .review
    }

    func safeImportedStudentID(_ value: String?) -> String? {
        guard let value = ValueNormalizer.optionalText(value), value.hasPrefix("stu_"), value.count > 4, value.count <= 128 else { return nil }
        guard value.unicodeScalars.allSatisfy({ scalar in
            scalar == "_" || scalar == "-" || (scalar.value >= 48 && scalar.value <= 57) || (scalar.value >= 65 && scalar.value <= 90) || (scalar.value >= 97 && scalar.value <= 122)
        }) else { return nil }
        return value
    }

    func makeNewStudentRecord(candidate: ImportedStudentCandidate, forcedID: String?) throws -> StoredStudentRecord {
        let id = forcedID ?? Self.opaqueIdentifier(prefix: "stu_")
        if id.isEmpty { throw DatabaseError.invalidImportedIdentifier }
        let now = Self.timestamp()
        return StoredStudentRecord(
            id: id,
            className: candidate.className,
            name: candidate.name,
            studentNumber: candidate.studentNumber,
            gender: candidate.gender,
            idNumber: candidate.idNumber,
            primarySchoolName: candidate.primarySchoolName,
            primarySchoolClass: candidate.primarySchoolClass,
            familyAddress: candidate.familyAddress,
            status: "active",
            createdAt: now,
            updatedAt: now
        )
    }

    func merge(existing: StoredStudentRecord, candidate: ImportedStudentCandidate) -> StoredStudentRecord {
        StoredStudentRecord(
            id: existing.id,
            className: candidate.className ?? existing.className,
            name: candidate.name,
            studentNumber: candidate.studentNumber ?? existing.studentNumber,
            gender: candidate.gender ?? existing.gender,
            idNumber: candidate.idNumber ?? existing.idNumber,
            primarySchoolName: candidate.primarySchoolName ?? existing.primarySchoolName,
            primarySchoolClass: candidate.primarySchoolClass ?? existing.primarySchoolClass,
            familyAddress: candidate.familyAddress ?? existing.familyAddress,
            status: existing.status,
            createdAt: existing.createdAt,
            updatedAt: Self.timestamp()
        )
    }

    func insertStudentLocked(_ record: StoredStudentRecord) throws {
        try executeLocked(
            sql: "INSERT INTO student (student_id, class_name, name, student_number, gender, id_number, primary_school_name, primary_school_class, family_address, status, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
            arguments: [
                .text(record.id), optional(record.className), .text(record.name), optional(record.studentNumber),
                optional(record.gender), optional(record.idNumber), optional(record.primarySchoolName),
                optional(record.primarySchoolClass), optional(record.familyAddress), .text(record.status),
                .text(record.createdAt), .text(record.updatedAt)
            ]
        )
    }

    func updateStudentLocked(_ record: StoredStudentRecord) throws {
        try executeLocked(
            sql: "UPDATE student SET class_name = ?, name = ?, student_number = ?, gender = ?, id_number = ?, primary_school_name = ?, primary_school_class = ?, family_address = ?, status = ?, updated_at = ? WHERE student_id = ?",
            arguments: [
                optional(record.className), .text(record.name), optional(record.studentNumber), optional(record.gender),
                optional(record.idNumber), optional(record.primarySchoolName), optional(record.primarySchoolClass),
                optional(record.familyAddress), .text(record.status), .text(record.updatedAt), .text(record.id)
            ]
        )
    }

    func insertContactLocked(_ record: StoredContactRecord) throws {
        try executeLocked(
            sql: "INSERT INTO parent_contact (parent_id, student_id, parent_name, relation, phone, contact_role, contact_order, source_column, is_primary, status, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
            arguments: [
                .text(record.id), .text(record.studentID), optional(record.name), optional(record.relation), optional(record.phone),
                .text(record.contactRole), optional(record.contactOrder), optional(record.sourceColumn),
                .integer(record.isPrimary ? 1 : 0), .text(record.status), .text(record.createdAt), .text(record.updatedAt)
            ]
        )
    }

    func updateContactLocked(_ record: StoredContactRecord) throws {
        try executeLocked(
            sql: "UPDATE parent_contact SET parent_name = ?, relation = ?, phone = ?, contact_role = ?, contact_order = ?, source_column = ?, is_primary = ?, status = ?, updated_at = ? WHERE parent_id = ?",
            arguments: [
                optional(record.name), optional(record.relation), optional(record.phone), .text(record.contactRole),
                optional(record.contactOrder), optional(record.sourceColumn), .integer(record.isPrimary ? 1 : 0),
                .text(record.status), .text(record.updatedAt), .text(record.id)
            ]
        )
    }

    func importContactsLocked(_ candidates: [ImportedContactCandidate], studentID: String, importID: String) throws {
        for candidate in candidates {
            switch try matchImportedContactLocked(studentID: studentID, candidate: candidate) {
            case .review:
                throw DatabaseError.databaseFailure(operation: "ambiguous_contact_match", code: SQLITE_CONSTRAINT)
            case .existing(let existing):
                let updated = StoredContactRecord(
                    id: existing.id,
                    studentID: existing.studentID,
                    name: candidate.name ?? existing.name,
                    relation: candidate.relation ?? existing.relation,
                    phone: candidate.phone,
                    contactRole: ValueNormalizer.optionalText(candidate.contactRole) ?? existing.contactRole,
                    contactOrder: candidate.contactOrder ?? existing.contactOrder,
                    sourceColumn: candidate.sourceColumn ?? existing.sourceColumn,
                    isPrimary: candidate.isPrimary ?? existing.isPrimary,
                    status: existing.status,
                    createdAt: existing.createdAt,
                    updatedAt: Self.timestamp()
                )
                try updateContactLocked(updated)
                try recordContactChangeLocked(before: existing, after: updated, operation: "update", importID: importID)
            case .none:
                let now = Self.timestamp()
                let record = StoredContactRecord(
                    id: ValueNormalizer.optionalText(candidate.parentID).flatMap(safeImportedParentID) ?? Self.opaqueIdentifier(prefix: "par_"),
                    studentID: studentID,
                    name: candidate.name,
                    relation: candidate.relation,
                    phone: candidate.phone,
                    contactRole: ValueNormalizer.optionalText(candidate.contactRole) ?? ContactRole.unknown.rawValue,
                    contactOrder: candidate.contactOrder,
                    sourceColumn: candidate.sourceColumn,
                    isPrimary: candidate.isPrimary ?? false,
                    status: "active",
                    createdAt: now,
                    updatedAt: now
                )
                try insertContactLocked(record)
                try recordContactChangeLocked(before: nil, after: record, operation: "insert", importID: importID)
            }
        }
    }

    func safeImportedParentID(_ value: String) -> String? {
        guard value.hasPrefix("par_"), value.count > 4, value.count <= 128 else { return nil }
        guard value.unicodeScalars.allSatisfy({ scalar in
            scalar == "_" || scalar == "-" || (scalar.value >= 48 && scalar.value <= 57) || (scalar.value >= 65 && scalar.value <= 90) || (scalar.value >= 97 && scalar.value <= 122)
        }) else { return nil }
        return value
    }

    func preflightContactIssuesLocked(
        _ candidates: [ImportedContactCandidate],
        rowNumber: Int,
        existingStudentID: String?
    ) throws -> [ImportIssue] {
        var issues: [ImportIssue] = []
        for candidate in candidates {
            guard let parentID = ValueNormalizer.optionalText(candidate.parentID),
                  let safeParentID = safeImportedParentID(parentID),
                  let existing = try fetchContactLocked(contactID: safeParentID, includeArchived: true) else {
                if let existingStudentID {
                    switch try matchImportedContactLocked(studentID: existingStudentID, candidate: candidate) {
                    case .review:
                        issues.append(ImportIssue(
                            rowNumber: rowNumber,
                            code: "contact_match_review",
                            message: "现有联系人记录使这一联系人无法唯一匹配，需要人工复核。"
                        ))
                    case .none, .existing:
                        break
                    }
                }
                continue
            }
            guard existing.status == "active", existingStudentID == existing.studentID else {
                issues.append(ImportIssue(
                    rowNumber: rowNumber,
                    code: "contact_id_conflict",
                    message: "导入的联系人 ID 已属于其他联系人或已归档联系人。"
                ))
                continue
            }
        }
        return issues
    }

    func normalizedDraft(_ draft: ParentContactDraft) throws -> NormalizedDraft {
        let phone: String?
        if let rawPhone = ValueNormalizer.optionalText(draft.phone) {
            guard let normalized = try? PhoneNumberNormalizer.normalize(rawPhone) else {
                throw DatabaseError.invalidPhone
            }
            phone = normalized
        } else {
            phone = nil
        }
        return NormalizedDraft(
            name: ValueNormalizer.optionalText(draft.name),
            relation: ValueNormalizer.optionalText(draft.relation),
            phone: phone,
            contactRole: ValueNormalizer.optionalText(draft.contactRole) ?? ContactRole.unknown.rawValue,
            isPrimary: draft.isPrimary
        )
    }

    func optional(_ value: String?) -> SQLiteValue { value.map(SQLiteValue.text) ?? .null }
    func optional(_ value: Int?) -> SQLiteValue { value.map { .integer(Int64($0)) } ?? .null }

    func recordStudentChangeLocked(before: StoredStudentRecord?, after: StoredStudentRecord?, operation: String, importID: String?) throws {
        try insertChangeEventLocked(
            entityType: "student",
            entityID: after?.id ?? before?.id ?? "unknown",
            operation: operation,
            beforeJSON: try encode(before),
            afterJSON: try encode(after),
            importID: importID
        )
    }

    func recordContactChangeLocked(before: StoredContactRecord?, after: StoredContactRecord?, operation: String, importID: String?) throws {
        try insertChangeEventLocked(
            entityType: "parent_contact",
            entityID: after?.id ?? before?.id ?? "unknown",
            operation: operation,
            beforeJSON: try encode(before),
            afterJSON: try encode(after),
            importID: importID
        )
    }

    func recordAssessmentChangeLocked(before: StoredAssessmentRecord?, after: StoredAssessmentRecord?, operation: String, importID: String?) throws {
        try insertChangeEventLocked(
            entityType: "assessment",
            entityID: after?.id ?? before?.id ?? "unknown",
            operation: operation,
            beforeJSON: try encode(before),
            afterJSON: try encode(after),
            importID: importID
        )
    }

    func recordScoreChangeLocked(before: StoredScoreRecord?, after: StoredScoreRecord?, operation: String, importID: String?) throws {
        try insertChangeEventLocked(
            entityType: "student_score",
            entityID: after?.id ?? before?.id ?? "unknown",
            operation: operation,
            beforeJSON: try encode(before),
            afterJSON: try encode(after),
            importID: importID,
            sourceLocationsJSON: try encode(after?.sourceLocations ?? before?.sourceLocations ?? [])
        )
    }

    func recordMembershipChangeLocked(membershipID: String, studentID: String, classID: String, status: String, operation: String, importID: String?) throws {
        let payload = ["membership_id": membershipID, "student_id": studentID, "class_id": classID, "status": status]
        let payloadData = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        let json = String(data: payloadData, encoding: .utf8)
        try insertChangeEventLocked(entityType: "class_membership", entityID: membershipID, operation: operation, beforeJSON: nil, afterJSON: json, importID: importID)
    }

    func insertImportBatchLocked(importID: String, sourceFilename: String?, sourceHash: String, insertedCount: Int, updatedCount: Int, rejectedCount: Int, importKind: String = "student_roster", classID: String? = nil, assessmentID: String? = nil) throws {
        try executeLocked(
            sql: "INSERT INTO import_batch (import_id, source_filename, source_hash, imported_at, inserted_count, updated_count, rejected_count, import_kind, class_id, assessment_id) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
            arguments: [
                .text(importID), optional(sourceFilename), .text(sourceHash), .text(Self.timestamp()),
                .integer(Int64(insertedCount)), .integer(Int64(updatedCount)), .integer(Int64(rejectedCount)), .text(importKind), optional(classID), optional(assessmentID)
            ]
        )
    }

    func insertImportBatchAssessmentLocked(importID: String, assessmentID: String, scoreDefinitionID: String) throws {
        try executeLocked(sql: "INSERT INTO import_batch_assessment (import_id, assessment_id, score_definition_id) VALUES (?, ?, ?)", arguments: [.text(importID), .text(assessmentID), .text(scoreDefinitionID)])
    }

    func insertImportIssueLocked(importID: String?, severity: String, code: String, message: String, rowNumber: Int?, entityID: String?, examID: String? = nil, assessmentID: String? = nil) throws {
        try executeLocked(
            sql: "INSERT INTO import_issue (issue_id, import_id, exam_id, assessment_id, entity_id, row_number, severity, code, message, created_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
            arguments: [
                .text(Self.opaqueIdentifier(prefix: "iss_")), optional(importID), optional(examID), optional(assessmentID),
                optional(entityID), optional(rowNumber), .text(severity), .text(code), .text(message), .text(Self.timestamp())
            ]
        )
    }

    func insertChangeEventLocked(entityType: String, entityID: String, operation: String, beforeJSON: String?, afterJSON: String?, importID: String?, sourceLocationsJSON: String? = nil) throws {
        try executeLocked(
            sql: "INSERT INTO change_event (event_id, entity_type, entity_id, operation, before_json, after_json, import_id, created_at, source_locations_json) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)",
            arguments: [
                .text(Self.opaqueIdentifier(prefix: "evt_")), .text(entityType), .text(entityID), .text(operation),
                optional(beforeJSON), optional(afterJSON), optional(importID), .text(Self.timestamp()), optional(sourceLocationsJSON)
            ]
        )
    }

    func encode<T: Encodable>(_ value: T?) throws -> String? {
        guard let value else { return nil }
        let data = try JSONEncoder().encode(value)
        return String(data: data, encoding: .utf8)
    }

    func toPublicContact(_ record: StoredContactRecord) -> ParentContact {
        ParentContact(
            id: record.id,
            name: record.name,
            relation: record.relation,
            phone: record.phone,
            contactRole: record.contactRole,
            contactOrder: record.contactOrder,
            sourceColumn: record.sourceColumn,
            isPrimary: record.isPrimary
        )
    }

    static func opaqueIdentifier(prefix: String) -> String {
        "\(prefix)\(UUID().uuidString.lowercased())"
    }

    static func timestamp() -> String {
        ISO8601DateFormatter().string(from: Date())
    }

    static func escapeLike(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "%", with: "\\%")
            .replacingOccurrences(of: "_", with: "\\_")
    }
}
