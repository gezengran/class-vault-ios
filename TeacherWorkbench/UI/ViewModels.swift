import Foundation
import SwiftUI

@MainActor
final class StudentListViewModel: ObservableObject {
    let repository: StudentRepository

    @Published var students: [StudentSummary] = []
    @Published var searchText = ""
    @Published var selectedClass = ""
    @Published var classNames: [String] = []
    /// 班级筛选 chips 的人数，key 为班级名，`""` 表示全部学生。
    @Published var classCounts: [String: Int] = [:]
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
            // 班级 chips 的人数：每个班级各查一次。当前班级规模下 N+1 查询可以接受，
            // 若班级数量增长到几十个，应改为一次 GROUP BY className 的聚合查询。
            var counts: [String: Int] = [:]
            counts[""] = try repository.listStudents(search: nil, className: nil).count
            for className in classNames {
                counts[className] = try repository.listStudents(search: nil, className: className).count
            }
            classCounts = counts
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
    @Published var exams: [ExamSummary] = []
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
            try loadExams()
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

    /// 考试按日期倒序；没有日期的排在最后，同一天或都没有日期时按更新时间倒序。
    func loadExams() throws {
        guard !selectedClassID.isEmpty else {
            exams = []
            return
        }
        exams = try repository.listExams(classID: selectedClassID).sorted(by: Self.isExamNewer)
    }

    func deleteEmptyExam(_ exam: ExamSummary) throws {
        try repository.deleteExamIfEmpty(examID: exam.id)
        try loadExams()
        try loadGradebook()
    }

    func selectClass(_ classID: String) {
        selectedClassID = classID
        do {
            try loadGradebook()
            try loadExams()
        } catch {
            errorMessage = "班级成绩无法加载。"
        }
    }

    nonisolated private static func isExamNewer(_ lhs: ExamSummary, _ rhs: ExamSummary) -> Bool {
        let lhsDate = ValueNormalizer.optionalText(lhs.examDate)
        let rhsDate = ValueNormalizer.optionalText(rhs.examDate)
        switch (lhsDate, rhsDate) {
        case let (lhsDate?, rhsDate?) where lhsDate != rhsDate:
            return lhsDate > rhsDate
        case (_?, nil):
            return true
        case (nil, _?):
            return false
        default:
            break
        }
        return (lhs.updatedAt ?? "") > (rhs.updatedAt ?? "")
    }

    /// 纯查询：某场考试下的全部测验项（含总分项）。
    nonisolated static func assessments(in gradebook: ClassGradebook, examID: String) -> [AssessmentSummary] {
        gradebook.assessments.filter { $0.examID == examID }
    }

    /// 纯查询：某场考试下的总分测验项（第一项）。
    nonisolated static func totalAssessment(in gradebook: ClassGradebook, examID: String) -> AssessmentSummary? {
        assessments(in: gradebook, examID: examID).first { $0.kind == .total }
    }

    /// 当前班级成绩册中，某场考试的总分测验项。
    func totalAssessment(for examID: String) -> AssessmentSummary? {
        guard let gradebook else { return nil }
        return Self.totalAssessment(in: gradebook, examID: examID)
    }

    /// 总表（矩阵）的行排序：已评分学生按指定列分数排序，缺考/免考/未扫/剔除等
    /// 无有效分数的学生固定排在其后，并按状态名稳定排序。并列分数保持原有相对顺序。
    nonisolated static func sortedStudents(
        _ students: [ClassGradebookStudent],
        by assessmentID: String?,
        ascending: Bool
    ) -> [ClassGradebookStudent] {
        guard let assessmentID else { return students }

        func cell(for student: ClassGradebookStudent) -> GradebookCell? {
            student.scores.first { $0.assessmentID == assessmentID }
        }

        var scored: [(originalIndex: Int, student: ClassGradebookStudent, score: Double)] = []
        var others: [(originalIndex: Int, student: ClassGradebookStudent, statusName: String)] = []

        for (index, student) in students.enumerated() {
            let scoreCell = cell(for: student)
            if let scoreCell, scoreCell.scoreStatus == .scored, let score = scoreCell.scoreValue {
                scored.append((index, student, score))
            } else {
                let statusName = scoreCell?.scoreStatus?.displayName ?? ScoreStatus.unscored.displayName
                others.append((index, student, statusName))
            }
        }

        // 用原始下标作为并列时的次序键，保证排序稳定（Swift 的 sort 不承诺稳定）。
        let sortedScored = scored.sorted { lhs, rhs in
            if lhs.score != rhs.score {
                return ascending ? lhs.score < rhs.score : lhs.score > rhs.score
            }
            return lhs.originalIndex < rhs.originalIndex
        }.map(\.student)

        let sortedOthers = others.sorted { lhs, rhs in
            if lhs.statusName != rhs.statusName {
                return lhs.statusName.localizedStandardCompare(rhs.statusName) == .orderedAscending
            }
            return lhs.originalIndex < rhs.originalIndex
        }.map(\.student)

        return sortedScored + sortedOthers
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
        try loadExams()
        return result
    }

