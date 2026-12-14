# 实现任务 Step 5：删除空考试

背景：用户设备上出现「周测试」「Test」两场 0 学科的考试。来源是旧导入流程在 `exam` 表里创建、但没有 assessment 的孤儿记录；`listExams` 只按 `status = 'active'` 返回，所以一直显示。

目标：在成绩首页给「0 学科」的考试提供删除入口；有学科的考试禁止删除（避免误删成绩）。

## 约束

- 项目：`/Users/Yekai/Projects/class-vault-ios`，main 分支，不新建分支、不 commit。
- 不新建文件；不改 `project.pbxproj`、docs/、导入 pipeline。
- 允许文件：`Core/StudentRepository.swift`、`Data/SQLiteStudentRepository.swift`、`Data/EncryptedDatabaseService.swift`、`UI/ViewModels.swift`、`UI/GradesView.swift`、`TeacherWorkbenchTests/TeacherWorkbenchTests.swift`。
- 单元测试只跑 `TeacherWorkbenchTests`；模拟器不可用就跳过并报告。

## 1. 数据层

`EncryptedDatabaseService` 增加：

```swift
public func deleteExamIfEmpty(examID: String) throws
```

行为（单事务）：

1. 查 exam 是否存在且 `status == 'active'`，否则 `throw DatabaseError.recordNotFound`。
2. `SELECT COUNT(*) FROM assessment WHERE exam_id = ?`；
   - 大于 0 → `throw DatabaseError.invalidGradeEdit`（有学科，禁止删除）。
3. `DELETE FROM exam_participation WHERE exam_id = ?`（清理可能残留的参考记录）。
4. `DELETE FROM exam WHERE exam_id = ?`。
5. 不删 import_batch / change_event 历史；不级联其他表。

`GradeRepository` 协议加 `func deleteExamIfEmpty(examID: String) throws`，`SQLiteStudentRepository` 透传。

## 2. ViewModel

`GradeViewModel`：

```swift
func deleteEmptyExam(_ exam: ExamSummary) throws {
    try repository.deleteExamIfEmpty(examID: exam.id)
    try loadExams()
    try loadGradebook()
}
```

## 3. UI

`GradesView` 的考试卡：

1. 卡内容保持 NavigationLink；在卡片右侧、chevron 之前加一个 `Menu`（`ellipsis` 图标），类似学生列表的操作菜单。
   - 仅当该考试 `subjectCount == 0` 时，菜单里有 `删除空考试`（destructive）。
   - 有学科时不显示菜单，或菜单项禁用并提示「该考试已有学科，暂不支持删除」。
2. 0 学科的考试卡：
   - 日期块右侧或标题旁加一个中性小标签 `空考试`；
   - 副标题已经是 `0 个学科 · 实考 0/49 人 · 总分均分 —`，保持不变。
3. 删除走 `confirmationDialog`：
   - 标题：`删除「\(exam.title)」？`
   - 说明：`这场考试没有任何学科和成绩，删除后不可恢复。`
   - 按钮 `删除`（destructive）/ `取消`。
4. 删除成功不弹全局 alert；失败用现有 `errorMessage` alert。
5. 删除后 `viewModel.exams` 刷新，卡片消失。

注意 NavigationLink 与 Menu 的点击区域：Menu 放在 NavigationLink 外部，避免点菜单触发跳转。

## 4. 测试

`TeacherWorkbenchTests` 增加：

1. `testDeleteEmptyExamRemovesOrphanExam`
   - 用现有 fixture 建班级；直接 SQL 插入一条 exam（无 assessment）；
   - `repository.listExams(classID:)` 包含它；
   - 调 `deleteExamIfEmpty` 后不再包含；
   - 再删一次应抛 `recordNotFound`。
2. `testDeleteExamWithAssessmentsIsRejected`
   - 建一条 exam + 一条 assessment；
   - `XCTAssertThrowsError(try repository.deleteExamIfEmpty(examID:))`；
   - 考试仍存在。

测试里插入 exam 的 SQL 可参考现有 `testV8ParticipationLifecycleAcrossSubjects` 的写法（`INSERT INTO exam (exam_id, class_id, title, exam_date, school_term, status, created_at, updated_at) VALUES (...)`）。

## 5. 验证

```bash
xcodebuild test -project TeacherWorkbench.xcodeproj -scheme TeacherWorkbench \
  -destination 'platform=iOS Simulator,name=iPhone 17' \
  -derivedDataPath /tmp/tw-sim CODE_SIGNING_ALLOWED=NO SUPPORTED_PLATFORMS=iphonesimulator \
  -only-testing:TeacherWorkbenchTests 2>&1 | tail -30
```

必须 `** TEST SUCCEEDED **`；模拟器不可用则报告错误并跳过。

## 6. 报告

- 数据层删除规则；
- 菜单与确认文案；
- 测试结果；
- 是否影响归档/导入其他路径。
