import Foundation

/// Pure, deterministic interpretation, mapping, normalization and resolution
/// stages for grade workbooks. Detection searches at most the first 20
/// nonempty rows, header spans of 1–3 rows, 80 columns and 20 sample records.
public struct GradeImportPipeline: Sendable {
    public init() {}

    public func inspect(_ workbook: RawWorkbook) -> GradeWorkbookProposal {
        var candidates: [TableCandidate] = []
        for worksheet in workbook.worksheets {
            guard let rowBounds = worksheet.rowBounds, let columnBounds = worksheet.columnBounds else { continue }
            let nonemptyRows = Set(worksheet.cells.map(\.address.row)).sorted().prefix(20)
            let lastRow = rowBounds.upperBound
            let lastColumn = min(columnBounds.upperBound, columnBounds.lowerBound + 79)
            for headerStart in nonemptyRows {
                // 标题行（整行同一个合并标题）永远不是表头；否则合并单元格会把
                // 标题复制进每一列，标题里的“学科”等字样还会污染列角色判断。
                guard !isTitleRow(worksheet: worksheet, row: headerStart, columns: columnBounds.lowerBound...lastColumn) else { continue }
                for spanLength in 1...3 {
                    let headerEnd = headerStart + spanLength - 1
                    guard headerEnd < lastRow else { continue }
                    let headerRange = headerStart...headerEnd
                    guard !headerRange.contains(where: { isTitleRow(worksheet: worksheet, row: $0, columns: columnBounds.lowerBound...lastColumn) }) else { continue }
                    let firstDataRow = headerEnd + 1
                    let sampleEnd = min(lastRow, firstDataRow + 19)
                    let provisional = TableSelection(
                        worksheetID: worksheet.id,
                        headerRows: headerStart...headerEnd,
                        dataRows: firstDataRow...lastRow,
                        inferredMetadata: inferredMetadata(workbook: workbook, worksheet: worksheet, beforeRow: headerStart)
                    )
                    let columns = sourceColumns(for: provisional, in: worksheet, columns: columnBounds.lowerBound...lastColumn)
                    var evaluated = scoreHeader(columns: columns, worksheet: worksheet, firstDataRow: firstDataRow, sampleEnd: sampleEnd)
                    guard evaluated.score >= 4 else { continue }
                    if headerRange.contains(where: { headerRowLooksLikeData(worksheet: worksheet, row: $0, columns: columnBounds.lowerBound...lastColumn) }) {
                        evaluated.score -= 6
                        evaluated.reasons.append("表头范围内有疑似数据行")
                    }
                    if columns.contains(where: { column in
                        guard let role = GradeImportAliasDictionary().identityRole(for: column.displayLabel) else { return false }
                        return role == .name || role == .studentNumber || role == .studentID
                    }) {
                        let firstRowHasIdentity = columns.contains { column in
                            guard let role = GradeImportAliasDictionary().identityRole(for: column.displayLabel),
                                  role == .name || role == .studentNumber || role == .studentID else { return false }
                            return ValueNormalizer.optionalText(worksheet.value(row: firstDataRow, column: column.column)) != nil
                        }
                        if firstRowHasIdentity {
                            evaluated.score += 4
                        } else {
                            evaluated.score -= 4
                            evaluated.reasons.append("首行数据缺少学生身份")
                        }
                    }
                    if rowLooksLikeSubHeader(worksheet: worksheet, row: firstDataRow, columns: columnBounds.lowerBound...lastColumn) {
                        evaluated.score -= 5
                        evaluated.reasons.append("表头下方还有一行子表头")
                    }
                    var selection = provisional
                    var reasons = evaluated.reasons
                    let footerRows = proposedSummaryRows(worksheet: worksheet, selection: selection, columns: columns)
                    if !footerRows.isEmpty {
                        selection.excludedRows.formUnion(footerRows)
                        reasons.append("已自动排除疑似汇总或说明行：\(footerRows.sorted().map(String.init).joined(separator: "、"))")
                    }
                    candidates.append(TableCandidate(selection: selection, score: evaluated.score, reasons: reasons))
                }
            }
        }
        return GradeWorkbookProposal(workbook: workbook, candidates: Array(candidates.sorted {
            $0.score == $1.score ? $0.id < $1.id : $0.score > $1.score
        }.prefix(12)))
    }

    public func columns(for selection: TableSelection, in workbook: RawWorkbook) -> [SourceColumn] {
        guard let sheet = workbook.worksheets.first(where: { $0.id == selection.worksheetID }),
              let bounds = sheet.columnBounds else { return [] }
        return sourceColumns(for: selection, in: sheet, columns: bounds)
    }

    public func proposedMapping(for selection: TableSelection, in workbook: RawWorkbook, metadata: GradeExamMetadata) -> GradeImportMappingPlan {
        let columns = columns(for: selection, in: workbook)
        var plan = GradeImportMappingPlan(selection: selection, metadata: metadata)
        let aliases = GradeImportAliasDictionary()
        var confidence: [String: Double] = [:]
        for column in columns {
            if let evaluated = dataRole(for: column) {
                plan.columnRoles[column.id] = evaluated.role
                confidence[column.id] = evaluated.confidence
                continue
            }
            if let identity = aliases.identityRole(for: column.displayLabel) {
                plan.columnRoles[column.id] = .identity(identity)
                confidence[column.id] = 1.0
                continue
            }
            if associatedHeaderRole(for: column) != nil {
                plan.columnRoles[column.id] = .ignored
                confidence[column.id] = 1.0
                continue
            }
            let normalized = ValueNormalizer.normalizedHeader(column.displayLabel)
            let normalizedParts = Set(column.headerComponents.map(ValueNormalizer.normalizedHeader) + [normalized])
            if !normalizedParts.isDisjoint(with: Self.nonGradeAliases) { plan.columnRoles[column.id] = .ignored; confidence[column.id] = 1.0; continue }
            if !normalizedParts.isDisjoint(with: Self.statusAliases) { plan.columnRoles[column.id] = .ignored; confidence[column.id] = 1.0; continue }
            if !normalizedParts.isDisjoint(with: Self.commentAliases) { plan.columnRoles[column.id] = .ignored; confidence[column.id] = 1.0; continue }
            if let sheet = workbook.worksheets.first(where: { $0.id == selection.worksheetID }),
               looksLikeScoreColumn(column.column, selection: selection, worksheet: sheet) {
                let label = proposedScoreLabel(for: column)
                let kind: AssessmentKind = !normalizedParts.isDisjoint(with: Self.totalAliases) ? .total : .subjectScore
                let definition = ScoreDefinition(id: "score-\(column.worksheetID)-\(column.column)", label: label, kind: kind)
                plan.scoreDefinitions.append(definition)
                plan.columnRoles[column.id] = .score(scoreDefinitionID: definition.id)
                // 表头写了“得分/成绩”的分数列把握高；纯靠数值猜出来的列留出确认余地。
                confidence[column.id] = normalizedParts.isDisjoint(with: Self.scoreAliases) ? 0.8 : 0.95
            } else {
                plan.columnRoles[column.id] = .ignored
                confidence[column.id] = 1.0
            }
        }
        attachAuxiliaryColumns(to: &plan, columns: columns, confidence: &confidence)
        attachImplicitSubjectRanks(to: &plan, columns: columns, confidence: &confidence)
        plan.columnConfidence = confidence
        return plan
    }

    /// 很多导出表把名次列直接排在科目后面（语文 | 校次 | 班次），表头不再写科目名。
    /// 这类名次归属前一个成绩列；前一个是总分时保持总排名。
    private func attachImplicitSubjectRanks(to plan: inout GradeImportMappingPlan, columns: [SourceColumn], confidence: inout [String: Double]) {
        var lastScore: (label: String, kind: AssessmentKind)?
        for column in columns {
            guard let role = plan.columnRoles[column.id] else { continue }
            switch role {
            case .score(let id):
                if let definition = plan.scoreDefinitions.first(where: { $0.id == id }) {
                    lastScore = (definition.label, definition.kind)
                }
            case .schoolRank, .classRank:
                guard let lastScore, lastScore.kind == .subjectScore, !lastScore.label.isEmpty else { continue }
                plan.columnRoles[column.id] = role == .schoolRank
                    ? .subjectSchoolRank(subject: lastScore.label)
                    : .subjectClassRank(subject: lastScore.label)
                confidence[column.id] = 0.8
            default:
                continue
            }
        }
    }

