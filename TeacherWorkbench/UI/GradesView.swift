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
    @State private var editingGrade: GradeEditContext?
    @State private var assessmentToArchive: AssessmentSummary?
    @State private var assessmentToDelete: AssessmentSummary?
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
                        gradebookContent(gradebook)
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
                    Button {
                        if viewModel.classes.isEmpty {
                            errorMessage = "请先切换到“学生”页导入班级名单。成绩导入只会匹配已有学生，不会自动创建学生档案。"
                        } else {
                            isShowingImportSetup = true
                        }
                    } label: {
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
            .sheet(item: $editingGrade) { context in
                GradeScoreEditorView(context: context, onSave: { edit in
                    try viewModel.saveGradeScore(edit)
                }, onDelete: { assessmentID, studentID, expectedUpdatedAt in
                    try viewModel.deleteGradeScore(assessmentID: assessmentID, studentID: studentID, expectedUpdatedAt: expectedUpdatedAt)
                })
            }
            .confirmationDialog(
                assessmentConfirmationTitle,
                isPresented: Binding(
                    get: { assessmentToArchive != nil || assessmentToDelete != nil },
                    set: { if !$0 { assessmentToArchive = nil; assessmentToDelete = nil } }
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
                Button("取消", role: .cancel) { assessmentToArchive = nil; assessmentToDelete = nil }
            } message: {
                if assessmentToDelete != nil {
                    Text("此操作会永久删除该学科测验项和全部学生成绩；同一场考试的其他学科项会保留，操作记录会保留且成绩内容会清除。")
                } else {
                    Text("成绩会保留在归档记录中；归档后不再显示在成绩册和导出结果里。")
                }
            }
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

    private func gradebookContent(_ gradebook: ClassGradebook) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .bottom) {
                SectionHeading(gradebook.schoolClass.name, subtitle: gradebook.assessments.isEmpty ? "还没有测验" : String(gradebook.assessments.count) + " 次测验")
                Spacer(minLength: 8)
                if !gradebook.students.isEmpty {
                    Text("\(gradebook.students.count) 人")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(AppTheme.accent)
                }
            }

            if gradebook.assessments.isEmpty {
                emptyState
            } else {
                gradebookTable(gradebook)
            }
        }
    }

    private func gradebookTable(_ gradebook: ClassGradebook) -> some View {
        AppCard {
            ScrollView(.horizontal, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 0) {
                    gradebookHeader(gradebook.assessments)
                    Divider()
                    ForEach(gradebook.students) { studentRow in
                        gradebookStudentRow(studentRow, assessments: gradebook.assessments)
                        Divider()
                    }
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
        let subject = assessment.subject ?? assessment.title
        let exam = assessment.examTitle.map { "\($0)\n" } ?? ""
        return "\(exam)\(subject)"
    }

    private func gradebookStudentRow(_ row: ClassGradebookStudent, assessments: [AssessmentSummary]) -> some View {
        HStack(spacing: 0) {
            Text(row.student.name)
                .font(.subheadline.weight(.semibold))
                .frame(width: 148, alignment: .leading)
            ForEach(row.scores, id: \.assessmentID) { cell in
                if let assessment = assessments.first(where: { $0.id == cell.assessmentID }) {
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

    private var assessmentConfirmationTitle: String {
        if let assessmentToDelete {
            return "永久删除“\(assessmentToDelete.examTitle ?? "未命名考试") · \(assessmentToDelete.subject ?? assessmentToDelete.title)”？"
        }
        if let assessmentToArchive {
            return "归档“\(assessmentToArchive.examTitle ?? "") · \(assessmentToArchive.title)”？"
        }
        return "确认操作"
    }

    private var operationAlertTitle: String {
        errorMessage == nil ? "删除完成" : "操作失败"
    }

    private func assessmentHeader(_ assessment: AssessmentSummary, title: String) -> some View {
        Menu {
            Button {
                assessmentToArchive = assessment
            } label: {
                Label("归档此测验项", systemImage: "archivebox")
            }
        } label: {
            Text(title)
                .font(.caption.weight(.bold))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(width: 110, height: 40)
        }
        .accessibilityLabel("\(assessment.examTitle ?? "") \(assessment.subject ?? assessment.title)，管理测验项")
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

    private func tableHeader(_ text: String, width: CGFloat) -> some View {
        Text(text)
            .font(.caption.weight(.bold))
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .frame(width: width, height: 40)
    }

    private func classOptionTitle(_ schoolClass: SchoolClassSummary) -> String {
        guard let schoolYear = ValueNormalizer.optionalText(schoolClass.schoolYear) else { return schoolClass.name }
        return "\(schoolClass.name)（\(schoolYear)）"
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

    private func gradeImportSummary(_ result: GradeImportResult) -> String {
        var summary = "涉及 " + String(result.assessmentIDs.count) + " 个测验项；新增成绩 " + String(result.insertedCount) + " 条，更新 " + String(result.updatedCount) + " 条，空白跳过 " + String(result.skippedCount) + " 条，拒绝 " + String(result.rejectedCount) + " 条记录。"
        if !result.reviewedRowNumbers.isEmpty {
            summary += "需复核行：" + result.reviewedRowNumbers.map(String.init).joined(separator: "、") + "。"
        }
        return summary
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
    @State private var classRankText: String
    @State private var schoolRankText: String
    @State private var classRankScope: GradeRankScope
    @State private var schoolRankScope: GradeRankScope
    @State private var errorMessage: String?
    @State private var isShowingDeleteConfirmation = false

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
                    if scoreStatus == .scored {
                        TextField("分数", text: $scoreText)
                            .keyboardType(.decimalPad)
                    } else {
                        Text("当前状态：\(scoreStatus.displayName)")
                            .foregroundStyle(.secondary)
                    }
                }

                Section("名次") {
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
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private func saveGrade() {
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
