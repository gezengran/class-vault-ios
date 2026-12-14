import SwiftUI

struct GradeImportWizardView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var viewModel: GradeViewModel
    let proposal: GradeWorkbookProposal
    let initialClassID: String
    let onConfirm: (GradeImportCommitPlan) -> Void

    @State private var mapping: GradeImportMappingPlan
    @State private var preview: GradeImportPipelinePreview?
    @State private var errorMessage: String?
    @State private var isShowingConfirmation = false
    @State private var usedSavedLayout = false

    init(
        viewModel: GradeViewModel,
        proposal: GradeWorkbookProposal,
        initialClassID: String,
        initialExamTitle: String,
        onConfirm: @escaping (GradeImportCommitPlan) -> Void
    ) {
        self.viewModel = viewModel
        self.proposal = proposal
        self.initialClassID = initialClassID
        self.onConfirm = onConfirm

        let pipeline = GradeImportPipeline()
        let candidate = proposal.candidates.first
        let worksheet = proposal.workbook.worksheets.first(where: { $0.id == candidate?.selection.worksheetID }) ?? proposal.workbook.worksheets.first
        let bounds = worksheet?.rowBounds
        let headerRow = candidate?.selection.headerRows.lowerBound ?? bounds?.lowerBound ?? 1
        let headerEnd = candidate?.selection.headerRows.upperBound ?? headerRow
        let firstDataRow = candidate?.selection.dataRows.lowerBound ?? max(headerEnd + 1, bounds?.lowerBound ?? headerEnd + 1)
        let lastDataRow = candidate?.selection.dataRows.upperBound ?? max(firstDataRow, bounds?.upperBound ?? firstDataRow)
        let selection = candidate?.selection ?? TableSelection(
            worksheetID: worksheet?.id ?? "",
            headerRows: headerRow...headerEnd,
            dataRows: firstDataRow...lastDataRow
        )
        let metadata = GradeExamMetadata(
            title: ValueNormalizer.optionalText(initialExamTitle) ?? "",
            confirmedClassID: initialClassID,
            confirmedClassName: viewModel.classes.first(where: { $0.id == initialClassID })?.name,
            nameMatchingEnabled: true
        )
        let columns = pipeline.columns(for: selection, in: proposal.workbook)
        var plan = pipeline.proposedMapping(for: selection, in: proposal.workbook, metadata: metadata)
        let sheetName = worksheet?.displayName ?? proposal.workbook.sourceFilename ?? ""
        var reused = false
        let store = GradeImportLayoutStore()
        let signature = GradeImportLayoutStore.signature(sheetName: sheetName, columns: columns)
        if let profile = store.profile(for: signature), profile.headerLabels == columns.map(\.displayLabel) {
            plan = store.applying(profile, to: plan)
            reused = true
        }
        _mapping = State(initialValue: plan)
        _usedSavedLayout = State(initialValue: reused)
    }

    private var pipeline: GradeImportPipeline { GradeImportPipeline() }
    private var sheetName: String {
        proposal.workbook.worksheets.first(where: { $0.id == mapping.selection.worksheetID })?.displayName ?? proposal.workbook.sourceFilename ?? ""
    }
    private var selectedClassName: String { viewModel.classes.first(where: { $0.id == initialClassID })?.name ?? "未选择班级" }
    private var canConfirm: Bool { preview?.commitPlan != nil }
    private var resolvedStudentCount: Int {
        Set(preview?.resolvedRecords.map(\.studentID) ?? []).count
    }
    private var unresolvedCount: Int {
        preview?.excludedRecords.count ?? 0
    }
    private var recognizedSubjects: [String] {
        let records = preview?.normalizedRecords ?? []
        let subjects = records.map { $0.subject }
        let uniqueSubjects = Set(subjects)
        return uniqueSubjects.filter { !$0.isEmpty }.sorted()
    }
    private var plannedWriteCount: Int {
        preview?.commitPlan?.scoreOperations.filter { operation in
            if case .noChange = operation.operation { return operation.classRank != nil || operation.schoolRank != nil }
            return true
        }.count ?? 0
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    sourceCard
                    examCard
                    previewCard
                }
                .frame(maxWidth: 700)
                .frame(maxWidth: .infinity, alignment: .top)
                .padding(18)
            }
            .background(AppTheme.background.ignoresSafeArea())
            .navigationTitle("导入成绩")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("导入成绩") { isShowingConfirmation = true }
                        .bold()
                        .disabled(!canConfirm)
                }
            }
            .confirmationDialog("确认导入成绩？", isPresented: $isShowingConfirmation, titleVisibility: .visible) {
                Button("导入 \(plannedWriteCount) 条成绩或名次") {
                    if let plan = preview?.commitPlan {
                        if let profile = GradeImportLayoutStore().makeProfile(plan: mapping, sheetName: sheetName, columns: preview?.columns ?? []) {
                            GradeImportLayoutStore().save(profile)
                        }
                        onConfirm(plan)
                    }
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("系统会写入能够明确匹配的成绩；未匹配、重名或格式异常的记录会跳过并列入摘要。")
            }
            .alert("无法准备导入", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
                Button("确定", role: .cancel) { errorMessage = nil }
            } message: {
                Text(errorMessage ?? "请检查文件内容。")
            }
            .onAppear(perform: rebuild)
            .onChange(of: mapping) { _, _ in rebuild() }
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
    }

    private var sourceCard: some View {
        AppCard {
            VStack(alignment: .leading, spacing: 7) {
                Label(proposal.workbook.sourceFilename ?? "未命名文件", systemImage: "tablecells")
                    .font(.headline.weight(.semibold))
                Text("班级：\(selectedClassName)")
                    .font(.subheadline)
                if usedSavedLayout {
                    Label("已套用上次确认的列映射（表头一致）", systemImage: "wand.and.stars")
                        .font(.footnote)
                        .foregroundStyle(AppTheme.accent)
                }
                if let candidate = proposal.candidates.first {
                    Text("已自动选择“\(proposal.workbook.worksheets.first(where: { $0.id == candidate.selection.worksheetID })?.displayName ?? "工作表")”；表头第 \(candidate.selection.headerRows.lowerBound)–\(candidate.selection.headerRows.upperBound) 行，数据第 \(candidate.selection.dataRows.lowerBound)–\(candidate.selection.dataRows.upperBound) 行。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Text(candidate.reasons.joined(separator: "；"))
                        .font(.caption)
                        .foregroundStyle(AppTheme.accent)
                } else {
                    Label("没有找到可信的表头和数据区域。", systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(AppTheme.warning)
                }
            }
        }
    }

    private var examCard: some View {
        AppCard {
            VStack(alignment: .leading, spacing: 9) {
                SectionHeading("考试名称", subtitle: "请手动填写；文件名和表格标题只作参考，不会自动写入。")
                TextField("例如：2026 年秋季期中考试", text: $mapping.metadata.title)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityIdentifier("grade-import-exam-title")
            }
        }
    }

    private var previewCard: some View {
        AppCard {
            VStack(alignment: .leading, spacing: 10) {
                SectionHeading("自动检查结果", subtitle: "按姓名、成绩、学科、班名次和校名次识别；只需查看摘要并确认。")
                if let preview {
                    HStack(spacing: 8) {
                        summaryPill("学科", value: String(recognizedSubjects.count))
                        summaryPill("匹配学生", value: String(resolvedStudentCount))
                        summaryPill("可写入", value: String(plannedWriteCount))
                        summaryPill("跳过", value: String(unresolvedCount))
                    }

                    if !recognizedSubjects.isEmpty {
                        Text(recognizedSubjects.joined(separator: "、"))
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(AppTheme.accent)
                    }

                    let issues = Array(preview.issues.prefix(8))
                    if !issues.isEmpty {
                        Divider()
                        Text("需注意的记录")
                            .font(.subheadline.weight(.semibold))
                        ForEach(issues) { issue in
                            Label(issue.message, systemImage: issue.isBlocking ? "exclamationmark.triangle.fill" : "info.circle.fill")
                                .font(.caption)
                                .foregroundStyle(issue.isBlocking ? AppTheme.warning : .secondary)
                        }
                        if preview.issues.count > issues.count {
                            Text("另有 \(preview.issues.count - issues.count) 条检查信息，导入摘要中会保留统计。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        Label("所有可识别记录都已匹配并通过检查。", systemImage: "checkmark.circle.fill")
                            .font(.footnote)
                            .foregroundStyle(AppTheme.accent)
                    }

                    if preview.commitPlan == nil {
                        Text("当前文件没有可安全写入的成绩。请确认表格包含姓名、成绩和可识别的学科信息。")
                            .font(.footnote)
                            .foregroundStyle(AppTheme.warning)
                    }
                } else {
                    ProgressView("正在识别成绩…")
                }
            }
        }
    }

    private func summaryPill(_ title: String, value: String) -> some View {
        VStack(spacing: 3) {
            Text(value).font(.headline.weight(.bold))
            Text(title).font(.caption2).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
        .background(AppTheme.background, in: RoundedRectangle(cornerRadius: 10))
    }

    private func rebuild() {
        guard !initialClassID.isEmpty else {
            preview = nil
            errorMessage = "请先选择目标班级。"
            return
        }
        do {
            preview = try viewModel.previewGradeImport(proposal: proposal, mapping: mapping, manualSelections: [:])
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