    /// Second pass: a 状态/备注 column belongs to the subject whose header group it
    /// sits in ("数学 · 状态"), or to the only score column when the sheet has one.
    /// Without this the column stays `ignored` and the plan can never commit.
    private func attachAuxiliaryColumns(to plan: inout GradeImportMappingPlan, columns: [SourceColumn], confidence: inout [String: Double]) {
        let definitions = plan.scoreDefinitions
        guard !definitions.isEmpty else { return }
        let definitionContexts = definitions.map { definition in
            (definition, scoreDefinitionContext(definition, plan: plan, columns: columns))
        }
        for column in columns {
            guard let existing = plan.columnRoles[column.id], case .ignored = existing else { continue }
            guard let auxiliaryRole = associatedHeaderRole(for: column) else { continue }
            let context = headerContext(for: column, role: auxiliaryRole)
            let matches = definitionContexts.filter { headerContextsMatch(context, $0.1) }
            let target: ScoreDefinition?
            if matches.count == 1 {
                target = matches[0].0
            } else if definitions.count == 1, matches.isEmpty || context.isEmpty {
                target = definitions[0]
            } else {
                target = nil
            }
            guard let target else { continue }
            switch auxiliaryRole {
            case .status:
                plan.columnRoles[column.id] = .status(scoreDefinitionID: target.id)
                confidence[column.id] = 0.9
            case .comment:
                plan.columnRoles[column.id] = .comment(scoreDefinitionID: target.id)
                confidence[column.id] = 0.9
            case .score:
                continue
            }
        }
    }

    private func scoreDefinitionContext(_ definition: ScoreDefinition, plan: GradeImportMappingPlan, columns: [SourceColumn]) -> [String] {
        guard let column = columns.first(where: { column in
            if case .score(let id)? = plan.columnRoles[column.id] { return id == definition.id }
            return false
        }) else { return [] }
        return headerContext(for: column, role: .score)
    }

    public func validateMapping(_ plan: GradeImportMappingPlan, columns: [SourceColumn]) -> [GradePipelineIssue] {
        validateMapping(plan, columns: columns, activeMappings: activeMappings(for: plan, columns: columns))
    }

    private func validateMapping(_ plan: GradeImportMappingPlan, columns: [SourceColumn], activeMappings: [(SourceColumn, GradeColumnRole)]) -> [GradePipelineIssue] {
        var issues: [GradePipelineIssue] = []
        let columnIDs = Set(columns.map(\.id))
        let definitionsByID = Dictionary(grouping: plan.scoreDefinitions, by: \.id)
        for (id, definitions) in definitionsByID where definitions.count > 1 {
            issues.append(GradePipelineIssue(code: "duplicate_score_definition", message: "成绩定义标识重复，无法确定目标测验。", scoreDefinitionID: id))
        }
        let mappedIdentity = Dictionary(grouping: activeMappings.compactMap { column, role -> (GradeIdentityField, SourceColumn)? in
            guard case .identity(let field) = role else { return nil }
            return (field, column)
        }, by: { $0.0 })
        for (field, mappings) in mappedIdentity where mappings.count > 1 {
            issues.append(GradePipelineIssue(code: "conflicting_identity_mapping", message: "“\(fieldDisplayName(field))”只能映射一个源列。", sourceLocations: mappings.map { SourceLocation(worksheetID: $0.1.worksheetID, row: plan.selection.headerRows.upperBound, column: $0.1.column) }))
        }
        for (role, label) in [(GradeColumnRole.subject, "学科")] {
            let count = activeMappings.filter { _, mappedRole in mappedRole == role }.count
            if count > 1 {
                issues.append(GradePipelineIssue(code: "duplicate_\(label)_mapping", message: "“\(label)”只能映射一个源列。"))
            }
        }
        let hasSubjectColumn = activeMappings.contains { $0.1 == .subject }
        let rankMappings = activeMappings.compactMap { column, role -> (SourceColumn, String, String?, GradeRankScope)? in
            switch role {
            case .classRank: return (column, "class", nil, hasSubjectColumn ? .subject : .overall)
            case .schoolRank: return (column, "school", nil, hasSubjectColumn ? .subject : .overall)
            case .subjectClassRank(let subject): return (column, "class", subject, .subject)
            case .subjectSchoolRank(let subject): return (column, "school", subject, .subject)
            default: return nil
            }
        }
        let rankKeys = rankMappings.map { "\($0.1):\($0.3.rawValue):\(ValueNormalizer.normalizedHeader($0.2 ?? ""))" }
        for (key, indices) in Dictionary(grouping: rankKeys.indices, by: { rankKeys[$0] }) where indices.count > 1 {
            let label = key.hasPrefix("class:") ? "班名次" : "校名次"
            let locations = indices.map { SourceLocation(worksheetID: rankMappings[$0].0.worksheetID, row: plan.selection.headerRows.upperBound, column: rankMappings[$0].0.column) }
            issues.append(GradePipelineIssue(code: "duplicate_\(label)_mapping", message: "同一层级的“\(label)”只能映射一个源列。", sourceLocations: locations))
        }
        for (columnID, role) in plan.columnRoles where !columnIDs.contains(columnID) {
            if case .ignored = role { continue }
            issues.append(GradePipelineIssue(code: "unknown_source_column", message: "映射引用了当前表格中不存在的列。"))
        }
        // 学号 / 学生 ID 也是合法身份列：resolve() 优先用它们匹配，姓名只作兜底。
        let hasIdentity = activeMappings.contains { _, role in
            if case .identity(let field) = role { return field == .name || field == .studentNumber || field == .studentID }
            return false
        }
        if !hasIdentity {
            issues.append(GradePipelineIssue(code: "missing_identity_mapping", message: "没有识别到学生身份列（姓名或学号），无法自动匹配学生。"))
        }
        if ValueNormalizer.optionalText(plan.metadata.confirmedClassID) == nil {
            issues.append(GradePipelineIssue(code: "missing_target_class", message: "请选择要导入成绩的班级。"))
        }
        if ValueNormalizer.optionalText(plan.metadata.title) == nil {
            issues.append(GradePipelineIssue(code: "missing_exam_title", message: "请填写考试名称。"))
        }
        if plan.scoreDefinitions.isEmpty {
            issues.append(GradePipelineIssue(code: "missing_score_definition", message: "没有识别到可用的成绩列；请检查表头和表格数据。"))
        }
        if activeMappings.contains(where: { $0.1 == .subject }) {
            if plan.scoreDefinitions.count != 1 {
                issues.append(GradePipelineIssue(code: "subject_requires_single_score", message: "表格同时含有学科列和多个成绩列，无法自动判断对应关系；请调整表格后重新导入。"))
            }
            if plan.scoreDefinitions.contains(where: { $0.action == .update }) {
                issues.append(GradePipelineIssue(code: "subject_column_cannot_update", message: "按学科列拆分时只能创建成绩；更新已有成绩请移除学科列映射并选择明确的成绩项。"))
            }
        } else if plan.scoreDefinitions.contains(where: { ValueNormalizer.optionalText($0.label) == nil }) {
            issues.append(GradePipelineIssue(code: "missing_subject_name", message: "请为每个成绩列填写学科名称。"))
        } else {
            let genericScoreLabels = Self.scoreAliases.union(Self.totalAliases)
            let unidentified = plan.scoreDefinitions.filter {
                guard $0.kind != .total else { return false }
                let label = ValueNormalizer.normalizedHeader($0.label)
                let generatedColumnLabel = label.hasPrefix("第") && label.hasSuffix("列")
                return genericScoreLabels.contains(label) || generatedColumnLabel
            }
            if !unidentified.isEmpty {
                issues.append(GradePipelineIssue(code: "missing_subject_header", message: "表格只有通用成绩列，无法从表头确认学科；请提供学科列或按学科命名成绩列。"))
            }
        }
        var targets = Set<String>()
        for definition in plan.scoreDefinitions {
            if !definition.maximumScore.isFinite || definition.maximumScore <= 0 {
                issues.append(GradePipelineIssue(code: "invalid_maximum_score", message: "“\(definition.label)”的满分必须是大于 0 的有限数字。", scoreDefinitionID: definition.id))
            }
            if definition.action == .update && ValueNormalizer.optionalText(definition.targetAssessmentID) == nil {
                issues.append(GradePipelineIssue(code: "missing_update_target", message: "更新“\(definition.label)”时必须指定目标测验 ID。", scoreDefinitionID: definition.id))
            }
            if let target = ValueNormalizer.optionalText(definition.targetAssessmentID), definition.action == .update {
                if !targets.insert(target).inserted {
                    issues.append(GradePipelineIssue(code: "duplicate_update_target", message: "同一已有测验不能被多个成绩定义同时更新。", scoreDefinitionID: definition.id))
                }
            }
            let scoreColumns = activeMappings.filter { _, role in if case .score(let id) = role { return id == definition.id }; return false }
            let statusColumns = activeMappings.filter { _, role in if case .status(let id) = role { return id == definition.id }; return false }
            let commentColumns = activeMappings.filter { _, role in if case .comment(let id) = role { return id == definition.id }; return false }
            if scoreColumns.count != 1 || statusColumns.count > 1 || commentColumns.count > 1 {
                issues.append(GradePipelineIssue(code: "invalid_score_column_mapping", message: "“\(definition.label)”需要一个成绩列，状态和备注列各最多一个。", scoreDefinitionID: definition.id))
            }
        }
        for (columnID, role) in plan.columnRoles {
            guard activeMappings.contains(where: { $0.0.id == columnID }) else { continue }
            let target: String?
            switch role {
            case .score(let id), .status(let id), .comment(let id): target = id
            default: target = nil
            }
            if let target, definitionsByID[target] == nil {
                issues.append(GradePipelineIssue(code: "missing_score_definition", message: "源列映射到了不存在的成绩定义。", sourceLocations: columns.first(where: { $0.id == columnID }).map { [SourceLocation(worksheetID: $0.worksheetID, row: plan.selection.headerRows.upperBound, column: $0.column)] } ?? [], scoreDefinitionID: target))
            }
        }
        return issues
    }

