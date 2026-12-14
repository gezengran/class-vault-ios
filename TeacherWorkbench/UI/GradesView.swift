import Charts
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct GradesView: View {
    @StateObject private var viewModel: GradeViewModel
    let portabilityService: DataPortabilityService
    @State private var isShowingImportSetup = false
    @State private var isShowingShareSheet = false
    @State private var gradeProposal: GradeWorkbookProposal?
    @State private var importClassID = ""
    @State private var importExamTitle = ""
    @State private var gradeResult: GradeImportResult?
    @State private var shareURL: URL?
    @State private var errorMessage: String?
    @State private var assessmentToDelete: AssessmentSummary?
    @State private var examToDelete: ExamSummary?
    @State private var successMessage: String?

    init(repository: GradeRepository, portabilityService: DataPortabilityService) {
        _viewModel = StateObject(wrappedValue: GradeViewModel(repository: repository))
        self.portabilityService = portabilityService
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    classPicker
                    if let gradebook = viewModel.gradebook {
                        examOverviewContent(gradebook)
                    } else if viewModel.isLoading {
                        AppCard { ProgressView("正在加载成绩…") }
                    } else {
                        emptyState
                    }
                    if !viewModel.archivedAssessments.isEmpty {
                        archivedAssessmentsContent
                    }
                }
                .frame(maxWidth: 860)
                .frame(maxWidth: .infinity, alignment: .top)
                .padding(.horizontal, 20)
                .padding(.vertical, 18)
                .padding(.bottom, 28)
            }
            .background(AppTheme.background.ignoresSafeArea())
            .scrollIndicators(.hidden)
            .navigationTitle("成绩")
            .navigationBarTitleDisplayMode(.large)
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button(action: startImport) {
                        Image(systemName: "square.and.arrow.down")
                    }
                    .accessibilityLabel("导入成绩表格")
                    .accessibilityIdentifier("grades-import-button")

                    Button {
                        if let gradebook = viewModel.gradebook, !gradebook.assessments.isEmpty {
                            shareCurrentClass()
                        } else {
                            errorMessage = "当前班级还没有可分享的成绩数据。"
                        }
                    } label: {
                        Image(systemName: "square.and.arrow.up")
                    }
                    .accessibilityLabel("导出班级成绩册")
                    .accessibilityIdentifier("grades-share-button")
                }
            }
            .onAppear { viewModel.load() }
            .refreshable { viewModel.load() }
            .sheet(isPresented: $isShowingShareSheet, onDismiss: finishShareSheet) {
                if let shareURL {
                    GradeShareSheet(fileURL: shareURL)
                }
            }
            .sheet(isPresented: $isShowingImportSetup) {
                GradeImportSetupView(
                    viewModel: viewModel,
                    onWorkbook: { proposal, classID, title in
                        gradeProposal = proposal
                        importClassID = classID
                        importExamTitle = title
                        isShowingImportSetup = false
                    }
                )
            }
            .sheet(item: $gradeProposal, onDismiss: { gradeProposal = nil }) { proposal in
                GradeImportWizardView(
                    viewModel: viewModel,
                    proposal: proposal,
                    initialClassID: importClassID,
                    initialExamTitle: importExamTitle,
                    onConfirm: { plan in
                        do {
                            gradeResult = try viewModel.commitGradeImport(plan)
                            gradeProposal = nil
                        } catch {
                            errorMessage = "成绩写入本地数据库失败。\n\(error.localizedDescription)"
                        }
                    }
                )
            }
            .alert(item: $gradeResult) { result in
                Alert(title: Text("成绩导入完成"), message: Text(gradeImportSummary(result)), dismissButton: .default(Text("确定")))
            }
            .alert(operationAlertTitle, isPresented: Binding(
                get: { errorMessage != nil || successMessage != nil },
                set: { if !$0 { errorMessage = nil; successMessage = nil } }
            )) {
                Button("确定", role: .cancel) { errorMessage = nil; successMessage = nil }
            } message: {
                Text(errorMessage ?? successMessage ?? "请求的操作无法完成。")
            }
            .confirmationDialog(
                assessmentDeleteConfirmationTitle,
                isPresented: Binding(
                    get: { assessmentToDelete != nil },
                    set: { if !$0 { assessmentToDelete = nil } }
                ),
                titleVisibility: .visible
            ) {
                if let assessmentToDelete {
                    Button("永久删除测验项及成绩", role: .destructive) {
                        do {
                            let deletedCount = try viewModel.permanentlyDeleteArchivedAssessment(assessmentToDelete)
                            successMessage = "已永久删除“\(assessmentToDelete.examTitle ?? "未命名考试") · \(assessmentToDelete.subject ?? assessmentToDelete.title)”及其 \(deletedCount) 条学生成绩。"
                        } catch {
                            errorMessage = "无法删除归档测验项。\n\(error.localizedDescription)"
                        }
                        self.assessmentToDelete = nil
                    }
                }
                Button("取消", role: .cancel) { assessmentToDelete = nil }
            } message: {
                Text("此操作会永久删除该学科测验项和全部学生成绩；同一场考试的其他学科项会保留，操作记录会保留且成绩内容会清除。")
            }
            .confirmationDialog(
                examDeleteConfirmationTitle,
                isPresented: Binding(
                    get: { examToDelete != nil },
                    set: { if !$0 { examToDelete = nil } }
                ),
                titleVisibility: .visible
            ) {
                if let examToDelete {
                    Button("删除", role: .destructive) {
                        do {
                            try viewModel.deleteEmptyExam(examToDelete)
                        } catch {
                            errorMessage = "无法删除空考试。\n\(error.localizedDescription)"
                        }
                        self.examToDelete = nil
                    }
                }
                Button("取消", role: .cancel) { examToDelete = nil }
            } message: {
                Text("这场考试没有任何学科和成绩，删除后不可恢复。")
            }
        }
    }

    private func startImport() {
        if viewModel.classes.isEmpty {
            errorMessage = "请先切换到“学生”页导入班级名单。成绩导入只会匹配已有学生，不会自动创建学生档案。"
        } else {
            isShowingImportSetup = true
        }
    }

    private func shareCurrentClass() {
        guard let schoolClass = viewModel.selectedClass else { return }
        do {
            let destination = FileManager.default.temporaryDirectory.appendingPathComponent("ClassVault-GradeExport-" + UUID().uuidString + ".csv")
            _ = try portabilityService.export.exportGrades(request: GradeExportRequest(filters: ExportFilters(className: schoolClass.name), format: .csv), destination: destination)
            shareURL = destination
            isShowingShareSheet = true
        } catch {
            errorMessage = "成绩导出失败。\n\(error.localizedDescription)"
        }
    }

    private func finishShareSheet() {
        if let shareURL {
            try? FileManager.default.removeItem(at: shareURL)
        }
        shareURL = nil
    }

    private var classPicker: some View {
        AppCard {
            HStack(spacing: 12) {
                Label("班级", systemImage: "person.2.fill")
                    .font(.headline.weight(.semibold))
                Spacer(minLength: 8)
                Picker("班级", selection: Binding(get: { viewModel.selectedClassID }, set: { viewModel.selectClass($0) })) {
                    ForEach(viewModel.classes) { schoolClass in
                        Text(classOptionTitle(schoolClass)).tag(schoolClass.id)
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
            }
        }
    }

    private func examOverviewContent(_ gradebook: ClassGradebook) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .bottom) {
                SectionHeading("本学期考试")
                Spacer(minLength: 8)
                Text("\(viewModel.exams.count) 场")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(AppTheme.accent)
            }

            if viewModel.exams.isEmpty {
                examEmptyState
            } else {
                VStack(spacing: 10) {
                    ForEach(viewModel.exams) { exam in
                        examCard(exam, gradebook: gradebook)
                    }
                }
            }
        }
    }

    private var examEmptyState: some View {
        AppCard {
            VStack(spacing: 12) {
                EmptyStateIllustration(systemImage: "chart.bar.xaxis")
                Text("还没有测验").font(.headline.weight(.bold))
                Text("导入成绩表格后，这里会按考试列出学科数、实考人数和总分均分。")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Button(action: startImport) {
                    Label("导入成绩", systemImage: "square.and.arrow.down")
                }
                .buttonStyle(.borderedProminent)
                .tint(AppTheme.accent)
                .accessibilityIdentifier("grades-empty-import-button")
            }
            .frame(maxWidth: .infinity)
        }
    }

    private func examCard(_ exam: ExamSummary, gradebook: ClassGradebook) -> some View {
        let metrics = examMetrics(for: exam, gradebook: gradebook)
        // 只有完全没有 assessment 的考试才允许删除；只有总分项的考试不算空。
        let isEmptyExam = GradeViewModel.assessments(in: gradebook, examID: exam.id).isEmpty
        return AppCard {
            HStack(spacing: 10) {
                NavigationLink {
                    ExamDetailView(viewModel: viewModel, exam: exam)
                } label: {
                    HStack(spacing: 14) {
                        Text(shortExamDate(exam.examDate))
                            .font(.headline.weight(.bold))
                            .monospacedDigit()
                            .foregroundStyle(AppTheme.accent)
                            .frame(width: 54, height: 54)
                            .background(AppTheme.accent.opacity(0.10), in: RoundedRectangle(cornerRadius: 14, style: .continuous))

                        VStack(alignment: .leading, spacing: 5) {
                            HStack(spacing: 8) {
                                Text(exam.title)
                                    .font(.headline.weight(.semibold))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                if isEmptyExam {
                                    Text("空考试")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 3)
                                        .background(Color.secondary.opacity(0.12), in: Capsule())
                                }
                            }
                            Text(examMetricsText(metrics))
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                        }

                        Spacer(minLength: 8)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if isEmptyExam {
                    Menu {
                        Button("删除空考试", systemImage: "trash", role: .destructive) {
                            examToDelete = exam
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.title3.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 36, height: 44)
                    }
                    .accessibilityLabel("考试操作")
                    .accessibilityIdentifier("exam-actions-\(exam.id)")
                }

                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
        }
    }

    private func examMetrics(for exam: ExamSummary, gradebook: ClassGradebook) -> ExamMetrics {
        let assessments = GradeViewModel.assessments(in: gradebook, examID: exam.id)
        let assessmentIDs = Set(assessments.map(\.id))
        let subjectCount = assessments.filter { $0.kind != .total }.count
        let attended = gradebook.students.filter { student in
            student.scores.contains { cell in
                assessmentIDs.contains(cell.assessmentID) && cell.scoreStatus == .scored
            }
        }.count
        let totalAverage = assessments
            .first { $0.kind == .total }
            .flatMap { GradeStatsService.stats(for: $0, students: gradebook.students).average }
        return ExamMetrics(subjectCount: subjectCount, attended: attended, studentCount: gradebook.students.count, totalAverage: totalAverage)
    }

    private func examMetricsText(_ metrics: ExamMetrics) -> String {
        let average = metrics.totalAverage.map { formattedAverage($0) } ?? "—"
        return "\(metrics.subjectCount) 个学科 · 实考 \(metrics.attended)/\(metrics.studentCount) 人 · 总分均分 \(average)"
    }

    private func shortExamDate(_ date: String?) -> String {
        guard let date = ValueNormalizer.optionalText(date) else { return "—" }
        let parts = date.split(whereSeparator: { $0 == "-" || $0 == "/" })
        guard parts.count >= 3 else { return date }
        return "\(parts[parts.count - 2])/\(parts[parts.count - 1])"
    }

    private func formattedAverage(_ value: Double) -> String {
        let rounded = (value * 10).rounded() / 10
        return rounded.rounded() == rounded ? String(Int(rounded)) : String(format: "%.1f", rounded)
    }

    private var archivedAssessmentsContent: some View {
        AppCard {
            VStack(alignment: .leading, spacing: 10) {
                SectionHeading("已归档测验项", subtitle: "可以恢复，或永久删除该项及其全部成绩。")
                ForEach(viewModel.archivedAssessments) { assessment in
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("\(assessment.examTitle ?? "未命名考试") · \(assessment.subject ?? assessment.title)")
                                .font(.subheadline.weight(.medium))
                        }
                        Spacer()
                        Button("恢复") {
                            do { try viewModel.setAssessmentArchived(assessment, isArchived: false) }
                            catch { errorMessage = "无法恢复测验项。\n\(error.localizedDescription)" }
                        }
                        .buttonStyle(.bordered)
                        Button("删除", role: .destructive) {
                            assessmentToDelete = assessment
                        }
                        .buttonStyle(.bordered)
                    }
                    Divider()
                }
            }
        }
    }

    private var assessmentDeleteConfirmationTitle: String {
        if let assessmentToDelete {
            return "永久删除“\(assessmentToDelete.examTitle ?? "未命名考试") · \(assessmentToDelete.subject ?? assessmentToDelete.title)”？"
        }
        return "确认操作"
    }

    private var examDeleteConfirmationTitle: String {
        if let examToDelete {
            return "删除「\(examToDelete.title)」？"
        }
        return "确认操作"
    }

    private var operationAlertTitle: String {
        errorMessage == nil ? "删除完成" : "操作失败"
    }

    private var emptyState: some View {
        AppCard {
            VStack(spacing: 12) {
                EmptyStateIllustration(systemImage: "chart.bar.xaxis")
                Text("还没有成绩数据").font(.headline.weight(.bold))
                Text("导入时会自动识别姓名、成绩、学科和名次；点按成绩单元格可修改或删除记录。")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
        }
    }

    private func classOptionTitle(_ schoolClass: SchoolClassSummary) -> String {
        guard let schoolYear = ValueNormalizer.optionalText(schoolClass.schoolYear) else { return schoolClass.name }
        return "\(schoolClass.name)（\(schoolYear)）"
    }

    private func gradeImportSummary(_ result: GradeImportResult) -> String {
        var summary = "涉及 " + String(result.assessmentIDs.count) + " 个测验项；新增成绩 " + String(result.insertedCount) + " 条，更新 " + String(result.updatedCount) + " 条，空白跳过 " + String(result.skippedCount) + " 条，拒绝 " + String(result.rejectedCount) + " 条记录。"
        if !result.reviewedRowNumbers.isEmpty {
            summary += "需复核行：" + result.reviewedRowNumbers.map(String.init).joined(separator: "、") + "。"
        }
        return summary
    }
}

