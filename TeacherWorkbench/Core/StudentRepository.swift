import Foundation

public protocol StudentRepository: AnyObject {
    func listStudents(search: String?, className: String?) throws -> [StudentSummary]
    func availableClassNames() throws -> [String]
    func getStudentDetails(studentID: String) throws -> StudentDetails
    func addStudent(draft: StudentDraft) throws -> StudentSummary
    func archiveStudent(studentID: String) throws

    func previewImport(_ url: URL, strictMatching: Bool) throws -> ImportPreview
    func rebuildImportPreview(
        _ preview: ImportPreview,
        mapping: ImportMapping,
        strictMatching: Bool
    ) throws -> ImportPreview
    func commitImport(_ preview: ImportPreview) throws -> ImportResult
    func importFile(_ url: URL) throws -> ImportResult

    func addParentContact(studentID: String, draft: ParentContactDraft) throws -> ParentContact
    func updateParentContact(contactID: String, draft: ParentContactDraft) throws -> ParentContact
    func archiveParentContact(contactID: String) throws
}

public protocol GradeRepository: AnyObject {
    func listClasses() throws -> [SchoolClassSummary]
    func listExams(classID: String) throws -> [ExamSummary]
    func deleteExamIfEmpty(examID: String) throws
    func listAssessments(classID: String) throws -> [AssessmentSummary]
    func archivedAssessments(classID: String) throws -> [AssessmentSummary]
    func gradeResolutionStudents(classID: String) throws -> [GradeStudentCandidate]
    func studentGradeHistory(studentID: String) throws -> [StudentGradeHistoryItem]
    func classGradebook(classID: String) throws -> ClassGradebook
    func saveGradeScore(_ edit: GradeScoreEdit) throws
    func deleteGradeScore(assessmentID: String, studentID: String, expectedUpdatedAt: String?) throws
    func setAssessmentArchived(_ assessmentID: String, isArchived: Bool, expectedUpdatedAt: String?) throws
    func permanentlyDeleteArchivedAssessment(_ assessmentID: String, expectedUpdatedAt: String?) throws -> Int

    func previewGradeImport(
        _ url: URL,
        classID: String,
        assessmentID: String?,
        assessmentTitle: String,
        assessmentDate: String?,
        maximumScore: Double,
        mode: GradeImportMode,
        strictMatching: Bool
    ) throws -> GradeImportPreview
    func rebuildGradeImportPreview(
        _ preview: GradeImportPreview,
        mapping: GradeImportMapping,
        strictMatching: Bool
    ) throws -> GradeImportPreview
    func commitGradeImport(_ preview: GradeImportPreview) throws -> GradeImportResult
    func inspectGradeWorkbook(_ url: URL) throws -> GradeWorkbookProposal
    func previewGradeImport(proposal: GradeWorkbookProposal, mapping: GradeImportMappingPlan, manualSelections: [String: String]) throws -> GradeImportPipelinePreview
    func commitGradeImport(_ plan: GradeImportCommitPlan) throws -> GradeImportResult
}