    public func normalize(workbook: RawWorkbook, plan: GradeImportMappingPlan, columns: [SourceColumn]) -> (records: [NormalizedGradeRecord], issues: [GradePipelineIssue]) {
        let activeMappings = activeMappings(for: plan, columns: columns)
        let activeRoles = Dictionary(uniqueKeysWithValues: activeMappings.map { ($0.0.id, $0.1) })
        let mappingIssues = validateMapping(plan, columns: columns, activeMappings: activeMappings)
        guard let sheet = workbook.worksheets.first(where: { $0.id == plan.selection.worksheetID }) else {
            return ([], mappingIssues + [GradePipelineIssue(code: "worksheet_not_found", message: "所选工作表不存在。")])
        }
        var records: [NormalizedGradeRecord] = []
        var issues = mappingIssues
        let definitions = Dictionary(uniqueKeysWithValues: plan.scoreDefinitions.map { ($0.id, $0) })
        let identityColumns = activeMappings.compactMap { column, role -> (SourceColumn, GradeIdentityField)? in
            guard case .identity(let field) = role else { return nil }
            return (column, field)
        }
        let scoreColumns = activeMappings.compactMap { column, role -> (SourceColumn, String)? in
            guard case .score(let id) = role else { return nil }
            return (column, id)
        }
        let subjectColumn = activeMappings.first { $0.1 == .subject }?.0
        let rankColumns = activeMappings.compactMap { column, role -> (SourceColumn, Bool, String?, GradeRankScope)? in
            switch role {
            case .classRank: return (column, true, nil, subjectColumn == nil ? .overall : .subject)
            case .schoolRank: return (column, false, nil, subjectColumn == nil ? .overall : .subject)
            case .subjectClassRank(let subject): return (column, true, subject, .subject)
            case .subjectSchoolRank(let subject): return (column, false, subject, .subject)
            default: return nil
            }
        }
        for row in plan.selection.dataRows where !plan.selection.excludedRows.contains(row) {
            let rowID = "\(sheet.id):r\(row)"
            let hasTableData = columns.contains { column in
                !plan.selection.excludedColumns.contains(column.column)
                    && ValueNormalizer.optionalText(sheet.value(row: row, column: column.column)) != nil
            }
            guard hasTableData else { continue }
            var identityValues: [GradeIdentityField: String] = [:]
            var identityLocations: [SourceLocation] = []
            for (column, field) in identityColumns {
                if let value = ValueNormalizer.optionalText(sheet.value(row: row, column: column.column)) {
                    identityValues[field] = value
                    identityLocations.append(SourceLocation(worksheetID: sheet.id, row: row, column: column.column))
                }
            }
            let identity = GradeIdentityInput(studentID: identityValues[.studentID], studentNumber: identityValues[.studentNumber], name: identityValues[.name], className: identityValues[.className], sourceLocations: identityLocations)
            if identity.studentID == nil && identity.studentNumber == nil && identity.name == nil {
                issues.append(GradePipelineIssue(code: "missing_row_identity", message: "此行缺少可识别的学生姓名，已跳过。", sourceLocations: identityLocations, recordID: rowID, rowLevel: true))
                continue
            }
            if subjectColumn != nil && ValueNormalizer.optionalText(sheet.value(row: row, column: subjectColumn!.column)) == nil {
                let location = SourceLocation(worksheetID: sheet.id, row: row, column: subjectColumn!.column)
                issues.append(GradePipelineIssue(code: "missing_row_subject", message: "此行缺少学科名称。", sourceLocations: [location], recordID: rowID, rowLevel: true))
                continue
            }
            let subject = subjectColumn.flatMap { ValueNormalizer.optionalText(sheet.value(row: row, column: $0.column)) }
            for (scoreColumn, definitionID) in scoreColumns {
                guard let definition = definitions[definitionID] else { continue }
                let statusColumn = activeMappings.first { column, _ in if case .status(let id) = activeRoles[column.id] { return id == definitionID }; return false }?.0
                let commentColumn = activeMappings.first { column, _ in if case .comment(let id) = activeRoles[column.id] { return id == definitionID }; return false }?.0
                let rawScore = ValueNormalizer.optionalText(sheet.value(row: row, column: scoreColumn.column))
                let rawStatus = statusColumn.flatMap { ValueNormalizer.optionalText(sheet.value(row: row, column: $0.column)) }
                let comment = commentColumn.flatMap { ValueNormalizer.optionalText(sheet.value(row: row, column: $0.column)) }
                let scoreLocation = SourceLocation(worksheetID: sheet.id, row: row, column: scoreColumn.column)
                let statusLocation = statusColumn.map { SourceLocation(worksheetID: sheet.id, row: row, column: $0.column) }
                var recordIssues: [GradePipelineIssue] = []
                let rankSubject = subject ?? definition.label
                let rankColumnsForDefinition = rankColumns.filter { _, _, subjectHint, _ in
                    guard let subjectHint else { return true }
                    return ValueNormalizer.normalizedHeader(subjectHint) == ValueNormalizer.normalizedHeader(rankSubject)
                }
                let classRankColumn = preferredRankColumn(from: rankColumnsForDefinition.filter { $0.1 })
                let schoolRankColumn = preferredRankColumn(from: rankColumnsForDefinition.filter { !$0.1 })
                let rawClassRank = classRankColumn.flatMap { ValueNormalizer.optionalText(sheet.value(row: row, column: $0.0.column)) }
                let rawSchoolRank = schoolRankColumn.flatMap { ValueNormalizer.optionalText(sheet.value(row: row, column: $0.0.column)) }
                let classRank = rawClassRank.flatMap(parseRank)
                let schoolRank = rawSchoolRank.flatMap(parseRank)
                if rawClassRank != nil && classRank == nil {
                    recordIssues.append(GradePipelineIssue(code: "invalid_class_rank", message: "班名次必须是正整数。", sourceLocations: classRankColumn.map { [SourceLocation(worksheetID: sheet.id, row: row, column: $0.0.column)] } ?? [], recordID: "\(rowID):\(definitionID)", scoreDefinitionID: definitionID))
                }
                if rawSchoolRank != nil && schoolRank == nil {
                    recordIssues.append(GradePipelineIssue(code: "invalid_school_rank", message: "校名次必须是正整数。", sourceLocations: schoolRankColumn.map { [SourceLocation(worksheetID: sheet.id, row: row, column: $0.0.column)] } ?? [], recordID: "\(rowID):\(definitionID)", scoreDefinitionID: definitionID))
                }
                let scoreTokenStatus = parseScoreStatus(rawScore)
                let explicitStatus = parseScoreStatus(rawStatus)
                if rawStatus != nil && explicitStatus == nil {
                    recordIssues.append(GradePipelineIssue(code: "invalid_score_status", message: "成绩状态无法识别，请使用缺考或免考等状态，或将此列设为忽略。", sourceLocations: statusLocation.map { [$0] } ?? [], recordID: "\(rowID):\(definitionID)", scoreDefinitionID: definitionID))
                }
                let numeric: Double? = rawScore.flatMap(parseNumber)
                if rawScore != nil && numeric == nil && scoreTokenStatus == nil {
                    recordIssues.append(GradePipelineIssue(code: "invalid_score", message: "成绩必须是有效数字；缺考或免考请使用状态值。", sourceLocations: [scoreLocation], recordID: "\(rowID):\(definitionID)", scoreDefinitionID: definitionID))
                }
                if let scoreTokenStatus, let explicitStatus, scoreTokenStatus != explicitStatus {
                    recordIssues.append(GradePipelineIssue(code: "contradictory_score_status", message: "成绩单元格和状态列表达了不同状态。", sourceLocations: [scoreLocation] + (statusLocation.map { [$0] } ?? []), recordID: "\(rowID):\(definitionID)", scoreDefinitionID: definitionID))
                }
                let status = scoreTokenStatus ?? explicitStatus
                if numeric != nil && (status?.isExcludedFromStatistics ?? false) {
                    recordIssues.append(GradePipelineIssue(code: "contradictory_numeric_status", message: "数值成绩不能同时标记为缺考或免考。", sourceLocations: [scoreLocation] + (statusLocation.map { [$0] } ?? []), recordID: "\(rowID):\(definitionID)", scoreDefinitionID: definitionID))
                }
                if let numeric, numeric < 0 {
                    recordIssues.append(GradePipelineIssue(code: "negative_score", message: "成绩不能小于 0。", sourceLocations: [scoreLocation], recordID: "\(rowID):\(definitionID)", scoreDefinitionID: definitionID))
                }
                if status == .scored && numeric == nil {
                    recordIssues.append(GradePipelineIssue(code: "status_without_score", message: "已评分状态必须有数值成绩。", sourceLocations: (statusLocation.map { [$0] } ?? []) + [scoreLocation], recordID: "\(rowID):\(definitionID)", scoreDefinitionID: definitionID))
                }
                issues.append(contentsOf: recordIssues)
                guard recordIssues.isEmpty else { continue }
                let operation: GradeRecordOperation
                if let numeric { operation = .setScore(numeric) }
                else if let status, status.isExcludedFromStatistics { operation = .setStatus(status) }
                else { operation = .noChange }
                let subjectLocation = subjectColumn.map { [SourceLocation(worksheetID: sheet.id, row: row, column: $0.column)] } ?? []
                let rankLocations = [classRankColumn, schoolRankColumn].compactMap { $0 }.map { SourceLocation(worksheetID: sheet.id, row: row, column: $0.0.column) }
                var locations = identityLocations + [scoreLocation] + subjectLocation + rankLocations
                if let statusLocation { locations.append(statusLocation) }
                if let commentColumn {
                    locations.append(SourceLocation(worksheetID: sheet.id, row: row, column: commentColumn.column))
                }
                records.append(NormalizedGradeRecord(id: "\(rowID):\(definitionID)", sourceRowID: rowID, identity: identity, scoreDefinitionID: definitionID, subject: subject ?? definition.label, operation: operation, classRank: classRank, schoolRank: schoolRank, classRankScope: classRankColumn?.3 ?? .overall, schoolRankScope: schoolRankColumn?.3 ?? .overall, comment: comment, sourceLocations: locations))
            }
        }
        return (records, issues)
    }