private struct ExamMetrics {
    let subjectCount: Int
    let attended: Int
    let studentCount: Int
    let totalAverage: Double?
}

private struct RankedStudentRow: Identifiable {
    let student: StudentSummary
    let cell: GradebookCell
    let rank: Int?

    var id: String { student.id }
}

private struct DistributionStudentRow: Identifiable {
    let student: StudentSummary
    let score: Double

    var id: String { student.id }
}

private enum ExamDetailTab: Hashable {
    case ranking
    case distribution
    case trend
}

private struct ExamDetailView: View {
    @ObservedObject var viewModel: GradeViewModel
    let exam: ExamSummary

    @State private var selectedAssessmentID: String?
    @State private var editingGrade: GradeEditContext?
    @State private var assessmentToArchive: AssessmentSummary?
    @State private var errorMessage: String?
    /// 矩阵表排序所依据的测验项；`nil` 时使用默认列（总分，其次第一科）。
    @State private var sortAssessmentID: String?
    /// `false` 为降序（默认），`true` 为升序。
    @State private var sortAscending = false
    /// 详情页三段：榜单 / 分布 / 趋势。
    @State private var tab: ExamDetailTab = .ranking
    /// 分布图中选中的分段 id。
    @State private var selectedBandID: String?

    private var gradebook: ClassGradebook? { viewModel.gradebook }

