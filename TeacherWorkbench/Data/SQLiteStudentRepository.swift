import Foundation

public final class SQLiteStudentRepository: StudentRepository, GradeRepository, DataExportSource, @unchecked Sendable {
    let database: EncryptedDatabaseService
    let importService: ImportService
    let gradeImportService: GradeImportService
    let rawWorkbookDecoder: RawWorkbookDecoder
    let gradePipeline: GradeImportPipeline

    public init(
        databaseURL: URL? = nil,
        keyStore: DatabaseKeyStore = KeychainDatabaseKeyStore(),
        importService: ImportService = ImportService(),
        gradeImportService: GradeImportService = GradeImportService(),
        rawWorkbookDecoder: RawWorkbookDecoder = RawWorkbookDecoder(),
        gradePipeline: GradeImportPipeline = GradeImportPipeline(),
        logger: SafeLogger = .shared
    ) throws {
        self.database = try EncryptedDatabaseService(
            databaseURL: databaseURL,
            keyStore: keyStore,
            logger: logger
        )
        self.importService = importService
        self.gradeImportService = gradeImportService
        self.rawWorkbookDecoder = rawWorkbookDecoder
        self.gradePipeline = gradePipeline
    }

    public func listStudents(search: String?, className: String?) throws -> [StudentSummary] {
        try database.listStudents(search: search, className: className)
    }

    public func availableClassNames() throws -> [String] {
        try database.availableClassNames()
    }

    public func getStudentDetails(studentID: String) throws -> StudentDetails {
        try database.getStudentDetails(studentID: studentID)
    }

    public func studentDetailsForExport(filters: ExportFilters) throws -> [StudentDetails] {
        try database.studentDetailsForExport(filters: filters)
    }

    public var dataPortabilityService: DataPortabilityService {
        DataPortabilityService(database: database, exportSource: self)
    }

    public func addStudent(draft: StudentDraft) throws -> StudentSummary {
        try database.addStudent(draft: draft)
    }

    public func archiveStudent(studentID: String) throws {
        try database.archiveStudent(studentID: studentID)
    }

    public func previewImport(_ url: URL, strictMatching: Bool = false) throws -> ImportPreview {
        let document = try importService.load(url: url)
        return try preflight(importService.buildPreview(from: document, strictMatching: strictMatching))
    }

    public func rebuildImportPreview(
        _ preview: ImportPreview,
        mapping: ImportMapping,
        strictMatching: Bool
    ) throws -> ImportPreview {
        try preflight(importService.buildPreview(
            from: preview.document,
            mapping: mapping,
            strictMatching: strictMatching
        ))
    }

    private func preflight(_ preview: ImportPreview) throws -> ImportPreview {
        preview.addingIssues(try database.preflightImport(preview.acceptedRows))
    }

    public func commitImport(_ preview: ImportPreview) throws -> ImportResult {
        guard preview.canCommit else { throw ImportError.cannotCommitPreview }
        return try database.applyImport(
            DatabaseImportRequest(
                sourceFilename: preview.document.sourceFilename,
                sourceHash: preview.document.sourceHash,
                rows: preview.acceptedRows,
                rejectedRowCount: preview.rejectedRowCount,
                schoolYear: preview.document.schoolYear
            )
        )
    }

    /// Convenience API for non-UI callers. The UI uses previewImport and
    /// commitImport separately so the user must explicitly confirm the write.
    public func importFile(_ url: URL) throws -> ImportResult {
        try commitImport(previewImport(url, strictMatching: false))
    }

    public func addParentContact(studentID: String, draft: ParentContactDraft) throws -> ParentContact {
        try database.addParentContact(studentID: studentID, draft: draft)
    }

    public func updateParentContact(contactID: String, draft: ParentContactDraft) throws -> ParentContact {
        try database.updateParentContact(contactID: contactID, draft: draft)
    }

    public func archiveParentContact(contactID: String) throws {
        try database.archiveParentContact(contactID: contactID)
    }

    public func listClasses() throws -> [SchoolClassSummary] {
        try database.listClasses()
    }

    public func listAssessments(classID: String) throws -> [AssessmentSummary] {
        try database.listAssessments(classID: classID)
    }

    public func archivedAssessments(classID: String) throws -> [AssessmentSummary] {
        try database.archivedAssessments(classID: classID)
    }

    public func listExams(classID: String) throws -> [ExamSummary] {
        try database.listExams(classID: classID)
    }

    public func deleteExamIfEmpty(examID: String) throws {
        try database.deleteExamIfEmpty(examID: examID)
    }

    public func gradeResolutionStudents(classID: String) throws -> [GradeStudentCandidate] {
        try database.gradeResolutionStudents(classID: classID)
    }

    public func studentGradeHistory(studentID: String) throws -> [StudentGradeHistoryItem] {
        try database.studentGradeHistory(studentID: studentID)
    }

    public func classGradebook(classID: String) throws -> ClassGradebook {
        try database.classGradebook(classID: classID)
    }

    public func saveGradeScore(_ edit: GradeScoreEdit) throws {
        try database.saveGradeScore(edit)
    }

    public func deleteGradeScore(assessmentID: String, studentID: String, expectedUpdatedAt: String?) throws {
        try database.deleteGradeScore(assessmentID: assessmentID, studentID: studentID, expectedUpdatedAt: expectedUpdatedAt)
    }

    public func setAssessmentArchived(_ assessmentID: String, isArchived: Bool, expectedUpdatedAt: String?) throws {
        try database.setAssessmentArchived(assessmentID, isArchived: isArchived, expectedUpdatedAt: expectedUpdatedAt)
    }