    public func resolve(
        records: [NormalizedGradeRecord], students: [GradeStudentCandidate],
        metadata: GradeExamMetadata, manualSelections: [String: String] = [:]
    ) -> [String: GradeStudentResolution] {
        let byID = Dictionary(grouping: students, by: \.id)
        let byNumber = Dictionary(grouping: students.compactMap { student -> (String, GradeStudentCandidate)? in
            guard let number = ValueNormalizer.normalizedMatchValue(student.studentNumber) else { return nil }
            return (number, student)
        }, by: \.0)
        let byName = Dictionary(grouping: students, by: { normalizeName($0.name) })
        // 名单里完全没有学号时，表格中的学号列只作展示用，匹配退回姓名，
        // 否则整班都会因为「学号未命中」被判成身份冲突。
        let rosterHasStudentNumbers = !byNumber.isEmpty
        var outcomes: [String: GradeStudentResolution] = [:]
        for record in records {
            let identity = record.identity
            if let selectedID = manualSelections[record.sourceRowID] {
                outcomes[record.sourceRowID] = byID[selectedID]?.first.map { .uniquelyResolved(studentID: $0.id, method: "manual") } ?? .conflictingIdentity
                continue
            }
            if let className = identity.className, let confirmedClassName = metadata.confirmedClassName,
               !classNamesMatch(className, confirmedClassName) {
                outcomes[record.sourceRowID] = .conflictingIdentity
                continue
            }
            var supplied: [GradeIdentityField: [GradeStudentCandidate]] = [:]
            if let id = ValueNormalizer.optionalText(identity.studentID) {
                // 内部 ID 只可能来自本应用的导出，命中必须是唯一的一条。
                let hits = byID[id] ?? []
                guard hits.count == 1 else { outcomes[record.sourceRowID] = .conflictingIdentity; continue }
                supplied[.studentID] = hits
            }
            if rosterHasStudentNumbers, let number = ValueNormalizer.normalizedMatchValue(identity.studentNumber) {
                let hits = byNumber[number, default: []].map(\.1)
                // 学号未命中时按文档约定退回姓名匹配；命中多名才视为冲突。
                if !hits.isEmpty {
                    guard hits.count == 1 else { outcomes[record.sourceRowID] = .conflictingIdentity; continue }
                    supplied[.studentNumber] = hits
                }
            }
            if !supplied.isEmpty {
                let candidates = supplied.values.compactMap(\.first)
                guard Set(candidates.map(\.id)).count == 1, let winner = candidates.first else { outcomes[record.sourceRowID] = .conflictingIdentity; continue }
                if let name = ValueNormalizer.optionalText(identity.name), metadata.nameMatchingEnabled {
                    let nameHits = byName[normalizeName(name), default: []]
                    if nameHits.count == 1, let nameHit = nameHits.first, nameHit.id != winner.id {
                        outcomes[record.sourceRowID] = .conflictingIdentity
                        continue
                    }
                }
                let method = supplied[.studentID] != nil ? "studentID" : "studentNumber"
                outcomes[record.sourceRowID] = .uniquelyResolved(studentID: winner.id, method: method)
            } else if let name = ValueNormalizer.optionalText(identity.name), metadata.nameMatchingEnabled {
                let matches = byName[normalizeName(name), default: []]
                if matches.count == 1, let match = matches.first { outcomes[record.sourceRowID] = .uniquelyResolved(studentID: match.id, method: "exactName") }
                else if matches.count > 1 { outcomes[record.sourceRowID] = .ambiguous(candidates: matches) }
                else { outcomes[record.sourceRowID] = .unmatched }
            } else { outcomes[record.sourceRowID] = .unmatched }
        }
        return outcomes
    }