    func rebuildGradeImportPreview(_ preview: GradeImportPreview, mapping: GradeImportMapping, strictMatching: Bool) throws -> GradeImportPreview {
        try repository.rebuildGradeImportPreview(preview, mapping: mapping, strictMatching: strictMatching)
    }

    func commitGradeImport(_ preview: GradeImportPreview) throws -> GradeImportResult {
        let result = try repository.commitGradeImport(preview)
        try loadGradebook()
        try loadExams()
        return result
    }
}

struct GradeScoreBand: Identifiable, Equatable, Sendable {
    let id: String
    let label: String
    let count: Int
}

struct GradeStats: Equatable, Sendable {
    /// 已评分人数（统计基数）。
    let base: Int
    let average: Double?
    let highest: Double?
    let lowest: Double?
    /// 0...1，`base == 0` 时为 nil。
    let passRate: Double?
    let excellentRate: Double?
    let bands: [GradeScoreBand]
}

enum GradeStatsService {
    /// 参与统计的分数（`scored` 且带分值）。汇总、分段和列表都从这里取数，避免口径分叉。
    static func scores(for assessment: AssessmentSummary, students: [ClassGradebookStudent]) -> [Double] {
        students
            .flatMap(\.scores)
            .filter { $0.assessmentID == assessment.id && $0.scoreStatus == .scored }
            .compactMap(\.scoreValue)
    }

    /// 分数所属的分布分段 id，与 `stats(...).bands` 的 id 一致。
    static func bandID(for score: Double, maximumScore: Double) -> String {
        let denominator = maximumScore > 0 ? maximumScore : 1
        let ratio = score / denominator
        if ratio < 0.6 { return "<60%" }
        if ratio < 0.7 { return "60%–70%" }
        if ratio < 0.85 { return "70%–85%" }
        return "≥85%"
    }

    /// 及格线/优秀线默认按满分比例：60% / 85%。
    static func stats(
        for assessment: AssessmentSummary,
        students: [ClassGradebookStudent],
        passLine: Double? = nil,
        excellentLine: Double? = nil
    ) -> GradeStats {
        stats(
            scores: scores(for: assessment, students: students),
            maximumScore: assessment.maximumScore,
            passLine: passLine ?? assessment.maximumScore * 0.6,
            excellentLine: excellentLine ?? assessment.maximumScore * 0.85
        )
    }

    /// 纯函数版本，便于测试。
    static func stats(
        scores: [Double],
        maximumScore: Double,
        passLine: Double,
        excellentLine: Double
    ) -> GradeStats {
        let bands = [
            GradeScoreBand(id: "<60%", label: "<60%", count: 0),
            GradeScoreBand(id: "60%–70%", label: "60%–70%", count: 0),
            GradeScoreBand(id: "70%–85%", label: "70%–85%", count: 0),
            GradeScoreBand(id: "≥85%", label: "≥85%", count: 0)
        ]
        guard !scores.isEmpty else {
            return GradeStats(base: 0, average: nil, highest: nil, lowest: nil, passRate: nil, excellentRate: nil, bands: bands)
        }

        let base = scores.count
        var counts = [0, 0, 0, 0]
        for score in scores {
            switch bandID(for: score, maximumScore: maximumScore) {
            case "<60%": counts[0] += 1
            case "60%–70%": counts[1] += 1
            case "70%–85%": counts[2] += 1
            default: counts[3] += 1
            }
        }

        let countedBands = zip(bands, counts).map { band, count in
            GradeScoreBand(id: band.id, label: band.label, count: count)
        }
        return GradeStats(
            base: base,
            average: scores.reduce(0, +) / Double(base),
            highest: scores.max(),
            lowest: scores.min(),
            passRate: Double(scores.filter { $0 >= passLine }.count) / Double(base),
            excellentRate: Double(scores.filter { $0 >= excellentLine }.count) / Double(base),
            bands: countedBands
        )
    }
}

