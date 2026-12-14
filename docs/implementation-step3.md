# 实现任务 Step 3：学生页班级 chips + 去性别配色；总表汇总行与列排序

前置：Step 1/2 已完成并通过 51 个单测（评语、统计服务、考试列表/详情）。

本批两个区域，都是 UI 层，不改数据库 schema、不改导入 pipeline。

## 约束

- 项目：`/Users/Yekai/Projects/class-vault-ios`，Swift 6 / iOS 17 / SwiftUI。
- 不新建文件；不修改 `project.pbxproj`；不改 docs/；不 commit/push。
- 允许文件：`UI/StudentListView.swift`、`UI/ViewModels.swift`、`UI/GradesView.swift`、`UI/DesignSystem.swift`、`TeacherWorkbenchTests/TeacherWorkbenchTests.swift`。
- 单元测试只跑 `TeacherWorkbenchTests`；UI 测试不跑（当前环境跑不了）。

## A. 学生页（08 屏）

`TeacherWorkbench/UI/StudentListView.swift` + `UI/ViewModels.swift`：

1. **班级从工具栏菜单改为 chips 行**
   - 删除工具栏里的 `classFilter` 菜单按钮。
   - 在搜索框下方加一行横向滚动 chips：`全部` + 每个班级；当前选中实心强调色，其余浅底。
   - chips 显示人数：`全部 96`、`初一（8） 49` 这种格式（人数来自 ViewModel）。
2. **人数数据**
   - `StudentListViewModel` 增加 `@Published var classCounts: [String: Int] = [:]`（key 用班级名，`""` 表示全部）。
   - `load()` 时在拿到 `classNames` 后，为每个班级名调用一次
     `repository.listStudents(search: nil, className: name)` 取 count；另外用 `className: nil` 取全部人数。
   - 班级很多时这段是 N+1 查询，但当前规模可接受；加注释说明。
   - 保持搜索与班级筛选取交集（现有行为）。
3. **去掉性别配色**
   - 学生卡头像统一：`InitialBadge(text: name, size: 52, color: AppTheme.accent)`，不要再按性别取色。
   - 删除卡片左侧彩色竖条（`.overlay(alignment: .leading)` 的 Capsule）和按性别变化的边框/阴影；统一用中性卡片样式（`AppTheme.surface` + 中性描边）。
   - 性别只保留一个中性文字标签：灰底（`Color.secondary.opacity(0.12)`）、次要文字色，不要用蓝/玫红。
   - `StudentGenderAppearance` 如无其他引用可保留类型但不再用于学生卡；若删除会牵连学生详情，先不要删类型。

## B. 总表（04 屏）

`TeacherWorkbench/UI/GradesView.swift` 的 `ExamDetailView` + 矩阵表：

1. **底部汇总行**
   - 在「全部」矩阵表最后加一行固定样式汇总：
     - 左列「汇总」；
     - 总分列显示总分均分（取 `kind == .total` 的 assessment 统计；没有总分项显示 `—`）；
     - 其余列显示该学科均分（用 `GradeStatsService`）。
     - 汇总行下方或行内加小字 `统计基数 N 人`（用总分项或第一科的 base；没有数据时 `—`）。
   - 汇总行背景用 `AppTheme.secondarySurface.opacity(0.6)`，字重 semibold。
2. **点列头排序**
   - 在矩阵表头（学科列）加 `Button`：点击后按该列分数排序学生，再点切换升/降序；表头显示 `↑`/`↓`。
   - 默认按总分降序；没有总分项时按第一科降序。
   - 排序只影响显示顺序，不改数据。
   - 缺考/免考/未扫/剔除的学生排在有分数学生之后（按状态名稳定排序）。
   - 维护 `@State private var sortAssessmentID: String?` 和 `@State private var sortAscending = false`。
3. **不做**：冻结表头/冻结姓名列（SwiftUI 横向+纵向同步复杂，留到后续），在代码里加注释 `// TODO: 固定表头与姓名列（设计稿 #16）`。

## C. 测试

`TeacherWorkbenchTests/TeacherWorkbenchTests.swift`：

- 为排序逻辑抽出纯函数（建议放在 `GradesView.swift` 的 `ExamDetailView` 里做成 `nonisolated static func sortedStudents(...)`，或放到 `ViewModels.swift` 的 helper），测试：
  1. 按总分降序：分数高的在前，缺考在最后；
  2. 切换升序后顺序反转，但缺考仍在最后；
  3. 并列分数保持原有相对顺序（稳定排序）。
- 班级计数不做 DB 测试（N+1 查询，靠手工验证）。

## D. 验证

```bash
xcodebuild test -project TeacherWorkbench.xcodeproj -scheme TeacherWorkbench \
  -destination 'platform=iOS Simulator,name=iPhone 17' \
  -derivedDataPath /tmp/tw-sim CODE_SIGNING_ALLOWED=NO SUPPORTED_PLATFORMS=iphonesimulator \
  -only-testing:TeacherWorkbenchTests 2>&1 | tail -30
```

必须 `** TEST SUCCEEDED **`。如果模拟器不可用，报告具体错误并跳过，不要改测试目标。

## E. 报告

- 学生页结构与人数取法；
- 汇总行口径、排序状态机；
- 测试结果；
- 未做的冻结表头说明。
