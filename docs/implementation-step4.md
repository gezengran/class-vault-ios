# 实现任务 Step 4：考试详情「榜单 / 分布 / 趋势」三段

前置：Step 1/2/3 已完成。`ExamDetailView` 目前只有概览 + chips + 单科榜/矩阵。

目标：在考试详情里加入设计稿 03 屏的分段控件与「分布」「趋势」两个视图。**只改 UI 与纯函数，不改数据库、不改导入 pipeline。**

## 约束

- 项目：`/Users/Yekai/Projects/class-vault-ios`，Swift 6 / iOS 17 / SwiftUI。
- 不新建文件；不改 `project.pbxproj`、docs/、导入 pipeline；不 commit/push；不建分支。
- 允许文件：`UI/GradesView.swift`、`UI/ViewModels.swift`、`TeacherWorkbenchTests/TeacherWorkbenchTests.swift`。
- 使用 Swift Charts：在 `GradesView.swift` 顶部 `import Charts`（iOS 17 可用）。
- 单元测试只跑 `TeacherWorkbenchTests`；模拟器不可用就报告并跳过。

## 1. 分段控件

`ExamDetailView`：

- 新增 `enum ExamDetailTab { case ranking, distribution, trend }` 和 `@State private var tab: ExamDetailTab = .ranking`。
- 概览卡下方放 `Picker("", selection: $tab)` + `.pickerStyle(.segmented)`，三项：`榜单`、`分布`、`趋势`。
- `榜单`：现有内容（chips + 单科榜 / 矩阵）。
- 分布/趋势：只针对**当前选中的单科 assessment**；如果选中的是「全部」，分布/趋势使用总分项（没有总分时用第一科），并在标题里显示该科名。
- 单科考试保持只有「榜单/分布/趋势」，不显示 chips（沿用现有 `isSingleSubjectExam`）。

## 2. 分布

新增 `distributionView(for assessment:)`：

- 用 `GradeStatsService.stats(for:students:)` 的 `bands`（`<60%`、`60%–70%`、`70%–85%`、`≥85%`）。
- 柱状图：`Chart(bands) { BarMark(x: .value("分段", $0.label), y: .value("人数", $0.count)) }`，柱子用强调色，高度自适应，`chartYAxis` 显示整数。
- 图上一行汇总：
  `优秀 X 人 · 及格 Y 人（含优秀）· 低分 Z 人（基数 N）`
  - 优秀 = 分数 ≥ 优秀线；及格 = 分数 ≥ 及格线；低分 = 分数 < 及格线；N = base。
  - 优秀/及格/低分都由 `GradeStatsService` 的 scores 计算；不要自己再写一套分数过滤（可以给服务加只读 `scores` 输出或在本地重复过滤一次，保持口径一致）。
- 点柱子选中该分段：`@State private var selectedBandID: String?`，选中柱子高亮；下方列出该分段学生（姓名 + 分数），按分数降序，最多 20 人，其余显示「还有 N 人」。
- 没有数据时显示「这场考试还没有可统计的分数」。

## 3. 趋势

新增 `trendView(for assessment:)`：

- 取同学科（`subject` 相同，若为 nil 用 title）在本班所有考试中的 assessment：
  - 从 `viewModel.gradebook.assessments` 过滤出 `subject == 当前 subject`（排除 total），按所属考试的 `examDate` 升序。
  - 每个点用 `GradeStatsService.stats(for:students:).average`；平均为 nil 的点跳过。
- 折线图：`Chart(points) { LineMark(x: .value("考试", $0.examTitle), y: .value("均分", $0.average)) }` + `PointMark`；x 轴用考试名（短标签，`lineLimit(1)` 可以不做）。
- 图下方「进退步榜」：
  - 以当前 assessment 与**上一场同科考试**（按日期）为基准；没有上一场时显示「暂无基准考试」。
  - 每名学生：`delta = 基准班名次 − 当前班名次`（正数 = 进步）。基准或当前名次缺失则跳过该生。
  - 取 |delta| 最大的前 10 名，显示 `姓名  ▲3 / ▼2 / —`，正数绿色、负数红色，0 灰色；右侧显示当前班名次。
- 纯函数（放在 `ViewModels.swift`，便于测试）：
  ```swift
  struct ExamSubjectTrendPoint: Identifiable, Equatable, Sendable {
      let id: String          // assessment id
      let examTitle: String
      let average: Double
  }
  struct GradeRankDelta: Identifiable, Equatable, Sendable {
      let id: String          // student id
      let name: String
      let delta: Int
      let currentRank: Int
  }
  enum GradeTrendService {
      static func points(gradebook: ClassGradebook, subject: String) -> [ExamSubjectTrendPoint]
      static func deltas(gradebook: ClassGradebook, current: AssessmentSummary, baseline: AssessmentSummary) -> [GradeRankDelta]
  }
  ```
  - `points` 里按 `assessment.examTitle` 做 x 标签，找不到考试名就用日期或「未命名」。
  - `deltas` 只使用 `classRank`（没有就用 `schoolRank` 不行，保持班名次）；同分同名次直接按存储值。
- 测试：
  1. `points` 对两场同科考试返回 2 个点，按日期升序，跳过无成绩的考试。
  2. `deltas` 用 synthetic gradebook：A 从班 3 → 班 1（+2），B 从班 1 → 班 3（−2），缺名次的 C 不出现。

## 4. 兼容

- 「全部」时如果总分项存在，分段控件的分布/趋势围绕总分项；否则用第一科。
- 保存成绩后 `viewModel.gradebook` 重载，分布/趋势自动刷新。
- 不改首页、学生页、导入页。

## 5. 验证

```bash
xcodebuild test -project TeacherWorkbench.xcodeproj -scheme TeacherWorkbench \
  -destination 'platform=iOS Simulator,name=iPhone 17' \
  -derivedDataPath /tmp/tw-sim CODE_SIGNING_ALLOWED=NO SUPPORTED_PLATFORMS=iphonesimulator \
  -only-testing:TeacherWorkbenchTests 2>&1 | tail -30
```

必须 `** TEST SUCCEEDED **`；模拟器不可用则报告错误并跳过。

## 6. 报告

- 分段控件结构、分布/趋势的数据口径；
- 新增的纯函数与测试；
- 测试结果；
- 没有做的：点击分段跳转完整名单（只做前 20 人截断）、趋势基准考试手动切换。