struct ExamSubjectTrendPoint: Identifiable, Equatable, Sendable {
    /// assessment id
    let id: String
    let examTitle: String
    let average: Double
}

struct GradeRankDelta: Identifiable, Equatable, Sendable {
    /// student id
    let id: String
    let name: String
    /// 基准班名次 − 当前班名次；正数表示进步。
    let delta: Int
    let currentRank: Int
}

enum GradeTrendService {
    /// 同学科测验项，按考试日期升序；没有日期时排在最后，同一天按 id 稳定排序。
    /// 匹配键为 `subject ?? title`；若该键下存在非总分项，则排除总分项，
    /// 保证单科趋势不会混入总分列，而「总分」自身的趋势仍可用。
    static func subjectAssessments(gradebook: ClassGradebook, subject: String) -> [AssessmentSummary] {
        let matches = gradebook.assessments.filter { ($0.subject ?? $0.title) == subject }
        let hasSubjectAssessments = matches.contains { $0.kind != .total }
        return matches
            .filter { !hasSubjectAssessments || $0.kind != .total }
            .sorted(by: isEarlier)
    }

    /// 每场同学科考试的平均分点；没有可统计分数的考试跳过。
    static func points(gradebook: ClassGradebook, subject: String) -> [ExamSubjectTrendPoint] {
        subjectAssessments(gradebook: gradebook, subject: subject).compactMap { assessment in
            guard let average = GradeStatsService.stats(for: assessment, students: gradebook.students).average else {
                return nil
            }
            let examTitle = ValueNormalizer.optionalText(assessment.examTitle)
                ?? ValueNormalizer.optionalText(assessment.assessmentDate)
                ?? "未命名"
            return ExamSubjectTrendPoint(id: assessment.id, examTitle: examTitle, average: average)
        }
    }

    /// 班名次进退步：`delta = 基准班名次 − 当前班名次`，正数为进步。
    /// 任一侧缺少班名次的学生跳过；按 |delta| 取前 10 名，并列时当前名次靠前者优先。
    static func deltas(
        gradebook: ClassGradebook,
        current: AssessmentSummary,
        baseline: AssessmentSummary
    ) -> [GradeRankDelta] {
        gradebook.students.compactMap { row -> GradeRankDelta? in
            let currentRank = row.scores.first { $0.assessmentID == current.id }?.classRank
            let baselineRank = row.scores.first { $0.assessmentID == baseline.id }?.classRank
            guard let currentRank, let baselineRank else { return nil }
            return GradeRankDelta(
                id: row.student.id,
                name: row.student.name,
                delta: baselineRank - currentRank,
                currentRank: currentRank
            )
        }
        .sorted { lhs, rhs in
            let lhsMagnitude = abs(lhs.delta)
            let rhsMagnitude = abs(rhs.delta)
            if lhsMagnitude != rhsMagnitude { return lhsMagnitude > rhsMagnitude }
            if lhs.currentRank != rhs.currentRank { return lhs.currentRank < rhs.currentRank }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
        .prefix(10)
        .map { $0 }
    }

    nonisolated private static func isEarlier(_ lhs: AssessmentSummary, _ rhs: AssessmentSummary) -> Bool {
        let lhsDate = ValueNormalizer.optionalText(lhs.assessmentDate)
        let rhsDate = ValueNormalizer.optionalText(rhs.assessmentDate)
        switch (lhsDate, rhsDate) {
        case let (lhsDate?, rhsDate?) where lhsDate != rhsDate:
            return lhsDate < rhsDate
        case (_?, nil):
            return true
        case (nil, _?):
            return false
        default:
            return lhs.id < rhs.id
        }
    }
}
