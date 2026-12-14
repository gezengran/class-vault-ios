# 实现任务 Step 6：恢复性别配色 + 学生按拼音排序

用户反馈：
1. 学生首页头像/性别色被上一轮去掉了，实际使用需要恢复（男生蓝、女生玫红）。
2. 学生列表不是按拼音排序（现在按 Unicode，刘排在华、卞前面）。需要按拼音：卞 < 华 < 刘 < 吴。

## 约束

- 项目：`/Users/Yekai/Projects/class-vault-ios`，main 分支，不新建分支、不 commit。
- 不新建文件；不改 `project.pbxproj`、docs/、导入 pipeline。
- 允许文件：`Core/ValueNormalizer.swift`、`UI/StudentListView.swift`、`Data/EncryptedDatabaseService.swift`、`TeacherWorkbenchTests/TeacherWorkbenchTests.swift`。
- 单元测试只跑 `TeacherWorkbenchTests`；模拟器不可用就报告并跳过。

## 1. 恢复性别配色

`UI/StudentListView.swift` 的 `StudentCardView`：

- 重新使用 `StudentGenderAppearance(gender: student.gender)`：
  - 头像 `InitialBadge(text: student.name, size: 52, color: appearance.accent)`（男蓝 / 女玫红 / 其他紫）。
  - 性别标签文字用 `appearance.accent`，底色 `appearance.accent.opacity(0.12)`，恢复原来的胶囊样式。
- 卡片本身保持中性（`AppTheme.surface` + 中性描边），**不要**恢复左侧彩色竖条和整卡性别底色——只恢复头像与性别标签的颜色。
- `StudentGenderAppearance` 已在 `DesignSystem.swift`，不用改。

## 2. 拼音排序

### 2.1 排序键

`Core/ValueNormalizer.swift` 增加（`enum ValueNormalizer` 内）：

```swift
/// 中文姓名的拼音排序键：Any-Latin 转写后去声调、转小写。
/// 非中文保持原样（转写后通常等于自身）。
static func pinyinSortKey(_ text: String) -> String {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return "" }
    let latin = trimmed.applyingTransform(.toLatin, reverse: false) ?? trimmed
    return latin.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "zh_CN"))
}
```

再增加一个比较器：

```swift
/// 姓名按拼音升序；拼音相同按学号、再按原姓名稳定排序。
static func isOrderedBeforeByPinyin(nameA: String, numberA: String?, nameB: String, numberB: String?) -> Bool
```

- 先比 `pinyinSortKey(name)`；不同则返回 `<`。
- 相同则比 `studentNumber`（nil 排后）；再相同用原姓名 `<` 兜底。

### 2.2 应用位置

`Data/EncryptedDatabaseService.swift`：

1. `listStudents(search:className:)` 返回前，对结果数组按上面的比较器排序（替换/补充现有 SQL 的 `ORDER BY s.name COLLATE NOCASE`；SQL 可以保留，Swift 再稳定排序一次）。
2. `classGradebook(classID:)` 里构造的 `students` 数组同样按拼音排序，保证成绩册行顺序一致。
3. 其他列表（联系人等）不要动。

### 2.3 测试

`TeacherWorkbenchTests` 增加：

```swift
func testPinyinSortKeyOrdersChineseNames()
```

- 输入 `["刘文轩", "华奕婷", "卞祎辰", "吴坤锐"]`
- 按 `ValueNormalizer.pinyinSortKey` 排序后应为 `["卞祎辰", "华奕婷", "刘文轩", "吴坤锐"]`。
- 再断言 `pinyinSortKey("刘") < pinyinSortKey("吴")` 且 `pinyinSortKey("卞") < pinyinSortKey("华")`。
- 可选：`testPinyinComparatorUsesStudentNumberAsTieBreaker`，同名不同学号时按学号升序。

如果现有测试里已有学生导入 fixture（`writeSyntheticCSV`），可再加一个仓储级测试：导入 4 个学生后 `listStudents` 返回拼音顺序；不做也行，纯函数测试足够。

## 3. 验证

```bash
xcodebuild test -project TeacherWorkbench.xcodeproj -scheme TeacherWorkbench \
  -destination 'platform=iOS Simulator,name=iPhone 17' \
  -derivedDataPath /tmp/tw-sim CODE_SIGNING_ALLOWED=NO SUPPORTED_PLATFORMS=iphonesimulator \
  -only-testing:TeacherWorkbenchTests 2>&1 | tail -30
```

必须 `** TEST SUCCEEDED **`；模拟器不可用则报告错误并跳过。

## 4. 报告

- 性别配色恢复到哪些元素；
- 拼音键实现与排序应用点；
- 测试结果；
- 是否有排序性能问题（说明当前规模）。
