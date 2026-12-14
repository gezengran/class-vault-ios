# 实现任务 Step 1：评语字段 + 统计服务 + 编辑页行为

目标：把设计方案里「评语可编辑」「统计口径统一」「编辑页名次只读 / 状态切换不丢分」落到现有 SwiftUI 代码里。**这是第一批，只做下面列出的范围**，不要顺手改成绩首页/导入向导。

## 约束

- 项目：`/Users/Yekai/Projects/class-vault-ios`，Swift 6，iOS 17，SwiftUI。
- **不要新建文件**（xcodeproj 不是 filesystem-synchronized，新增文件会导致编译失败）。把新类型放进已有文件：
  - `GradeStats` / `GradeStatsService` → `TeacherWorkbench/UI/ViewModels.swift`
  - 其余改动在 `Core/DomainModels.swift`、`Data/EncryptedDatabaseService.swift`、`UI/GradesView.swift`、`TeacherWorkbenchTests/TeacherWorkbenchTests.swift`
- **不要修改** `project.pbxproj`、数据库 schema、导入 pipeline、docs/ 下的设计文件。
- **不要 git commit / push**。
- 保持现有代码风格：4 空格缩进，中文界面文案，错误用 `DatabaseError.invalidGradeEdit` / `staleGradeEdit`。
- 单元测试只用现有测试 target；UI 测试目前是坏的，不要跑、不要修。

## 1. `GradeScoreEdit` 增加评语

`TeacherWorkbench/Core/DomainModels.swift`：

- 增加 `public let comment: String?`，放在 `scoreStatus` 之后。
- `init` 增加 `comment: String? = nil`，默认值保证现有调用不报错。
- `CodingKeys` 和 `init(from:)` 增加 `comment`，解码用 `decodeIfPresent`。
- 语义写进注释：`nil` = 不修改已有评语；空字符串/纯空白 = 清除；非空 = 替换。编辑器总是显式传入当前文本。

## 2. 持久化评语

`TeacherWorkbench/Data/EncryptedDatabaseService.swift` 的 `saveGradeScore`：

- 在构造 `updated` 记录前解析：
  ```swift
  let resolvedComment: String?
  if let raw = edit.comment {
      let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      resolvedComment = trimmed.isEmpty ? nil : trimmed
  } else {
      resolvedComment = stored?.comment
  }
  ```
- `StoredScoreRecord(... comment: resolvedComment ...)`，替换现在的 `stored?.comment`。
- 删除分支（`.unscored` 且两名次都为 nil）保持原评语不动。
- 不要改 SQL、不要加列（`student_score.comment` 已存在）。

## 3. 统计服务

在 `TeacherWorkbench/UI/ViewModels.swift` 末尾增加（不要新建文件）：

```swift
struct GradeScoreBand: Identifiable, Equatable, Sendable {
    let id: String        // "<60%" 等
    let label: String
    let count: Int
}

struct GradeStats: Equatable, Sendable {
    let base: Int              // 已评分人数（统计基数）
    let average: Double?
    let highest: Double?
    let lowest: Double?
    let passRate: Double?      // 0...1，base == 0 时为 nil
    let excellentRate: Double?
    let bands: [GradeScoreBand]
}

enum GradeStatsService {
    /// 及格线/优秀线默认按满分比例：60% / 85%。
    static func stats(
        for assessment: AssessmentSummary,
        students: [ClassGradebookStudent],
        passLine: Double? = nil,
        excellentLine: Double? = nil
    ) -> GradeStats

    /// 纯函数版本，便于测试。
    static func stats(
        scores: [Double],
        maximumScore: Double,
        passLine: Double,
        excellentLine: Double
    ) -> GradeStats
}
```

规则：

- 只统计 `scoreStatus == .scored` 且 `scoreValue != nil` 的格子；缺考/免考/未扫/剔除/未录入不计入 `base`。
- `passLine` 缺省 = `maximumScore * 0.6`，`excellentLine` 缺省 = `maximumScore * 0.85`。
- 分数段按满分比例：`<60%`、`60%–70%`、`70%–85%`、`≥85%`；四个 `count` 之和必须等于 `base`。
- `average` 保留原始 Double（展示层再格式化），`highest/lowest` 用 min/max。
- 空集合返回 `base = 0`，其余可选值为 nil，bands 计数全 0。
- 不修改 `GradeViewModel` 的已有行为；本批只提供服务和测试。