    public func preview(
        proposal: GradeWorkbookProposal, mapping: GradeImportMappingPlan,
        students: [GradeStudentCandidate], manualSelections: [String: String] = [:]
    ) -> GradeImportPipelinePreview {
        let columns = columns(for: mapping.selection, in: proposal.workbook)
        let normalized = normalize(workbook: proposal.workbook, plan: mapping, columns: columns)
        let hasSubjectColumn = columns.contains { column in
            !mapping.selection.excludedColumns.contains(column.column) && mapping.columnRoles[column.id] == .subject
        }
        let expanded = expandSubjectRecords(normalized.records, definitions: mapping.scoreDefinitions, hasSubjectColumn: hasSubjectColumn)
        let rowIssues = normalized.issues.filter(\.rowLevel)
        let excludedRows = Set(rowIssues.compactMap { $0.recordID })
        let records = expanded.records.filter { !excludedRows.contains($0.sourceRowID) }
        let resolutions = resolve(records: records, students: students, metadata: mapping.metadata, manualSelections: manualSelections)
        var issues = normalized.issues
        let lowConfidenceColumns = columns.filter { column in
            guard let role = mapping.columnRoles[column.id] else { return false }
            let confidence = mapping.columnConfidence?[column.id] ?? 1.0
            guard confidence < 0.75 else { return false }
            switch role {
            case .score, .subject, .schoolRank, .classRank, .subjectSchoolRank, .subjectClassRank:
                return true
            default:
                return false
            }
        }.map(\.displayLabel)
        if !lowConfidenceColumns.isEmpty {
            let names = lowConfidenceColumns.prefix(5).joined(separator: "、")
            let suffix = lowConfidenceColumns.count > 5 ? " 等 \(lowConfidenceColumns.count) 列" : ""
            issues.append(GradePipelineIssue(
                severity: .warning,
                code: "low_confidence_mapping",
                message: "这些列是按位置/数据推断的，导入前请核对：\(names)\(suffix)。"
            ))
        }
        let classMismatchRecords = records.filter { record in
            guard let expected = mapping.metadata.confirmedClassName,
                  let actual = ValueNormalizer.optionalText(record.identity.className) else { return false }
            return !classNamesMatch(actual, expected)
        }
        if let firstMismatch = classMismatchRecords.first,
           let expected = mapping.metadata.confirmedClassName,
           let actual = ValueNormalizer.optionalText(firstMismatch.identity.className) {
            // 整张表都不是所选班级才算阻断；混合班级的校表只提示跳过其他班。
            let allMismatched = classMismatchRecords.count == records.count
            issues.append(GradePipelineIssue(
                severity: allMismatched ? .error : .warning,
                code: "class_mismatch",
                message: allMismatched
                    ? "表格中的班级「\(actual)」与所选班级「\(expected)」不一致，全部记录已跳过。请重新选择班级，或核对名单与表格中的班级名称。"
                    : "表格中有 \(classMismatchRecords.count) 条记录属于其他班级（如「\(actual)」），已跳过；只导入所选班级「\(expected)」的成绩。"
            ))
        }
        var resolved: [ResolvedGradeRecord] = []
        var excluded: [ExcludedGradeRecord] = rowIssues.compactMap { issue in
            guard let id = issue.recordID else { return nil }
            return ExcludedGradeRecord(recordID: id, reasonCode: issue.code, reason: issue.message, sourceLocations: issue.sourceLocations)
        }
        excluded.append(contentsOf: normalized.issues.filter { $0.isBlocking && !$0.rowLevel }.compactMap { issue in
            guard let id = issue.recordID else { return nil }
            return ExcludedGradeRecord(recordID: id, reasonCode: issue.code, reason: issue.message, sourceLocations: issue.sourceLocations)
        })
        var reportedResolutionRows = Set<String>()
        for record in records {
            guard let outcome = resolutions[record.sourceRowID] else { continue }
            switch outcome {
            case .uniquelyResolved(let studentID, let method):
                resolved.append(ResolvedGradeRecord(record: record, studentID: studentID, resolutionMethod: method, sourceIdentity: record.identity))
            case .ambiguous(let candidates):
                if reportedResolutionRows.insert(record.sourceRowID).inserted {
                    let issue = GradePipelineIssue(code: "ambiguous_student", message: "姓名匹配到多名学生，无法安全确定对象，此行已跳过。", sourceLocations: record.identity.sourceLocations, recordID: record.sourceRowID, rowLevel: true)
                    issues.append(issue); excluded.append(ExcludedGradeRecord(recordID: record.sourceRowID, reasonCode: issue.code, reason: issue.message, sourceLocations: issue.sourceLocations))
                }
                _ = candidates
            case .conflictingIdentity:
                let rowClassName = ValueNormalizer.optionalText(record.identity.className)
                let expectedClassName = mapping.metadata.confirmedClassName
                if let rowClassName, let expectedClassName, !classNamesMatch(rowClassName, expectedClassName) {
                    // 整班不一致已在上方合并成一条全局提示，逐行只记排除原因。
                    if reportedResolutionRows.insert(record.sourceRowID).inserted {
                        excluded.append(ExcludedGradeRecord(
                            recordID: record.sourceRowID,
                            reasonCode: "class_mismatch",
                            reason: "表格中的班级「\(rowClassName)」与所选班级「\(expectedClassName)」不一致，此行已跳过。",
                            sourceLocations: record.identity.sourceLocations
                        ))
                    }
                } else if reportedResolutionRows.insert(record.sourceRowID).inserted {
                    let issue = GradePipelineIssue(code: "conflicting_identity", message: "此行的学生身份信息不一致，无法安全匹配，此行已跳过。", sourceLocations: record.identity.sourceLocations, recordID: record.sourceRowID, rowLevel: true)
                    issues.append(issue); excluded.append(ExcludedGradeRecord(recordID: record.sourceRowID, reasonCode: issue.code, reason: issue.message, sourceLocations: issue.sourceLocations))
                }
            case .unmatched:
                if reportedResolutionRows.insert(record.sourceRowID).inserted {
                    let issue = GradePipelineIssue(code: "unmatched_student", message: "未能按姓名匹配到所选班级中的学生，此行已跳过。", sourceLocations: record.identity.sourceLocations, recordID: record.sourceRowID, rowLevel: true)
                    issues.append(issue); excluded.append(ExcludedGradeRecord(recordID: record.sourceRowID, reasonCode: issue.code, reason: issue.message, sourceLocations: issue.sourceLocations))
                }
            }
        }
        let canonicalDefinitions = expanded.definitions.map(\.canonicalizedForCommit)
        let definitions = Dictionary(grouping: canonicalDefinitions, by: \.id).compactMapValues(\.first)
        let issueRecords = Set(issues.filter { $0.isBlocking && !$0.rowLevel }.compactMap(\.recordID))
        let nonIssueResolved = resolved.filter { !issueRecords.contains($0.record.id) }
        var byTargetStudent: [String: [ResolvedGradeRecord]] = [:]
        for item in nonIssueResolved {
            let key = "\(item.record.scoreDefinitionID):\(item.studentID)"
            byTargetStudent[key, default: []].append(item)
        }
        var unique: [ResolvedGradeRecord] = []
        for grouped in byTargetStudent.values {
            if grouped.count == 1 { unique.append(grouped[0]); continue }
            let signatures = Set(grouped.map { operationSignature($0.record.operation, comment: $0.record.comment, classRank: $0.record.classRank, schoolRank: $0.record.schoolRank, classRankScope: $0.record.classRankScope, schoolRankScope: $0.record.schoolRankScope) })
            if signatures.count == 1 {
                unique.append(grouped[0])
                let duplicate = grouped.dropFirst()
                for item in duplicate {
                    let issue = GradePipelineIssue(severity: .warning, code: "identical_duplicate_deduplicated", message: "相同学生和成绩定义有重复记录，预览中已合并为一条。", sourceLocations: item.record.sourceLocations, recordID: item.record.id, scoreDefinitionID: item.record.scoreDefinitionID)
                    issues.append(issue)
                }
            } else {
                for item in grouped {
                    let issue = GradePipelineIssue(code: "conflicting_duplicate", message: "同一学生和成绩定义存在冲突记录；请在源文件中修正后重新预览。", sourceLocations: item.record.sourceLocations, recordID: item.record.id, scoreDefinitionID: item.record.scoreDefinitionID)
                    issues.append(issue)
                    excluded.append(ExcludedGradeRecord(recordID: item.record.id, reasonCode: issue.code, reason: issue.message, sourceLocations: issue.sourceLocations))
                }
            }
        }

        let assessmentPlans = canonicalDefinitions.map { definition in
            AssessmentCommitOperation(scoreDefinitionID: definition.id, assessmentID: definition.canonicalTargetAssessmentID, action: definition.action, label: definition.label, kind: definition.kind, maximumScore: definition.maximumScore, expectedUpdatedAt: definition.action == .update ? definition.expectedTargetUpdatedAt : nil)
        }
        var scoreOperations: [PlannedScoreOperation] = []
        for item in unique {
            guard let definition = definitions[item.record.scoreDefinitionID] else { continue }
            if case .noChange = item.record.operation,
               item.record.classRank == nil,
               item.record.schoolRank == nil {
                continue
            }
            scoreOperations.append(PlannedScoreOperation(scoreDefinitionID: definition.id, assessmentID: definition.canonicalTargetAssessmentID, studentID: item.studentID, operation: item.record.operation, classRank: item.record.classRank, schoolRank: item.record.schoolRank, classRankScope: item.record.classRankScope, schoolRankScope: item.record.schoolRankScope, comment: item.record.comment, recordID: item.record.id, sourceLocations: item.record.sourceLocations))
        }
        let writtenDefinitionIDs = Set(scoreOperations.map(\.scoreDefinitionID))
        let writtenRecordIDs = Set(scoreOperations.map(\.recordID))
        let writableDefinitions = canonicalDefinitions.filter { writtenDefinitionIDs.contains($0.id) }
        let writableAssessmentPlans = assessmentPlans.filter { writtenDefinitionIDs.contains($0.scoreDefinitionID) }
        let blockingGlobal = issues.contains { $0.isBlocking && !$0.rowLevel && $0.recordID == nil }
        let commitPlan: GradeImportCommitPlan? = !blockingGlobal && !scoreOperations.isEmpty ? GradeImportCommitPlan(
            sourceFilename: proposal.workbook.sourceFilename, sourceHash: proposal.workbook.contentHash,
            exam: mapping.metadata, scoreDefinitions: writableDefinitions, assessments: writableAssessmentPlans,
            classID: mapping.metadata.confirmedClassID, acceptedRecords: unique.filter { writtenRecordIDs.contains($0.record.id) },
            scoreOperations: scoreOperations,
            excludedRecords: excluded, rejectedRecords: excluded, issues: issues
        ) : nil
        return GradeImportPipelinePreview(proposal: proposal, mapping: mapping, columns: columns, normalizedRecords: expanded.records, resolutions: resolutions, resolvedRecords: unique, excludedRecords: excluded, issues: issues, commitPlan: commitPlan)
    }