    @discardableResult
    public func permanentlyDeleteArchivedAssessment(_ assessmentID: String, expectedUpdatedAt: String?) throws -> Int {
        try database.permanentlyDeleteArchivedAssessment(assessmentID, expectedUpdatedAt: expectedUpdatedAt)
    }

    public func previewGradeImport(
        _ url: URL,
        classID: String,
        assessmentID: String?,
        assessmentTitle: String,
        assessmentDate: String?,
        maximumScore: Double,
        mode: GradeImportMode,
        strictMatching: Bool
    ) throws -> GradeImportPreview {
        let document = try gradeImportService.load(url: url)
        let className = try database.listClasses().first(where: { $0.id == classID })?.name
        let preview = gradeImportService.buildPreview(
            from: document,
            classID: classID,
            className: className,
            assessmentID: assessmentID,
            assessmentTitle: assessmentTitle,
            assessmentDate: assessmentDate,
            maximumScore: maximumScore,
            mode: mode,
            strictMatching: strictMatching
        )
        return try preflight(preview)
    }

    public func rebuildGradeImportPreview(
        _ preview: GradeImportPreview,
        mapping: GradeImportMapping,
        strictMatching: Bool
    ) throws -> GradeImportPreview {
        let rebuilt = gradeImportService.buildPreview(
            from: preview.document,
            classID: preview.classID,
            className: preview.className,
            assessmentID: preview.assessmentID,
            assessmentTitle: preview.assessmentTitle,
            assessmentDate: preview.assessmentDate,
            maximumScore: preview.maximumScore,
            mode: preview.mode,
            mapping: mapping,
            strictMatching: strictMatching
        )
        return try preflight(rebuilt)
    }

    public func commitGradeImport(_ preview: GradeImportPreview) throws -> GradeImportResult {
        guard preview.canCommit else { throw ImportError.cannotCommitPreview }
        return try database.applyGradeImport(
            GradeImportRequest(
                sourceFilename: preview.document.sourceFilename,
                sourceHash: preview.document.sourceHash,
                classID: preview.classID,
                assessmentID: preview.assessmentID,
                assessmentTitle: preview.assessmentTitle,
                assessmentDate: preview.assessmentDate,
                maximumScore: preview.maximumScore,
                mode: preview.mode,
                rows: preview.acceptedRows,
                rejectedRowCount: preview.rejectedRowCount
            )
        )
    }

    public func inspectGradeWorkbook(_ url: URL) throws -> GradeWorkbookProposal {
        gradePipeline.inspect(try rawWorkbookDecoder.load(url: url))
    }

    public func previewGradeImport(proposal: GradeWorkbookProposal, mapping: GradeImportMappingPlan, manualSelections: [String: String] = [:]) throws -> GradeImportPipelinePreview {
        var prepared = mapping
        let classes = try database.listClasses()
        if let selectedClass = classes.first(where: { $0.id == mapping.metadata.confirmedClassID }) {
            prepared.metadata.confirmedClassName = selectedClass.name
        }
        if let examID = ValueNormalizer.optionalText(prepared.metadata.examID),
           let exam = try database.listExams(classID: prepared.metadata.confirmedClassID).first(where: { $0.id == examID }) {
            prepared.metadata.expectedExamUpdatedAt = exam.updatedAt
        }
        let assessments = try database.listAssessments(classID: prepared.metadata.confirmedClassID)
        var missingTargets: [GradePipelineIssue] = []
        for index in prepared.scoreDefinitions.indices where prepared.scoreDefinitions[index].action == .update {
            let targetID = prepared.scoreDefinitions[index].targetAssessmentID
            if let target = assessments.first(where: { $0.id == targetID }) {
                prepared.scoreDefinitions[index].expectedTargetUpdatedAt = target.updatedAt
                if prepared.metadata.examID == nil { prepared.metadata.examID = target.examID }
            } else {
                missingTargets.append(GradePipelineIssue(code: "update_target_not_found", message: "更新目标不存在或不属于所选班级，请重新选择目标测验。", scoreDefinitionID: prepared.scoreDefinitions[index].id))
            }
        }
        if let examID = ValueNormalizer.optionalText(prepared.metadata.examID),
           let exam = try database.listExams(classID: prepared.metadata.confirmedClassID).first(where: { $0.id == examID }) {
            prepared.metadata.expectedExamUpdatedAt = exam.updatedAt
        }
        var preview = gradePipeline.preview(proposal: proposal, mapping: prepared, students: try database.gradeResolutionStudents(classID: prepared.metadata.confirmedClassID), manualSelections: manualSelections)
        guard !missingTargets.isEmpty else { return preview }
        preview = GradeImportPipelinePreview(proposal: preview.proposal, mapping: preview.mapping, columns: preview.columns, normalizedRecords: preview.normalizedRecords, resolutions: preview.resolutions, resolvedRecords: preview.resolvedRecords, excludedRecords: preview.excludedRecords, issues: preview.issues + missingTargets, commitPlan: nil)
        return preview
    }

    public func commitGradeImport(_ plan: GradeImportCommitPlan) throws -> GradeImportResult {
        try database.applyGradeImport(plan)
    }

    private func preflight(_ preview: GradeImportPreview) throws -> GradeImportPreview {
        preview.addingIssues(try database.preflightGradeImport(
            GradeImportRequest(
                sourceFilename: preview.document.sourceFilename,
                sourceHash: preview.document.sourceHash,
                classID: preview.classID,
                assessmentID: preview.assessmentID,
                assessmentTitle: preview.assessmentTitle,
                assessmentDate: preview.assessmentDate,
                maximumScore: preview.maximumScore,
                mode: preview.mode,
                rows: preview.acceptedRows,
                rejectedRowCount: preview.rejectedRowCount
            )
        ))
    }

    #if DEBUG
    public func seedSyntheticData() throws {
        try database.seedSyntheticData()
    }
    #endif
}
