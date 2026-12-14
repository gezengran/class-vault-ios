# 实现任务 Step 2：成绩首页（考试列表）+ 考试详情（单科榜）

前置：Step 1 已完成（`GradeScoreEdit.comment`、`GradeStatsService`、编辑页评语/只读名次）。

目标：把当前「班级 + 一个大矩阵」的 `GradesView` 拆成「考试列表 → 考试详情（学科 chips + 单科榜）」；总表保留为详情里的「全部」。**不要动导入向导、不要改数据库 schema。**

## 约束

- 项目：`/Users/Yekai/Projects/class-vault-ios`，Swift 6 / iOS 17 / SwiftUI。
- **不新建文件**（pbxproj 非同步）。新视图写在 `TeacherWorkbench/UI/GradesView.swift`；ViewModel 改动写在 `UI/ViewModels.swift`；颜色改 `UI/DesignSystem.swift`。
- 不改 `project.pbxproj`、不改导入 pipeline、不改 docs/。
- 不 commit / push。
- 单元测试只跑 `TeacherWorkbenchTests`，UI 测试不跑。

## 1. GradeViewModel

`TeacherWorkbench/UI/ViewModels.swift`：

- 新增 `@Published var exams: [ExamSummary] = []`。
- `load()` 中在拿到 classes 后调用 `repository.listExams(classID: selectedClassID)`；按 `examDate` 倒序，空日期排最后（再按 `updatedAt`）。
- `selectClass` 时同步重新加载 exams。
- 新增纯查询 helper（便于测试）：
  ```swift
  static func assessments(in gradebook: ClassGradebook, examID: String) -> [AssessmentSummary]
  ```
  过滤 `assessment.examID == examID`。
- 新增 `func totalAssessment(for examID: String) -> AssessmentSummary?`：该考试下 `kind == .total` 的第一项。

## 2. 成绩首页

`TeacherWorkbench/UI/GradesView.swift` 的 `GradesView` body：

- 保留班级卡、加载态、空状态。
- 删除现有的「班级名 + 测验数 + 直接铺矩阵」结构，改为：
  - 区块标题「本学期考试」，右侧考试数。
  - 每个 `ExamSummary` 一张卡：日期 `MM/DD`、考试名、`N 个学科 · 实考 a/b 人 · 总分均分 X`。
    - 学科数 = 该 exam 下的 assessments 数（排除 total）。
    - 实考 = 该 exam 下至少有一科 `scored` 的学生数；b = 班级学生数。
    - 总分均分：优先 `kind == .total` 的 assessment，用 `GradeStatsService.stats(for:students:)`；没有 total 时显示 `—`。
  - 卡片用 `NavigationLink` 进入 `ExamDetailView(viewModel:exam:)`。
  - 没有考试时显示「还没有测验」+ 现有空状态与导入按钮。
- 已归档 assessment 区块保留在页面底部，逻辑不变。
- 工具栏（导入/导出）保留；导出仍用当前班级成绩册，不要求按考试导出。

## 3. 考试详情

在同一文件新增 `struct ExamDetailView: View`：

- 入参：`@ObservedObject var viewModel: GradeViewModel`、`let exam: ExamSummary`。
- 数据：从 `viewModel.gradebook` 过滤出该考试的 assessments；学生沿用 gradebook.students。
- 顶部概览卡：
  - 日期 · 班级 · 学科数
  - 四个统计块：均分 / 最高 / 最低 / 及格率（用 `GradeStatsService`，针对当前选中的 assessment）
  - 小字：`统计基数 N 人，不含缺考/未扫/剔除`（按实际状态计数拼）
  - 没有数据时显示 `—`，不要显示 0。
- 学科 chips：`全部` + `总分`（如有）+ 各学科；横向滚动，选中实心蓝。
  - 单科考试（assessments 只有一科且无 total）隐藏「全部」「总分」。
- 选中学科（非「全部」）：
  - 表头：名次 / 学生 / 分数 / 班·校名次（当前学科）
  - 行按分数降序（scored 优先，其余按状态标签），前三名金/银/铜
  - 缺考/免考/未扫/剔除：名次 `—`，分数位置显示状态标签
  - 有评语时姓名下方显示评语气泡（`comment`）
  - 点行 → 现有 `GradeScoreEditorView`（通过 `GradeEditContext`）
- 选中「全部」：复用现有矩阵表（把 `gradebookTable` 改成接受 assessments 参数并在这里调用），保留横向滚动。
- 右上「…」菜单：对当前选中的 assessment 提供「归档此测验项」；`全部` 时对每个 assessment 提供子菜单或先不提供，保持简单。
- 从详情返回首页时，用 `onAppear { viewModel.load() }` 刷新统计即可（避免额外状态管理）。

## 4. 设计系统

`TeacherWorkbench/UI/DesignSystem.swift`：

- 仅调整颜色值以匹配整改稿：
  - `success` → `Color(red: 0x13/255, green: 0x70/255, blue: 0x2F/255)`（#13702F）
  - `warning` 保持；新增 `static let danger = Color(red: 0x9F/255, green: 0x12/255, blue: 0x39/255)`
- 不要求本批实现暗色模式或动态字体布局切换。

## 5. 测试

在 `TeacherWorkbenchTests/TeacherWorkbenchTests.swift` 增加：

1. `testAssessmentsFilteredByExamID`
   - 构造一个 `ClassGradebook`（可直接用领域模型，不需要数据库），两个 exam 各两个 assessment。
   - 断言 `GradeViewModel.assessments(in:examID:)` 只返回对应两项。
2. `testTotalAssessmentLookup`（如果 helper 是 static/pure，则直接测）。

如果 helper 依赖 `GradeViewModel` 的 @MainActor，改成 `nonisolated static` 或在测试里 `@MainActor`。

## 6. 验证

```bash
xcodebuild test -project TeacherWorkbench.xcodeproj -scheme TeacherWorkbench \
  -destination 'platform=iOS Simulator,name=iPhone 17' \
  -derivedDataPath /tmp/tw-sim CODE_SIGNING_ALLOWED=NO SUPPORTED_PLATFORMS=iphonesimulator \
  -only-testing:TeacherWorkbenchTests 2>&1 | tail -30
```

必须 `** TEST SUCCEEDED **`；若 UI 编译报错，先修到能编译。

## 7. 交付

报告：改了哪些文件、首页/详情结构、统计如何取数、测试结果、未做的部分（导入向导、分布/趋势、总表冻结表头）。