    private func expandSubjectRecords(_ records: [NormalizedGradeRecord], definitions: [ScoreDefinition], hasSubjectColumn: Bool) -> (definitions: [ScoreDefinition], records: [NormalizedGradeRecord]) {
        guard hasSubjectColumn, definitions.count == 1, let definition = definitions.first, definition.action == .create else {
            return (definitions, records)
        }
        let subjects = Array(Set(records.filter { $0.scoreDefinitionID == definition.id }.map(\.subject))).sorted()
        guard !subjects.isEmpty else { return ([], []) }
        let definitionIDs = Dictionary(uniqueKeysWithValues: subjects.map { subject in
            let token = Data(subject.utf8).base64EncodedString().replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "=", with: "")
            return (subject, "\(definition.id)-subject-\(token)")
        })
        let expandedDefinitions = subjects.compactMap { subject -> ScoreDefinition? in
            guard let id = definitionIDs[subject] else { return nil }
            let kind: AssessmentKind = Self.totalAliases.contains(ValueNormalizer.normalizedHeader(subject)) ? .total : .subjectScore
            return ScoreDefinition(id: id, label: subject, kind: kind, maximumScore: definition.maximumScore)
        }
        let expandedRecords = records.map { record -> NormalizedGradeRecord in
            guard record.scoreDefinitionID == definition.id, let id = definitionIDs[record.subject] else { return record }
            return NormalizedGradeRecord(id: "\(record.sourceRowID):\(id)", sourceRowID: record.sourceRowID, identity: record.identity, scoreDefinitionID: id, subject: record.subject, operation: record.operation, classRank: record.classRank, schoolRank: record.schoolRank, classRankScope: record.classRankScope, schoolRankScope: record.schoolRankScope, comment: record.comment, sourceLocations: record.sourceLocations)
        }
        return (expandedDefinitions, expandedRecords)
    }

    private func sourceColumns(for selection: TableSelection, in worksheet: RawWorksheet, columns: ClosedRange<Int>) -> [SourceColumn] {
        columns.map { column in
            let components = selection.headerRows.compactMap { row -> String? in
                let direct = worksheet.value(row: row, column: column)
                if let direct, !direct.isEmpty { return direct.trimmingCharacters(in: .whitespacesAndNewlines) }
                guard let merge = worksheet.mergedRanges.first(where: { $0.contains(row: row, column: column) }),
                      let value = worksheet.value(row: merge.firstRow, column: merge.firstColumn), !value.isEmpty else { return nil }
                return value.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            return SourceColumn(worksheetID: worksheet.id, column: column, headerComponents: components)
        }
    }

    private func cellText(worksheet: RawWorksheet, row: Int, column: Int) -> String? {
        if let direct = worksheet.value(row: row, column: column), !direct.isEmpty { return direct }
        guard let merge = worksheet.mergedRanges.first(where: { $0.contains(row: row, column: column) }),
              let value = worksheet.value(row: merge.firstRow, column: merge.firstColumn), !value.isEmpty else { return nil }
        return value
    }

    /// 一整行只有一个值（合并标题或导出软件把标题复制到每格）视为标题行。
    /// CSV/TSV 没有合并信息，标题只落在 A1，用「工作表第一行」兜底。
    private func isTitleRow(worksheet: RawWorksheet, row: Int, columns: ClosedRange<Int>) -> Bool {
        let values = columns.compactMap { ValueNormalizer.optionalText(cellText(worksheet: worksheet, row: row, column: $0)) }
        guard !values.isEmpty else { return false }
        if values.count == 1 && worksheet.rowBounds?.lowerBound == row { return true }
        return Set(values).count == 1 && values.count >= max(3, Int(Double(columns.count) * 0.6))
    }

    /// 表头行里出现一多半数字，说明这其实是数据行被算进了表头。
    private func headerRowLooksLikeData(worksheet: RawWorksheet, row: Int, columns: ClosedRange<Int>) -> Bool {
        var filled = 0
        var numeric = 0
        for column in columns {
            guard let value = ValueNormalizer.optionalText(cellText(worksheet: worksheet, row: row, column: column)) else { continue }
            filled += 1
            if parseNumber(value) != nil { numeric += 1 }
        }
        return filled >= 3 && numeric >= max(3, filled / 2)
    }

    /// 常见两级表头的第二行：得分 / 校次 / 班次 / 名次 / 备注……
    private func rowLooksLikeSubHeader(worksheet: RawWorksheet, row: Int, columns: ClosedRange<Int>) -> Bool {
        let tokens: Set<String> = ["得分", "成绩", "分数", "校次", "班次", "名次", "排名", "等级", "满分", "状态", "备注", "评语", "得分率"]
        var hits = 0
        for column in columns {
            guard let value = ValueNormalizer.optionalText(worksheet.value(row: row, column: column)) else { continue }
            if tokens.contains(ValueNormalizer.normalizedHeader(value)) { hits += 1 }
        }
        return hits >= 2
    }

    private func activeMappings(for plan: GradeImportMappingPlan, columns: [SourceColumn]) -> [(SourceColumn, GradeColumnRole)] {
        columns.compactMap { column in
            guard !plan.selection.excludedColumns.contains(column.column), let role = plan.columnRoles[column.id] else { return nil }
            if case .ignored = role { return nil }
            return (column, role)
        }
    }

    private func dataRole(for column: SourceColumn) -> (role: GradeColumnRole, confidence: Double)? {
        let components = column.headerComponents.map(ValueNormalizer.normalizedHeader)
        let values = components + [ValueNormalizer.normalizedHeader(column.displayLabel)]
        // 变化量列（校次进退步/班次进退步）不是名次，也不是成绩。
        if values.contains(where: { value in GradeHeaderLexicon.changeMarkers.contains { value.contains($0) } }) {
            return (.ignored, 1.0)
        }
        let classAliases = GradeHeaderLexicon.classRank
        let schoolAliases = GradeHeaderLexicon.schoolRank
        let hasRankKeyword = values.contains { $0.contains("名次") || $0.contains("排名") || $0.contains("rank") || $0.contains("ranking") }
        let hasClassKeyword = values.contains { $0.contains("班") || $0.contains("class") }
        let hasSchoolKeyword = values.contains { $0.contains("校") || $0.contains("学校") || $0.contains("school") }
        if values.contains(where: { value in classAliases.contains(where: { value == $0 || value.hasSuffix($0) }) }) || (hasRankKeyword && hasClassKeyword) {
            let hint = subjectRankHint(components: components)
            let subjectHint = hint.flatMap { subjectHintValue($0) }
            let exactAlias = values.contains { value in classAliases.contains(value) }
            if subjectHint != nil || (hasSubjectRankKeyword(values) && hint == nil) {
                return (.subjectClassRank(subject: subjectHint), exactAlias ? 0.9 : 0.85)
            }
            return (.classRank, exactAlias ? 0.95 : 0.7)
        }
        if values.contains(where: { value in schoolAliases.contains(where: { value == $0 || value.hasSuffix($0) }) }) || (hasRankKeyword && hasSchoolKeyword) {
            let hint = subjectRankHint(components: components)
            let subjectHint = hint.flatMap { subjectHintValue($0) }
            let exactAlias = values.contains { value in schoolAliases.contains(value) }
            if subjectHint != nil || (hasSubjectRankKeyword(values) && hint == nil) {
                return (.subjectSchoolRank(subject: subjectHint), exactAlias ? 0.9 : 0.85)
            }
            return (.schoolRank, exactAlias ? 0.95 : 0.7)
        }
        if values.contains(where: { value in Self.subjectAliases.contains(value) }) {
            return (.subject, 1.0)
        }
        if values.contains(where: { value in value.count <= 6 && (value.contains("学科") || value.contains("科目") || value.contains("课程")) }) {
            return (.subject, 0.65)
        }
        return nil
    }

    /// 「总分」组的校次/班次是总排名，不是学科排名。
    private func subjectHintValue(_ hint: String) -> String? {
        Self.totalAliases.contains(ValueNormalizer.normalizedHeader(hint)) ? nil : hint
    }

    private func preferredRankColumn(from columns: [(SourceColumn, Bool, String?, GradeRankScope)]) -> (SourceColumn, Bool, String?, GradeRankScope)? {
        columns.first { $0.2 != nil } ?? columns.first
    }

    private func hasSubjectRankKeyword(_ values: [String]) -> Bool {
        values.contains { $0.contains("学科") || $0.contains("科目") || $0.contains("单科") || $0.contains("subject") }
    }

    private func subjectRankHint(components: [String]) -> String? {
        let ignored: Set<String> = ["班名次", "班级名次", "班内名次", "全班名次", "本班名次", "班排名", "班级排名", "班内排名", "本班排名", "校名次", "学校名次", "校内名次", "全校名次", "校排名", "学校排名", "校内排名", "学校内排名", "classrank", "classranking", "schoolrank", "schoolranking"]
        let genericSubjectMarkers: Set<String> = ["学科", "科目", "单科", "subject"]
        for component in components where !component.isEmpty {
            if ignored.contains(component) || genericSubjectMarkers.contains(component) { continue }
            let isRankComponent = component.contains("名次") || component.contains("排名") || component.contains("rank") || component.contains("ranking")
            if !isRankComponent && !component.contains("班") && !component.contains("校") && !component.contains("class") && !component.contains("school") {
                return component
            }
            if isRankComponent {
                var remainder = component
                for token in ignored.sorted(by: { $0.count > $1.count }) {
                    remainder = remainder.replacingOccurrences(of: token, with: "")
                }
                for token in ["班级", "班", "学校", "校内", "校", "class", "school", "ranking", "rank", "名次", "排名", "学科", "科目", "单科", "subject", "全", "本", "内"] {
                    remainder = remainder.replacingOccurrences(of: token, with: "")
                }
                remainder = remainder.replacingOccurrences(of: "（", with: "").replacingOccurrences(of: "）", with: "").replacingOccurrences(of: "(", with: "").replacingOccurrences(of: ")", with: "")
                if let subject = ValueNormalizer.optionalText(remainder),
                   subject.count >= 2,
                   !["本", "全", "内", "班级", "学校", "年级"].contains(subject),
                   !subject.contains("年级"),
                   !["高一", "高二", "高三", "初一", "初二", "初三", "一年级", "二年级", "三年级", "四年级", "五年级", "六年级"].contains(subject) {
                    return subject
                }
            }
        }
        return nil
    }

    private func parseRank(_ value: String) -> Int? {
        var token = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if token.hasPrefix("第") { token.removeFirst() }
        if token.hasSuffix("名") { token.removeLast() }
        guard let number = parseNumber(token), number > 0, number.rounded() == number, number < Double(Int.max) else { return nil }
        return Int(number)
    }

    private enum AuxiliaryHeaderRole { case score, status, comment }

    private func associatedHeaderRole(for column: SourceColumn) -> AuxiliaryHeaderRole? {
        let components = column.headerComponents.map(ValueNormalizer.normalizedHeader)
        let values = components + [ValueNormalizer.normalizedHeader(column.displayLabel)]
        let hasStatus = values.contains { value in
            Self.statusAliases.contains(value) || Self.statusAliases.contains(where: { value.hasSuffix($0) && value != $0 })
        }
        let hasComment = values.contains { value in
            Self.commentAliases.contains(value) || Self.commentAliases.contains(where: { value.hasSuffix($0) && value != $0 })
        }
        guard hasStatus != hasComment else { return nil }
        return hasStatus ? .status : .comment
    }

    private func headerContext(for column: SourceColumn, role: AuxiliaryHeaderRole) -> [String] {
        let suffixes: [String]
        switch role {
        case .score: suffixes = Array(Self.scoreAliases.union(Self.totalAliases))
        case .status: suffixes = Array(Self.statusAliases)
        case .comment: suffixes = Array(Self.commentAliases) + ["备注说明"]
        }
        let scoreSuffixes = Array(Self.scoreAliases.union(Self.totalAliases)).sorted { $0.count > $1.count }
        let roleSuffixes = suffixes.sorted { $0.count > $1.count }
        var context: [String] = []
        for rawComponent in column.headerComponents {
            var component = ValueNormalizer.normalizedHeader(rawComponent)
            for suffix in roleSuffixes where !suffix.isEmpty && component.hasSuffix(suffix) {
                component.removeLast(suffix.count)
                break
            }
            for suffix in scoreSuffixes where !suffix.isEmpty && component.hasSuffix(suffix) {
                component.removeLast(suffix.count)
                break
            }
            if !component.isEmpty, context.last != component { context.append(component) }
        }
        return context
    }

    private func headerContextsMatch(_ lhs: [String], _ rhs: [String]) -> Bool {
        guard !lhs.isEmpty, !rhs.isEmpty else { return false }
        let shorter = lhs.count <= rhs.count ? lhs : rhs
        let longer = lhs.count <= rhs.count ? rhs : lhs
        return Array(longer.suffix(shorter.count)) == shorter
    }

    private func scoreHeader(columns: [SourceColumn], worksheet: RawWorksheet, firstDataRow: Int, sampleEnd: Int) -> (score: Int, reasons: [String]) {
        var score = 0
        var reasons: [String] = []
        let identityLabels = columns.filter { GradeImportAliasDictionary().identityRole(for: $0.displayLabel) != nil }
        if !identityLabels.isEmpty { score += 7 + min(identityLabels.count, 2); reasons.append("识别到身份字段：\(identityLabels.map(\.displayLabel).joined(separator: "、"))") }
        let recognizedScoreLabels = columns.filter { !Set($0.headerComponents.map(ValueNormalizer.normalizedHeader) + [ValueNormalizer.normalizedHeader($0.displayLabel)]).isDisjoint(with: Self.scoreAliases) }
        if !recognizedScoreLabels.isEmpty { score += 7; reasons.append("包含已知成绩列标题") }
        let plausibleScoreColumns = columns.filter { column in
            let values = (firstDataRow...sampleEnd).compactMap { ValueNormalizer.optionalText(worksheet.value(row: $0, column: column.column)) }
            guard !values.isEmpty else { return false }
            let scoreLike = values.filter { parseNumber($0) != nil || parseScoreStatus($0) != nil }.count
            return Double(scoreLike) / Double(values.count) >= 0.6
        }
        if !plausibleScoreColumns.isEmpty { score += min(plausibleScoreColumns.count * 2, 6); reasons.append("后续数据中有\(plausibleScoreColumns.count)列呈现数值或成绩状态") }
        if !identityLabels.isEmpty {
            let textual = identityLabels.contains { column in
                (firstDataRow...sampleEnd).compactMap { ValueNormalizer.optionalText(worksheet.value(row: $0, column: column.column)) }.contains { parseNumber($0) == nil }
            }
            if textual { score += 2; reasons.append("身份字段下方包含文本值") }
        }
        let populated = columns.filter { !$0.displayLabel.isEmpty }.count
        if populated <= 1 { score -= 4; reasons.append("表头内容稀少，可能只是标题行") }
        if identityLabels.isEmpty { score -= 5; reasons.append("没有识别到学生身份字段") }
        if recognizedScoreLabels.isEmpty && plausibleScoreColumns.isEmpty { score -= 4; reasons.append("没有发现明确或可能的成绩列") }
        return (score, reasons)
    }

    private func looksLikeScoreColumn(_ column: Int, selection: TableSelection, worksheet: RawWorksheet) -> Bool {
        let start = selection.headerRows.upperBound + 1
        let end = min(selection.dataRows.upperBound, start + 19)
        guard start <= end else { return false }
        let values = (start...end).compactMap { ValueNormalizer.optionalText(worksheet.value(row: $0, column: column)) }
        guard !values.isEmpty else { return false }
        return Double(values.filter { parseNumber($0) != nil || parseScoreStatus($0) != nil }.count) / Double(values.count) >= 0.6
    }

    private func proposedScoreLabel(for column: SourceColumn) -> String {
        let general = Self.scoreAliases.union(Self.totalAliases).union(Self.statusAliases).union(Self.commentAliases)
        let components = column.headerComponents.filter { !general.contains(ValueNormalizer.normalizedHeader($0)) }
        if let label = components.last, !label.isEmpty {
            let normalized = ValueNormalizer.normalizedHeader(label)
            if Self.totalAliases.contains(normalized) { return label }
            let edgeCharacters = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "-_:：()（）[]【】"))
            let markers = ["总成绩", "成绩", "分数", "得分", "总分", "score_value", "scorevalue", "score", "分"]
            for marker in markers {
                guard let range = label.range(of: marker, options: .caseInsensitive) else { continue }
                let before = String(label[..<range.lowerBound]).trimmingCharacters(in: edgeCharacters)
                let after = String(label[range.upperBound...]).trimmingCharacters(in: edgeCharacters)
                let subject = before.isEmpty ? after : before
                if !subject.isEmpty { return subject }
            }
            return label
        }
        if let total = column.headerComponents.last(where: { Self.totalAliases.contains(ValueNormalizer.normalizedHeader($0)) }) {
            return total
        }
        return column.displayLabel.isEmpty ? "第\(column.column)列" : column.displayLabel
    }

    private func proposedSummaryRows(worksheet: RawWorksheet, selection: TableSelection, columns: [SourceColumn]) -> Set<Int> {
        let markers = ["合计", "总计", "平均分", "平均", "最高分", "最低分", "人数", "统计", "说明", "备注", "注：", "注:"]
        let identityColumns = columns.filter { column in
            guard let role = GradeImportAliasDictionary().identityRole(for: column.displayLabel) else { return false }
            return role == .studentID || role == .studentNumber || role == .name
        }
        var rows = Set<Int>()
        let boundedEnd = min(selection.dataRows.upperBound, selection.dataRows.lowerBound + 499)
        guard selection.dataRows.lowerBound <= boundedEnd else { return rows }
        // 大表（500+ 行）的说明/合计往往在最末尾，前面只抽样 500 行会漏掉。
        let tailStart = max(selection.dataRows.lowerBound, selection.dataRows.upperBound - 19)
        let scannedRows = Set(Array(selection.dataRows.lowerBound...boundedEnd) + Array(tailStart...selection.dataRows.upperBound))
        for row in scannedRows.sorted() {
            let values = columns.compactMap { ValueNormalizer.optionalText(worksheet.value(row: row, column: $0.column)) }
            if values.isEmpty { continue }
            let marker = values.contains { value in markers.contains(where: { value.contains($0) }) }
            let hasIdentity = identityColumns.contains { ValueNormalizer.optionalText(worksheet.value(row: row, column: $0.column)) != nil }
            if marker && (!hasIdentity || values.count < max(3, columns.count / 3)) { rows.insert(row) }
        }
        return rows
    }

    private func inferredMetadata(workbook: RawWorkbook, worksheet: RawWorksheet, beforeRow: Int) -> [String: String] {
        let title = worksheet.cells.filter { $0.address.row < beforeRow }.sorted { $0.address < $1.address }
            .compactMap { ValueNormalizer.optionalText($0.value) }.first
        var values: [String: String] = [:]
        if let title { values["examTitle"] = title }
        if let className = CurrentClassExtractor.extract(from: title ?? workbook.sourceFilename) { values["className"] = className }
        if let year = CurrentClassExtractor.extractSchoolYear(from: title ?? workbook.sourceFilename) { values["schoolYear"] = year }
        return values
    }

    private func parseNumber(_ value: String) -> Double? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let plainPattern = #"^[+-]?(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)(?:[eE][+-]?[0-9]+)?$"#
        let groupedPattern = #"^[+-]?[0-9]{1,3}(?:,[0-9]{3})+(?:\.[0-9]+)?$"#
        guard let plain = try? NSRegularExpression(pattern: plainPattern), let grouped = try? NSRegularExpression(pattern: groupedPattern) else { return nil }
        let range = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
        guard plain.firstMatch(in: trimmed, range: range) != nil || grouped.firstMatch(in: trimmed, range: range) != nil,
              let number = Double(trimmed.replacingOccurrences(of: ",", with: "")), number.isFinite else { return nil }
        return number
    }

    private func parseScoreStatus(_ value: String?) -> ScoreStatus? {
        guard let value = ValueNormalizer.optionalText(value)?.lowercased() else { return nil }
        // 「5，剔除」这类写法带分值前缀，先判关键字再退回精确匹配。
        if value.contains("剔除") || value.contains("excluded") { return .excluded }
        if value.contains("未扫") || value.contains("未扫描") || value.contains("unscanned") { return .unscanned }
        return switch value {
        case "缺考", "缺席", "absent", "abs", "未参加": .absent
        case "免考", "免试", "exempt", "excused": .exempt
        case "正常", "已评分", "scored", "score": .scored
        default: nil
        }
    }

    private func normalizeName(_ value: String) -> String {
        value.precomposedStringWithCanonicalMapping.split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
    }

    /// 班级名只用于确认「整班」是否一致，不该因为全角/半角括号或多余空格
    /// 把一整份成绩表判成身份冲突。归一化后比较：宽度、空格、括号、年级写法。
    private func classNamesMatch(_ lhs: String, _ rhs: String) -> Bool {
        normalizedClassKey(lhs) == normalizedClassKey(rhs)
    }

    private func normalizedClassKey(_ value: String) -> String {
        let folded = value.folding(options: [.widthInsensitive, .caseInsensitive], locale: nil)
        var text = folded
        // 七年级/七1班 与 初一（1）班 是同一个班，两种写法都要能对上。
        text = text.replacingOccurrences(of: "七年级", with: "初一")
            .replacingOccurrences(of: "八年级", with: "初二")
            .replacingOccurrences(of: "九年级", with: "初三")
        if let first = text.first, ["七", "八", "九"].contains(first) {
            let rest = text.dropFirst()
            if let next = rest.first, next.isNumber || "一二三四五六七八九十（(".contains(next) {
                let mapped = ["七": "初一", "八": "初二", "九": "初三"][String(first)] ?? String(first)
                text = mapped + rest
            }
        }
        let stripped = text
            .replacingOccurrences(of: "年级", with: "")
            .replacingOccurrences(of: "级", with: "")
        let ignored = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "()（）[]【】-—_"))
        let compact = String(String.UnicodeScalarView(stripped.unicodeScalars.filter { !ignored.contains($0) }))
        // 「初一八班」与「初一（8）班」指同一班；两侧对称转换，不会误并不同班级。
        let numerals: [Character: String] = ["一": "1", "二": "2", "三": "3", "四": "4", "五": "5", "六": "6", "七": "7", "八": "8", "九": "9", "十": "10"]
        return String(compact.map { numerals[$0] ?? String($0) }.joined())
    }

    private func operationSignature(_ operation: GradeRecordOperation, comment: String?, classRank: Int?, schoolRank: Int?, classRankScope: GradeRankScope, schoolRankScope: GradeRankScope) -> String {
        let action: String
        switch operation { case .setScore(let score): action = "score:\(score)"; case .setStatus(let status): action = "status:\(status.rawValue)"; case .noChange: action = "noChange" }
        return action + "|" + (comment ?? "") + "|class:\(classRank.map(String.init) ?? ""):\(classRankScope.rawValue)|school:\(schoolRank.map(String.init) ?? ""):\(schoolRankScope.rawValue)"
    }

    private func fieldDisplayName(_ field: GradeIdentityField) -> String {
        switch field { case .studentID: "学生内部 ID"; case .studentNumber: "学号"; case .name: "姓名"; case .className: "班级" }
    }

    private static let scoreAliases: Set<String> = GradeHeaderLexicon.score
    private static let subjectAliases: Set<String> = GradeHeaderLexicon.subject
    private static let totalAliases: Set<String> = GradeHeaderLexicon.total
    private static let statusAliases: Set<String> = GradeHeaderLexicon.status
    private static let commentAliases: Set<String> = GradeHeaderLexicon.comment
    private static let nonGradeAliases: Set<String> = GradeHeaderLexicon.nonGrade
}