    private var assessments: [AssessmentSummary] {
        guard let gradebook else { return [] }
        return GradeViewModel.assessments(in: gradebook, examID: exam.id)
    }

    private var subjectAssessments: [AssessmentSummary] {
        assessments.filter { $0.kind != .total }
    }

    private var totalAssessment: AssessmentSummary? {
        assessments.first { $0.kind == .total }
    }

    /// 默认排序列：总分项，没有总分项时取第一科；两者都没有时为 nil。
    private var defaultSortAssessmentID: String? {
        totalAssessment?.id ?? subjectAssessments.first?.id
    }

    /// 实际生效的排序列。若 `sortAssessmentID` 指向已不存在的测验项，则回退到默认列。
    private var effectiveSortAssessmentID: String? {
        if let sortAssessmentID, assessments.contains(where: { $0.id == sortAssessmentID }) {
            return sortAssessmentID
        }
        return defaultSortAssessmentID
    }

    /// 点击列头：同一列切换升/降序，换列时从降序开始。
    private func toggleSort(_ assessmentID: String) {
        if effectiveSortAssessmentID == assessmentID {
            sortAscending.toggle()
        } else {
            sortAssessmentID = assessmentID
            sortAscending = false
        }
    }

    /// 单科考试（只有一科、没有总分项）不显示「全部」「总分」。
    private var isSingleSubjectExam: Bool {
        totalAssessment == nil && subjectAssessments.count <= 1
    }

    private var showsAllChip: Bool { !isSingleSubjectExam }

    private var selectedAssessment: AssessmentSummary? {
        if let selectedAssessmentID {
            return assessments.first { $0.id == selectedAssessmentID }
        }
        return showsAllChip ? nil : assessments.first
    }

    /// 「全部」时优先展示总分项的统计。
    private var overviewAssessment: AssessmentSummary? {
        selectedAssessment ?? totalAssessment
    }

    /// 分布/趋势使用的测验项：当前选中的项；「全部」时用总分项，没有总分时用第一科。
    private var analysisAssessment: AssessmentSummary? {
        selectedAssessment ?? totalAssessment ?? subjectAssessments.first
    }