## 4. 编辑成绩页

`TeacherWorkbench/UI/GradesView.swift` 里的 `GradeScoreEditorView`：

1. **评语**
   - 新增 `@State private var commentText: String`，用 `context.cell.comment ?? ""` 初始化。
   - 在「名次」之后加 Section「评语」：`TextField("评语（可选）", text: $commentText, axis: .vertical)`，`lineLimit(3...6)`。
   - 限制 200 字：`onChange` 截断，右下角显示 `\(commentText.count) / 200`。
   - 构造 `GradeScoreEdit` 时传 `comment: commentText`。

2. **状态切换不丢分**
   - 现在切到非「已评分」就清空 `scoreText` 的逻辑去掉。
   - 分数输入框在非「已评分」时置灰不可编辑，但仍显示原值（如果有）。
   - 保存时：若 `scoreStatus != .scored` 且原来 `scoreText` 非空且能解析成数字，先弹确认 `保存后将清除原分数 \(值)。`，确认后再走原来的保存；取消则停在页面。
   - 用 `confirmationDialog` 或 `alert` 实现，别用两次点击的土办法。

3. **名次只读 + 手动覆盖**
   - 默认：班名次 / 校名次显示为只读文本（灰底），旁边 `手动覆盖` 文字按钮。
   - 点「手动覆盖」后才显示原来的 TextField，并显示提示 `手动名次不会改变其他学生的名次。`
   - 只读态直接展示 `classRankText` / `schoolRankText`（空显示 `—`）。
   - 范围菜单保留（学科排名 / 总分排名），当前值必须与数字一致；这部分不用改数据模型。
   - 不要求实现「名次自动重算」——只做 UI 只读与覆盖开关。

4. 删除按钮与乐观锁逻辑保持不变。

## 5. 测试

`TeacherWorkbenchTests/TeacherWorkbenchTests.swift` 增加：

1. `testGradeScoreCommentPersistsAndClears`
   - 用现有测试 fixture 建一个 assessment + student（参考文件里 `saveGradeScore` 的用法，例如第 711 行附近）。
   - 保存 `comment: "计算题失分"`，重新读 `classGradebook`，断言 cell.comment 一致。
   - 再保存 `comment: ""`，断言 comment 为 nil。
   - 再保存 `comment: nil`（不传），断言 comment 不被清空（保持 nil 或原值，按上面语义）。

2. `testGradeStatsBandsRatesAndBase`
   - 直接调用 `GradeStatsService.stats(scores: [98,96,60,59,30,0], maximumScore: 100, passLine: 60, excellentLine: 85)`。
   - 断言 `base == 6`、`average == 57.166...`（用精度 0.001）、及格率 `3/6`、优秀率 `2/6`。
   - 断言四个 band 计数之和 == 6，且 `<60%` 包含 0/30/59。

3. `testGradeStatsEmptyAndMaximumScoreScaling`
   - 空数组：base 0、rate nil、bands 全 0。
   - `maximumScore = 150` 时，passLine 默认应为 90（用 students 版本或显式断言换算）。

## 6. 验证

在项目根目录运行（只跑单元测试）：

```bash
xcodebuild test \
  -project TeacherWorkbench.xcodeproj \
  -scheme TeacherWorkbench \
  -destination 'platform=iOS Simulator,name=iPhone 17' \
  -derivedDataPath /tmp/tw-sim \
  CODE_SIGNING_ALLOWED=NO SUPPORTED_PLATFORMS=iphonesimulator \
  -only-testing:TeacherWorkbenchTests 2>&1 | tail -30
```

必须看到 `** TEST SUCCEEDED **`，且新增用例通过。若编译失败，先修编译，不要扩大范围。

## 7. 交付说明

完成后报告：

- 改了哪些文件、每个文件的关键改动；
- 测试命令的最终结果（贴 `TEST SUCCEEDED` 行和用例数）；
- 有没有偏离本说明的地方。
