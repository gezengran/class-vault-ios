import Foundation
import SwiftUI

@MainActor
final class StudentListViewModel: ObservableObject {
    let repository: StudentRepository

    @Published var students: [StudentSummary] = []
    @Published var searchText = ""
    @Published var selectedClass = ""
    @Published var classNames: [String] = []
    @Published var isLoading = false
    @Published var errorMessage: String?

    init(repository: StudentRepository) {
        self.repository = repository
    }

    func load() {
        isLoading = true
        defer { isLoading = false }
        do {
            classNames = try repository.availableClassNames()
            if !selectedClass.isEmpty && !classNames.contains(selectedClass) {
                selectedClass = ""
            }
            students = try repository.listStudents(
                search: searchText,
                className: selectedClass.isEmpty ? nil : selectedClass
            )
        } catch {
            errorMessage = "学生数据无法加载。"
        }
    }

    func previewImport(url: URL, strictMatching: Bool) throws -> ImportPreview {
        try repository.previewImport(url, strictMatching: strictMatching)
    }

    func commitImport(_ preview: ImportPreview) throws -> ImportResult {
        let result = try repository.commitImport(preview)
        load()
        return result
    }

    func addStudent(_ draft: StudentDraft) throws -> StudentSummary {
        let student = try repository.addStudent(draft: draft)
        load()
        return student
    }

    func archiveStudent(_ studentID: String) throws {
        try repository.archiveStudent(studentID: studentID)
        load()
    }

    func rebuildImportPreview(_ preview: ImportPreview, mapping: ImportMapping, strictMatching: Bool) throws -> ImportPreview {
        try repository.rebuildImportPreview(preview, mapping: mapping, strictMatching: strictMatching)
    }
}

@MainActor
final class StudentDetailViewModel: ObservableObject {
    let repository: StudentRepository
    let studentID: String

    @Published var details: StudentDetails?
    @Published var errorMessage: String?

    init(repository: StudentRepository, studentID: String) {
        self.repository = repository
        self.studentID = studentID
    }

    func load() {
        do {
            details = try repository.getStudentDetails(studentID: studentID)
        } catch {
            errorMessage = "学生详情无法加载。"
        }
    }

    func addContact(_ draft: ParentContactDraft) throws {
        _ = try repository.addParentContact(studentID: studentID, draft: draft)
        load()
    }

    func updateContact(_ contactID: String, draft: ParentContactDraft) throws {
        _ = try repository.updateParentContact(contactID: contactID, draft: draft)
        load()
    }

    func archiveContact(_ contactID: String) throws {
        try repository.archiveParentContact(contactID: contactID)
        load()
    }
}

@MainActor
final class GradeViewModel: ObservableObject {
    let repository: GradeRepository

    @Published var classes: [SchoolClassSummary] = []
    @Published var selectedClassID = ""
    @Published var gradebook: ClassGradebook?
    @Published var archivedAssessments: [AssessmentSummary] = []
    @Published var isLoading = false
    @Published var errorMessage: String?

    init(repository: GradeRepository) {
        self.repository = repository
    }

    var selectedClass: SchoolClassSummary? {
        classes.first { $0.id == selectedClassID }
    }

    func load() {
        isLoading = true
        defer { isLoading = false }
        do {
            classes = try repository.listClasses()
            if selectedClassID.isEmpty || !classes.contains(where: { $0.id == selectedClassID }) {
                selectedClassID = classes.first?.id ?? ""
            }
            try loadGradebook()
        } catch {
            errorMessage = "成绩数据无法加载。"
        }
    }

    func loadGradebook() throws {
        guard !selectedClassID.isEmpty else {
            gradebook = nil
            archivedAssessments = []
            return
        }
        gradebook = try repository.classGradebook(classID: selectedClassID)
        archivedAssessments = try repository.archivedAssessments(classID: selectedClassID)
    }

    func selectClass(_ classID: String) {
        selectedClassID = classID
        do {
            try loadGradebook()
        } catch {
            errorMessage = "班级成绩无法加载。"
        }
    }

    func saveGradeScore(_ edit: GradeScoreEdit) throws {
        try repository.saveGradeScore(edit)
        try loadGradebook()
    }

    func deleteGradeScore(assessmentID: String, studentID: String, expectedUpdatedAt: String?) throws {
        try repository.deleteGradeScore(assessmentID: assessmentID, studentID: studentID, expectedUpdatedAt: expectedUpdatedAt)
        try loadGradebook()
    }

    func setAssessmentArchived(_ assessment: AssessmentSummary, isArchived: Bool) throws {
        try repository.setAssessmentArchived(assessment.id, isArchived: isArchived, expectedUpdatedAt: assessment.updatedAt)
        try loadGradebook()
    }

    func permanentlyDeleteArchivedAssessment(_ assessment: AssessmentSummary) throws -> Int {
        let deletedScoreCount = try repository.permanentlyDeleteArchivedAssessment(assessment.id, expectedUpdatedAt: assessment.updatedAt)
        try loadGradebook()
        return deletedScoreCount
    }

    func assessments() -> [AssessmentSummary] {
        guard !selectedClassID.isEmpty else { return [] }
        return (try? repository.listAssessments(classID: selectedClassID)) ?? []
    }

    func previewGradeImport(
        url: URL,
        assessmentID: String?,
        title: String,
        date: String?,
        maximumScore: Double,
        mode: GradeImportMode,
        strictMatching: Bool
    ) throws -> GradeImportPreview {
        try repository.previewGradeImport(url, classID: selectedClassID, assessmentID: assessmentID, assessmentTitle: title, assessmentDate: date, maximumScore: maximumScore, mode: mode, strictMatching: strictMatching)
    }

    func inspectGradeWorkbook(url: URL) throws -> GradeWorkbookProposal {
        try repository.inspectGradeWorkbook(url)
    }

    func previewGradeImport(proposal: GradeWorkbookProposal, mapping: GradeImportMappingPlan, manualSelections: [String: String]) throws -> GradeImportPipelinePreview {
        try repository.previewGradeImport(proposal: proposal, mapping: mapping, manualSelections: manualSelections)
    }

    func commitGradeImport(_ plan: GradeImportCommitPlan) throws -> GradeImportResult {
        let result = try repository.commitGradeImport(plan)
        try loadGradebook()
        return result
    }

    func rebuildGradeImportPreview(_ preview: GradeImportPreview, mapping: GradeImportMapping, strictMatching: Bool) throws -> GradeImportPreview {
        try repository.rebuildGradeImportPreview(preview, mapping: mapping, strictMatching: strictMatching)
    }

    func commitGradeImport(_ preview: GradeImportPreview) throws -> GradeImportResult {
        let result = try repository.commitGradeImport(preview)
        try loadGradebook()
        return result
    }
}