    private var students: [ClassGradebookStudent] {
        gradebook?.students ?? []
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                overviewCard
                tabPicker
                tabContent
            }
            .frame(maxWidth: 860)
            .frame(maxWidth: .infinity, alignment: .top)
            .padding(.horizontal, 20)
            .padding(.vertical, 18)
            .padding(.bottom, 28)
        }
        .background(AppTheme.background.ignoresSafeArea())
        .scrollIndicators(.hidden)
        .navigationTitle(exam.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { archiveToolbar }
        .sheet(item: $editingGrade) { context in
            GradeScoreEditorView(context: context, onSave: { edit in
                try viewModel.saveGradeScore(edit)
            }, onDelete: { assessmentID, studentID, expectedUpdatedAt in
                try viewModel.deleteGradeScore(assessmentID: assessmentID, studentID: studentID, expectedUpdatedAt: expectedUpdatedAt)
            })
        }
        .confirmationDialog(
            archiveConfirmationTitle,
            isPresented: Binding(
                get: { assessmentToArchive != nil },
                set: { if !$0 { assessmentToArchive = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let assessmentToArchive {
                Button("归档测验项") {
                    do { try viewModel.setAssessmentArchived(assessmentToArchive, isArchived: true) }
                    catch { errorMessage = "无法归档测验项。\n\(error.localizedDescription)" }
                    self.assessmentToArchive = nil
                }
            }
            Button("取消", role: .cancel) { assessmentToArchive = nil }
        } message: {
            Text("成绩会保留在归档记录中；归档后不再显示在成绩册和导出结果里。")
        }
        .alert("操作失败", isPresented: Binding(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } }
        )) {
            Button("确定", role: .cancel) { errorMessage = nil }
        } message: {
            Text(errorMessage ?? "请求的操作无法完成。")
        }
    }

    // MARK: - 榜单 / 分布 / 趋势

    private var tabPicker: some View {
        Picker("", selection: $tab) {
            Text("榜单").tag(ExamDetailTab.ranking)
            Text("分布").tag(ExamDetailTab.distribution)
            Text("趋势").tag(ExamDetailTab.trend)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .accessibilityLabel("考试详情视图")
    }

    @ViewBuilder
    private var tabContent: some View {
        switch tab {
        case .ranking:
            chipRow
            if let selectedAssessment {
                subjectRanking(selectedAssessment)
            } else {
                allAssessmentsTable
            }
        case .distribution:
            if let assessment = analysisAssessment {
                distributionView(for: assessment)
            } else {
                analysisEmptyState
            }
        case .trend:
            if let assessment = analysisAssessment {
                trendView(for: assessment)
            } else {
                analysisEmptyState
            }
        }
    }

    private var analysisEmptyState: some View {
        AppCard {
            Text("这场考试还没有成绩数据。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 18)
        }
    }

    // MARK: - 分布

    private func distributionView(for assessment: AssessmentSummary) -> some View {
        let stats = GradeStatsService.stats(for: assessment, students: students)
        let scores = GradeStatsService.scores(for: assessment, students: students)
        let passLine = assessment.maximumScore * 0.6
        let excellentLine = assessment.maximumScore * 0.85
        let excellentCount = scores.filter { $0 >= excellentLine }.count
        let passCount = scores.filter { $0 >= passLine }.count
        let lowCount = scores.filter { $0 < passLine }.count
        let subjectTitle = assessment.subject ?? assessment.title

        return AppCard {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("\(subjectTitle) · 分数分布")
                        .font(.headline.weight(.semibold))
                    if stats.base > 0 {
                        Text("优秀 \(excellentCount) 人 · 及格 \(passCount) 人（含优秀）· 低分 \(lowCount) 人（基数 \(stats.base)）")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                if stats.base == 0 {
                    Text("这场考试还没有可统计的分数")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 18)
                } else {
                    Chart(stats.bands) { band in
                        BarMark(
                            x: .value("分段", band.label),
                            y: .value("人数", band.count)
                        )
                        .foregroundStyle(AppTheme.accent.opacity(barOpacity(for: band.id)))
                        .cornerRadius(4)
                    }
                    .frame(height: 200)
                    .chartYAxis {
                        AxisMarks(position: .leading) { value in
                            AxisGridLine()
                            AxisTick()
                            AxisValueLabel {
                                if let count = value.as(Int.self) {
                                    Text("\(count)")
                                }
                            }
                        }
                    }
                    .chartXSelection(value: $selectedBandID)
                    .accessibilityLabel("\(subjectTitle)分数分布柱状图")

                    if let selectedBandID,
                       let band = stats.bands.first(where: { $0.id == selectedBandID }) {
                        Divider()
                        bandStudentList(band: band, assessment: assessment)
                    } else {
                        Text("点按柱子查看该分段学生")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private func barOpacity(for bandID: String) -> Double {
        guard let selectedBandID else { return 1 }
        return selectedBandID == bandID ? 1 : 0.35
    }

    private func bandStudentList(band: GradeScoreBand, assessment: AssessmentSummary) -> some View {
        let rows = bandStudents(for: assessment, bandID: band.id)
        let visibleRows = Array(rows.prefix(20))
        let remainingCount = rows.count - visibleRows.count

        return VStack(alignment: .leading, spacing: 0) {
            Text("\(band.label) · \(rows.count) 人")
                .font(.subheadline.weight(.semibold))
                .padding(.bottom, 4)

            ForEach(visibleRows) { row in
                HStack(spacing: 12) {
                    Text(row.student.name)
                        .font(.subheadline)
                        .foregroundStyle(.primary)
                    Spacer(minLength: 8)
                    Text(formattedScore(row.score))
                        .font(.subheadline.weight(.semibold))
                        .monospacedDigit()
                        .foregroundStyle(.primary)
                }
                .padding(.vertical, 7)
                Divider()
            }

            if remainingCount > 0 {
                Text("还有 \(remainingCount) 人")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(.top, 6)
            }
        }
    }

    /// 该分段内的已评分学生，按分数降序；分段口径与 `GradeStatsService` 一致。
    private func bandStudents(for assessment: AssessmentSummary, bandID: String) -> [DistributionStudentRow] {
        students.compactMap { row -> DistributionStudentRow? in
            guard let cell = row.scores.first(where: { $0.assessmentID == assessment.id }),
                  cell.scoreStatus == .scored,
                  let score = cell.scoreValue,
                  GradeStatsService.bandID(for: score, maximumScore: assessment.maximumScore) == bandID else {
                return nil
            }
            return DistributionStudentRow(student: row.student, score: score)
        }
        .sorted { $0.score > $1.score }
    }

    // MARK: - 趋势

    private func trendView(for assessment: AssessmentSummary) -> some View {
        let subjectKey = assessment.subject ?? assessment.title
        let points = gradebook.map { GradeTrendService.points(gradebook: $0, subject: subjectKey) } ?? []
        let baseline = previousSubjectAssessment(before: assessment)
        let deltas: [GradeRankDelta] = {
            guard let gradebook, let baseline else { return [] }
            return GradeTrendService.deltas(gradebook: gradebook, current: assessment, baseline: baseline)
        }()

        return AppCard {
            VStack(alignment: .leading, spacing: 14) {
                Text("\(subjectKey) · 均分趋势")
                    .font(.headline.weight(.semibold))

                if points.isEmpty {
                    Text("这场考试还没有可统计的分数")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 18)
                } else {
                    Chart(points) { point in
                        LineMark(
                            x: .value("考试", point.examTitle),
                            y: .value("均分", point.average)
                        )
                        .foregroundStyle(AppTheme.accent)

                        PointMark(
                            x: .value("考试", point.examTitle),
                            y: .value("均分", point.average)
                        )
                        .foregroundStyle(AppTheme.accent)
                    }
                    .frame(height: 200)
                    .chartYAxis {
                        AxisMarks(position: .leading)
                    }
                    .accessibilityLabel("\(subjectKey)历次考试均分趋势图")
                }

                Divider()

                Text("进退步榜")
                    .font(.headline.weight(.semibold))

                if baseline == nil {
                    Text("暂无基准考试")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                } else if deltas.isEmpty {
                    Text("暂无可比较的班名次")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                } else {
                    VStack(spacing: 0) {
                        ForEach(deltas) { delta in
                            deltaRow(delta)
                            Divider()
                        }
                    }
                }
            }
        }
    }

    private func previousSubjectAssessment(before assessment: AssessmentSummary) -> AssessmentSummary? {
        guard let gradebook else { return nil }
        let subjectKey = assessment.subject ?? assessment.title
        let matchingAssessments = GradeTrendService.subjectAssessments(gradebook: gradebook, subject: subjectKey)
        guard let index = matchingAssessments.firstIndex(where: { $0.id == assessment.id }), index > 0 else {
            return nil
        }
        return matchingAssessments[index - 1]
    }

    private func deltaRow(_ delta: GradeRankDelta) -> some View {
        HStack(spacing: 10) {
            Text(delta.name)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.primary)
            Spacer(minLength: 8)
            Text(deltaLabel(delta.delta))
                .font(.subheadline.weight(.bold))
                .monospacedDigit()
                .foregroundStyle(deltaColor(delta.delta))
            Text("班名次 \(delta.currentRank)")
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 76, alignment: .trailing)
        }
        .padding(.vertical, 8)
        .accessibilityElement(children: .combine)
    }

    private func deltaLabel(_ delta: Int) -> String {
        if delta > 0 { return "▲\(delta)" }
        if delta < 0 { return "▼\(abs(delta))" }
        return "—"
    }

    private func deltaColor(_ delta: Int) -> Color {
        if delta > 0 { return AppTheme.success }
        if delta < 0 { return AppTheme.danger }
        return .secondary
    }

    // MARK: - 概览

    private var overviewCard: some View {
        let stats = overviewAssessment.map { GradeStatsService.stats(for: $0, students: students) }
        return AppCard {
            VStack(alignment: .leading, spacing: 14) {
                Text(overviewHeaderText)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)

                HStack(spacing: 10) {
                    statBlock("均分", value: stats?.average.map { formattedAverage($0) } ?? "—")
                    statBlock("最高", value: stats?.highest.map { formattedScore($0) } ?? "—")
                    statBlock("最低", value: stats?.lowest.map { formattedScore($0) } ?? "—")
                    statBlock("及格率", value: stats?.passRate.map { "\(Int(($0 * 100).rounded()))%" } ?? "—")
                }

                Text(exclusionSummary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var overviewHeaderText: String {
        let className = viewModel.selectedClass?.name ?? gradebook?.schoolClass.name ?? "当前班级"
        return [shortExamDate(exam.examDate), className, "\(subjectAssessments.count) 个学科"].joined(separator: " · ")
    }

    private var exclusionSummary: String {
        guard let assessment = overviewAssessment else { return "统计基数 —" }
        let stats = GradeStatsService.stats(for: assessment, students: students)
        var excluded: [String] = []
        for status in [ScoreStatus.absent, .exempt, .unscanned, .excluded] {
            let count = students.reduce(0) { partial, student in
                let cellStatus = student.scores.first { $0.assessmentID == assessment.id }?.scoreStatus
                return partial + (cellStatus == status ? 1 : 0)
            }
            if count > 0 {
                excluded.append("\(status.displayName) \(count) 人")
            }
        }
        guard !excluded.isEmpty else { return "统计基数 \(stats.base) 人" }
        return "统计基数 \(stats.base) 人，不含 " + excluded.joined(separator: " · ")
    }

    private func statBlock(_ title: String, value: String) -> some View {
        VStack(spacing: 4) {
            Text(value)
                .font(.title3.weight(.bold))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 10)
        .background(AppTheme.secondarySurface.opacity(0.6), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    // MARK: - 学科切换

    @ViewBuilder
    private var chipRow: some View {
        if !isSingleSubjectExam && !assessments.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    if showsAllChip {
                        chip("全部", isSelected: selectedAssessmentID == nil) {
                            selectedAssessmentID = nil
                        }
                    }
                    if let totalAssessment {
                        chip("总分", isSelected: selectedAssessmentID == totalAssessment.id) {
                            selectedAssessmentID = totalAssessment.id
                        }
                    }
                    ForEach(subjectAssessments) { assessment in
                        chip(assessment.subject ?? assessment.title, isSelected: selectedAssessmentID == assessment.id) {
                            selectedAssessmentID = assessment.id
                        }
                    }
                }
                .padding(.vertical, 2)
            }
        }
    }

    private func chip(_ title: String, isSelected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(isSelected ? Color.white : AppTheme.accent)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(isSelected ? AppTheme.accent : AppTheme.accent.opacity(0.10), in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    // MARK: - 单科榜

    private func subjectRanking(_ assessment: AssessmentSummary) -> some View {
        let rows = rankedStudents(for: assessment)
        return AppCard {
            if rows.isEmpty {
                Text("这场考试还没有可显示的学生成绩。")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 18)
            } else {
                VStack(spacing: 0) {
                    rankingHeader
                    Divider()
                    ForEach(rows) { row in
                        rankingRow(row, assessment: assessment)
                        Divider()
                    }
                }
            }
        }
    }

    private var rankingHeader: some View {
        HStack(spacing: 8) {
            Text("名次").frame(width: 40, alignment: .center)
            Text("学生").frame(maxWidth: .infinity, alignment: .leading)
            Text("分数").frame(width: 64, alignment: .trailing)
            Text("班·校名次").frame(width: 130, alignment: .trailing)
        }
        .font(.caption.weight(.bold))
        .foregroundStyle(.secondary)
        .padding(.vertical, 10)
    }

    private func rankedStudents(for assessment: AssessmentSummary) -> [RankedStudentRow] {
        var scored: [RankedStudentRow] = []
        var others: [RankedStudentRow] = []
        for student in students {
            let cell = student.scores.first { $0.assessmentID == assessment.id }
                ?? GradebookCell(assessmentID: assessment.id, scoreValue: nil, scoreStatus: nil)
            if cell.scoreStatus == .scored, cell.scoreValue != nil {
                scored.append(RankedStudentRow(student: student.student, cell: cell, rank: nil))
            } else {
                others.append(RankedStudentRow(student: student.student, cell: cell, rank: nil))
            }
        }
        scored.sort { ($0.cell.scoreValue ?? 0) > ($1.cell.scoreValue ?? 0) }
        let ranked = scored.enumerated().map { index, row in
            RankedStudentRow(student: row.student, cell: row.cell, rank: index + 1)
        }
        others.sort { lhs, rhs in
            let lhsOrder = statusOrder(lhs.cell.scoreStatus)
            let rhsOrder = statusOrder(rhs.cell.scoreStatus)
            if lhsOrder != rhsOrder { return lhsOrder < rhsOrder }
            return lhs.student.name.localizedStandardCompare(rhs.student.name) == .orderedAscending
        }
        return ranked + others
    }

    private func statusOrder(_ status: ScoreStatus?) -> Int {
        switch status ?? .unscored {
        case .absent: 0
        case .exempt: 1
        case .unscanned: 2
        case .excluded: 3
        case .unscored: 4
        case .scored: -1
        }
    }

    private func rankingRow(_ row: RankedStudentRow, assessment: AssessmentSummary) -> some View {
        Button {
            editingGrade = GradeEditContext(student: row.student, assessment: assessment, cell: row.cell)
        } label: {
            HStack(alignment: .top, spacing: 8) {
                rankBadge(row.rank)
                    .frame(width: 40)

                VStack(alignment: .leading, spacing: 5) {
                    Text(row.student.name)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                    if let comment = ValueNormalizer.optionalText(row.cell.comment) {
                        Text(comment)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(AppTheme.secondarySurface.opacity(0.7), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Text(scoreLabel(for: row.cell))
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(scoreColor(for: row.cell))
                    .frame(width: 64, alignment: .trailing)

                Text(ranksLabel(for: row.cell))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.trailing)
                    .frame(width: 130, alignment: .trailing)
            }
            .padding(.vertical, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("编辑\(row.student.name)的\(assessment.subject ?? assessment.title)成绩")
    }

    @ViewBuilder
    private func rankBadge(_ rank: Int?) -> some View {
        if let rank {
            Text("\(rank)")
                .font(.caption.weight(.bold))
                .monospacedDigit()
                .foregroundStyle(rank <= 3 ? Color.white : Color.secondary)
                .frame(width: 26, height: 26)
                .background(rank <= 3 ? medalColor(rank) : Color.clear, in: Circle())
        } else {
            Text("—")
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 26, height: 26)
        }
    }

    private func medalColor(_ rank: Int) -> Color {
        switch rank {
        case 1: Color(red: 0.78, green: 0.60, blue: 0.13)
        case 2: Color(red: 0.60, green: 0.62, blue: 0.66)
        default: Color(red: 0.72, green: 0.45, blue: 0.22)
        }
    }

    private func scoreLabel(for cell: GradebookCell) -> String {
        guard let status = cell.scoreStatus, status != .unscored else { return "—" }
        if status == .scored {
            return cell.scoreValue.map { formattedScore($0) } ?? "—"
        }
        return status.displayName
    }

    private func scoreColor(for cell: GradebookCell) -> Color {
        guard let status = cell.scoreStatus, status != .unscored else { return .secondary }
        return status == .scored ? .primary : AppTheme.warning
    }

    private func ranksLabel(for cell: GradebookCell) -> String {
        let ranks = formattedRanks(
            classRank: cell.classRank,
            schoolRank: cell.schoolRank,
            classRankScope: cell.classRankScope,
            schoolRankScope: cell.schoolRankScope
        )
        return ranks.isEmpty ? "—" : ranks
    }

    // MARK: - 全部（矩阵）

    @ViewBuilder
    private var allAssessmentsTable: some View {
        if let gradebook, !assessments.isEmpty {
            gradebookTable(gradebook, assessments: assessments)
        } else {
            AppCard {
                Text("这场考试还没有成绩数据。")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
            }
        }
    }

    private func gradebookTable(_ gradebook: ClassGradebook, assessments: [AssessmentSummary]) -> some View {
        let rows = GradeViewModel.sortedStudents(
            gradebook.students,
            by: effectiveSortAssessmentID,
            ascending: sortAscending
        )
        return AppCard {
            // TODO: 固定表头与姓名列（设计稿 #16）
            ScrollView(.horizontal, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 0) {
                    gradebookHeader(assessments)
                    Divider()
                    ForEach(rows) { studentRow in
                        gradebookStudentRow(studentRow, assessments: assessments)
                        Divider()
                    }
                    gradebookSummaryRow(assessments)
                }
                .padding(.horizontal, 2)
            }
        }
    }

    private func gradebookHeader(_ assessments: [AssessmentSummary]) -> some View {
        HStack(spacing: 0) {
            tableHeader("学生", width: 148)
            ForEach(assessments) { assessment in
                assessmentHeader(assessment, title: assessmentColumnTitle(assessment))
            }
        }
    }

    private func assessmentColumnTitle(_ assessment: AssessmentSummary) -> String {
        assessment.subject ?? assessment.title
    }

    private func gradebookStudentRow(_ row: ClassGradebookStudent, assessments: [AssessmentSummary]) -> some View {
        HStack(spacing: 0) {
            Text(row.student.name)
                .font(.subheadline.weight(.semibold))
                .frame(width: 148, alignment: .leading)
            ForEach(assessments) { assessment in
                if let cell = row.scores.first(where: { $0.assessmentID == assessment.id }) {
                    gradebookScoreCell(cell, student: row.student, assessment: assessment)
                }
            }
        }
        .padding(.vertical, 11)
    }

    private func gradebookScoreCell(_ cell: GradebookCell, student: StudentSummary, assessment: AssessmentSummary) -> some View {
        Button {
            editingGrade = GradeEditContext(student: student, assessment: assessment, cell: cell)
        } label: {
            VStack(spacing: 3) {
                Text(cell.displayValue.isEmpty ? "—" : cell.displayValue)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(cell.scoreStatus == .absent || cell.scoreStatus == .exempt ? AppTheme.warning : .primary)
                let ranks = formattedRanks(classRank: cell.classRank, schoolRank: cell.schoolRank, classRankScope: cell.classRankScope, schoolRankScope: cell.schoolRankScope)
                if !ranks.isEmpty {
                    Text(ranks).font(.caption2).foregroundStyle(.secondary)
                }
            }
            .frame(width: 110)
            .frame(minHeight: 42)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("编辑\(student.name)的\(assessment.subject ?? assessment.title)成绩")
    }

    /// 汇总行：总分列显示总分均分，其余列显示该学科均分；左列注明统计基数。
    private func gradebookSummaryRow(_ assessments: [AssessmentSummary]) -> some View {
        let statsByID = Dictionary(uniqueKeysWithValues: assessments.map {
            ($0.id, GradeStatsService.stats(for: $0, students: students))
        })
        let baseStats = statsByID[(totalAssessment ?? subjectAssessments.first)?.id ?? ""]
        let baseText: String = if let baseStats, baseStats.base > 0 {
            "统计基数 \(baseStats.base) 人"
        } else {
            "—"
        }

        return HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 3) {
                Text("汇总")
                    .font(.subheadline.weight(.semibold))
                Text(baseText)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .frame(width: 148, alignment: .leading)

            ForEach(assessments) { assessment in
                let average = statsByID[assessment.id]?.average
                Text(average.map { formattedAverage($0) } ?? "—")
                    .font(.subheadline.weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(.primary)
                    .frame(width: 110)
            }
        }
        .padding(.vertical, 10)
        .background(AppTheme.secondarySurface.opacity(0.6))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("汇总行，\(baseText)")
    }

    private func assessmentHeader(_ assessment: AssessmentSummary, title: String) -> some View {
        let isActive = effectiveSortAssessmentID == assessment.id
        return Button {
            toggleSort(assessment.id)
        } label: {
            HStack(spacing: 3) {
                Text(title)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                if isActive {
                    Text(sortAscending ? "↑" : "↓")
                }
            }
            .font(.caption.weight(.bold))
            .foregroundStyle(isActive ? AppTheme.accent : Color.secondary)
            .multilineTextAlignment(.center)
            .frame(width: 110, height: 40)
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button {
                assessmentToArchive = assessment
            } label: {
                Label("归档此测验项", systemImage: "archivebox")
            }
        }
        .accessibilityLabel("\(assessment.examTitle ?? "") \(title)，点击按此列排序")
        .accessibilityValue(isActive ? (sortAscending ? "升序" : "降序") : "未排序")
        .accessibilityIdentifier("grade-column-sort-\(assessment.id)")
    }

    private func tableHeader(_ text: String, width: CGFloat) -> some View {
        Text(text)
            .font(.caption.weight(.bold))
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .frame(width: width, height: 40)
    }

    // MARK: - 工具栏与格式化

    @ToolbarContentBuilder
    private var archiveToolbar: some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) {
            Menu {
                if let selectedAssessment {
                    Button {
                        assessmentToArchive = selectedAssessment
                    } label: {
                        Label("归档此测验项", systemImage: "archivebox")
                    }
                } else if assessments.isEmpty {
                    Text("暂无测验项")
                } else {
                    Menu("归档测验项") {
                        ForEach(assessments) { assessment in
                            Button(assessment.subject ?? assessment.title) {
                                assessmentToArchive = assessment
                            }
                        }
                    }
                }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .accessibilityLabel("考试操作")
        }
    }

    private var archiveConfirmationTitle: String {
        guard let assessmentToArchive else { return "确认操作" }
        return "归档“\(assessmentToArchive.examTitle ?? exam.title) · \(assessmentToArchive.subject ?? assessmentToArchive.title)”？"
    }

    private func shortExamDate(_ date: String?) -> String {
        guard let date = ValueNormalizer.optionalText(date) else { return "—" }
        let parts = date.split(whereSeparator: { $0 == "-" || $0 == "/" })
        guard parts.count >= 3 else { return date }
        return "\(parts[parts.count - 2])/\(parts[parts.count - 1])"
    }

    private func formattedScore(_ value: Double) -> String {
        value.rounded() == value ? String(Int(value)) : String(value)
    }

    private func formattedAverage(_ value: Double) -> String {
        let rounded = (value * 10).rounded() / 10
        return rounded.rounded() == rounded ? String(Int(rounded)) : String(format: "%.1f", rounded)
    }

    private func formattedRanks(classRank: Int?, schoolRank: Int?, classRankScope: GradeRankScope, schoolRankScope: GradeRankScope) -> String {
        var labels: [String] = []
        if let classRank {
            labels.append("班\(classRankScope.displayName) \(classRank)")
        }
        if let schoolRank {
            labels.append("校\(schoolRankScope.displayName) \(schoolRank)")
        }
        return labels.joined(separator: " · ")
    }
}

private struct GradeEditContext: Identifiable {
    let student: StudentSummary
    let assessment: AssessmentSummary
    let cell: GradebookCell

    var id: String { "\(assessment.id):\(student.id)" }
}

private struct GradeScoreEditorView: View {
    @Environment(\.dismiss) private var dismiss
    let context: GradeEditContext
    let onSave: (GradeScoreEdit) throws -> Void
    let onDelete: (String, String, String?) throws -> Void

    @State private var scoreText: String
    @State private var scoreStatus: ScoreStatus
    @State private var commentText: String
    @State private var classRankText: String
    @State private var schoolRankText: String
    @State private var classRankScope: GradeRankScope
    @State private var schoolRankScope: GradeRankScope
    @State private var isEditingRanks = false
    @State private var errorMessage: String?
    @State private var isShowingDeleteConfirmation = false
    @State private var isShowingClearScoreConfirmation = false
    @State private var pendingClearScoreText = ""

    init(
        context: GradeEditContext,
        onSave: @escaping (GradeScoreEdit) throws -> Void,
        onDelete: @escaping (String, String, String?) throws -> Void
    ) {
        self.context = context
        self.onSave = onSave
        self.onDelete = onDelete
        _scoreText = State(initialValue: context.cell.scoreValue.map(Self.formatScore) ?? "")
        _scoreStatus = State(initialValue: context.cell.scoreStatus ?? (context.cell.scoreValue == nil ? .unscored : .scored))
        _commentText = State(initialValue: context.cell.comment ?? "")
        _classRankText = State(initialValue: context.cell.classRank.map { String($0) } ?? "")
        _schoolRankText = State(initialValue: context.cell.schoolRank.map { String($0) } ?? "")
        _classRankScope = State(initialValue: context.cell.classRankScope)
        _schoolRankScope = State(initialValue: context.cell.schoolRankScope)
    }

    private var subjectTitle: String { context.assessment.subject ?? context.assessment.title }

    var body: some View {
        NavigationStack {
            Form {
                Section("成绩记录") {
                    LabeledContent("学生", value: context.student.name)
                    LabeledContent("测验", value: context.assessment.examTitle ?? context.assessment.title)
                    LabeledContent("学科", value: subjectTitle)
                }

                Section("成绩") {
                    Picker("状态", selection: $scoreStatus) {
                        ForEach(ScoreStatus.allCases, id: \.self) { status in
                            Text(status.displayName).tag(status)
                        }
                    }
                    TextField("分数", text: $scoreText)
                        .keyboardType(.decimalPad)
                        .disabled(scoreStatus != .scored)
                        .foregroundStyle(scoreStatus == .scored ? Color.primary : Color.secondary)
                    if scoreStatus != .scored {
                        Text("当前状态：\(scoreStatus.displayName)")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }

                Section("名次") {
                    if isEditingRanks {
                        Text("手动名次不会改变其他学生的名次。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        TextField("班名次（可留空）", text: $classRankText)
                            .keyboardType(.numberPad)
                        Picker("班名次范围", selection: $classRankScope) {
                            ForEach(GradeRankScope.allCases, id: \.self) { scope in
                                Text(scope.displayName).tag(scope)
                            }
                        }
                        TextField("校名次（可留空）", text: $schoolRankText)
                            .keyboardType(.numberPad)
                        Picker("校名次范围", selection: $schoolRankScope) {
                            ForEach(GradeRankScope.allCases, id: \.self) { scope in
                                Text(scope.displayName).tag(scope)
                            }
                        }
                        Button("收起手动输入") {
                            isEditingRanks = false
                        }
                    } else {
                        HStack {
                            Text("班名次")
                            Spacer()
                            readOnlyRankValue(classRankText)
                            Button("手动覆盖") {
                                isEditingRanks = true
                            }
                            .font(.footnote)
                        }
                        Picker("班名次范围", selection: $classRankScope) {
                            ForEach(GradeRankScope.allCases, id: \.self) { scope in
                                Text(scope.displayName).tag(scope)
                            }
                        }
                        HStack {
                            Text("校名次")
                            Spacer()
                            readOnlyRankValue(schoolRankText)
                        }
                        Picker("校名次范围", selection: $schoolRankScope) {
                            ForEach(GradeRankScope.allCases, id: \.self) { scope in
                                Text(scope.displayName).tag(scope)
                            }
                        }
                    }
                }

                Section("评语") {
                    TextField("评语（可选）", text: $commentText, axis: .vertical)
                        .lineLimit(3...6)
                        .onChange(of: commentText) { _, newValue in
                            if newValue.count > 200 {
                                commentText = String(newValue.prefix(200))
                            }
                        }
                    Text("\(commentText.count) / 200")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }

                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .font(.footnote)
                            .foregroundStyle(AppTheme.warning)
                    }
                }

                if context.cell.updatedAt != nil {
                    Section {
                        Button("删除这条成绩", role: .destructive) {
                            isShowingDeleteConfirmation = true
                        }
                    }
                }
            }
            .navigationTitle("编辑成绩")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存", action: saveGrade).bold()
                }
            }
            .alert("无法保存成绩", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
                Button("确定", role: .cancel) { errorMessage = nil }
            } message: {
                Text(errorMessage ?? "请检查输入内容。")
            }
            .confirmationDialog("删除这条成绩？", isPresented: $isShowingDeleteConfirmation, titleVisibility: .visible) {
                Button("删除成绩", role: .destructive, action: deleteGrade)
                Button("取消", role: .cancel) {}
            } message: {
                Text("删除后会从成绩册中移除，操作记录仍会保留。")
            }
        }
        .alert("保存后将清除原分数 \(pendingClearScoreText)。", isPresented: $isShowingClearScoreConfirmation) {
            Button("取消", role: .cancel) {}
            Button("保存", role: .destructive, action: performSave)
        } message: {
            Text("当前状态为“\(scoreStatus.displayName)”，分数将不再保留。")
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private func readOnlyRankValue(_ text: String) -> some View {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return Text(value.isEmpty ? "—" : value)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(AppTheme.secondarySurface.opacity(0.6), in: RoundedRectangle(cornerRadius: 6))
    }

    private func saveGrade() {
        if scoreStatus != .scored {
            let normalizedScore = scoreText.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: ",", with: ".")
            if !normalizedScore.isEmpty,
               let value = Double(normalizedScore), value.isFinite, value >= 0 {
                pendingClearScoreText = Self.formatScore(value)
                isShowingClearScoreConfirmation = true
                return
            }
        }
        performSave()
    }

    private func performSave() {
        let scoreValue: Double?
        if scoreStatus == .scored {
            let normalizedScore = scoreText.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: ",", with: ".")
            guard let value = Double(normalizedScore), value.isFinite, value >= 0 else {
                errorMessage = "分数必须是有效的非负数字。"
                return
            }
            scoreValue = value
        } else {
            scoreValue = nil
        }

        guard isValidOptionalRank(classRankText), isValidOptionalRank(schoolRankText) else {
            errorMessage = "班名次和校名次必须是正整数，或留空。"
            return
        }
        let classRank = parseOptionalRank(classRankText)
        let schoolRank = parseOptionalRank(schoolRankText)

        let edit = GradeScoreEdit(
            assessmentID: context.assessment.id,
            studentID: context.student.id,
            scoreValue: scoreValue,
            scoreStatus: scoreStatus,
            comment: commentText,
            classRank: classRank,
            schoolRank: schoolRank,
            classRankScope: classRankScope,
            schoolRankScope: schoolRankScope,
            expectedUpdatedAt: context.cell.updatedAt
        )
        do {
            try onSave(edit)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func deleteGrade() {
        do {
            try onDelete(context.assessment.id, context.student.id, context.cell.updatedAt)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func parseOptionalRank(_ text: String) -> Int? {
        let token = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else { return nil }
        return Int(token)
    }

    private func isValidOptionalRank(_ text: String) -> Bool {
        let token = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else { return true }
        guard let rank = Int(token) else { return false }
        return rank > 0
    }

    private static func formatScore(_ value: Double) -> String {
        value.rounded() == value ? String(Int(value)) : String(value)
    }
}

private struct GradeShareSheet: UIViewControllerRepresentable {
    let fileURL: URL

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(
            activityItems: [fileURL],
            applicationActivities: nil
        )

        if let popover = controller.popoverPresentationController {
            controller.loadViewIfNeeded()
            popover.sourceView = controller.view
            popover.sourceRect = CGRect(
                x: controller.view.bounds.midX,
                y: controller.view.bounds.midY,
                width: 0,
                height: 0
            )
            popover.permittedArrowDirections = []
        }
        return controller
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

private struct GradeImportSetupView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var viewModel: GradeViewModel
    let onWorkbook: (GradeWorkbookProposal, String, String) -> Void

    @State private var classID: String
    @State private var title = ""
    @State private var isShowingFileImporter = false
    @State private var errorMessage: String?

    init(viewModel: GradeViewModel, onWorkbook: @escaping (GradeWorkbookProposal, String, String) -> Void) {
        self.viewModel = viewModel
        self.onWorkbook = onWorkbook
        _classID = State(initialValue: viewModel.selectedClassID)
    }

    private var selectedClass: SchoolClassSummary? { viewModel.classes.first { $0.id == classID } }

    var body: some View {
        NavigationStack {
            Form {
                Section("导入范围") {
                    Picker("班级", selection: $classID) {
                        ForEach(viewModel.classes) { schoolClass in
                            let year = ValueNormalizer.optionalText(schoolClass.schoolYear)
                            Text(year.map { "\(schoolClass.name)（\($0)）" } ?? schoolClass.name).tag(schoolClass.id)
                        }
                    }
                }

                Section("考试信息") {
                    TextField("考试名称（需手动填写）", text: $title)
                    Text("文件名和表格标题只作参考，不会自动成为考试名称。")
                        .font(.footnote).foregroundStyle(.secondary)
                }

                Section {
                    Button {
                        isShowingFileImporter = true
                    } label: {
                        Label("选择成绩 CSV / XLSX", systemImage: "tablecells.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .disabled(selectedClass == nil || ValueNormalizer.optionalText(title) == nil)
                } footer: {
                    Text("系统会自动识别表格、学科、列和班级内的学生姓名；无法明确匹配的行会跳过并列出。")
                }
            }
            .navigationTitle("导入成绩")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear {
                // 从其他入口打开时 selectedClassID 可能尚未就绪，兜底选当前班级或第一个班级。
                if classID.isEmpty {
                    viewModel.load()
                    classID = viewModel.selectedClassID.isEmpty ? (viewModel.classes.first?.id ?? "") : viewModel.selectedClassID
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
            }
            .fileImporter(isPresented: $isShowingFileImporter, allowedContentTypes: [.commaSeparatedText, .spreadsheet], allowsMultipleSelection: false) { result in
                handleFile(result)
            }
            .alert("无法预览成绩", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
                Button("确定", role: .cancel) { errorMessage = nil }
            } message: {
                Text(errorMessage ?? "请求的操作无法完成。")
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private func handleFile(_ result: Result<[URL], Error>) {
        guard case .success(let urls) = result, let url = urls.first else {
            if case .failure = result { errorMessage = "所选文件无法读取。" }
            return
        }
        do {
            let proposal = try viewModel.inspectGradeWorkbook(url: url)
            onWorkbook(proposal, classID, title)
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}