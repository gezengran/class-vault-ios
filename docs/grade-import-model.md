# ClassVault 成绩数据模型 v8（落地版）

> 一行 = 一名学生 × 一场考试 × 一个科目。本文件整合 v8 的 11 条改动、实测依据、与现有 v6 schema 的映射、实施顺序。配图见 `grade-model.excalidraw` / `grade-model.png`。

## 0. 依据

- 数据源：`~/Projects/grade-src/grade`（文博 + 新吴初一数学，71 个文件，17 个 Python 脚本 7846 行）
- 本班：**文博初一 8 班（A 班）**，49 人，48 人参与排名，1 人全科「未扫，不计排名」
- 第 1、3、9 节的数字均来自真实文件实测，非估算

## 1. 四种真实文件形态

**A 单科全考生**（`【初一数学阶段练习5】全部考生成绩汇总.xls`，567 行，BIFF8）

- 第 1 行标题；第 2–3 行两级表头：`准考证号 | 自定义考号 | 班级 | 姓名 | 学生属性` + 每学科 5 列（得分/校次/校次进退步/班次/班次进退步）+ 总分同结构
- **末行是注释**：`注：本次考试校次/班次进退步与…期中考试对比`
- 脏值：`未扫，不计排名`（20 人）、`-`（学生属性）

**B 班内全科**（`{N}班（{A|B|C}班）全科成绩排名.xlsx`，8 班 49 人）

- 同一工作簿两个 sheet：`简表` 21 列（学科组宽 3）、`汇总` 36 列（宽 5，含自定义考号/学生属性/进退步）→ 导入取**最宽的 sheet**
- 两级表头 `序号 | 准考证号 | 姓名 | 学科(得分,校次,班次)… | 总分(得分,校次,班次)`

**C 小题聚合**（`【行政班】…-数学-小题分析.xls`）

- `序号/题号/题型/分值/难度/区分度` + 每班两列（均分/得分率%），**班级级聚合，无学生级明细**
- 实测：26 题，分值合计 **正好 120**，题型 单选 10 + 主观 16，难度 0.2–0.98

**D 班级对比**（`…班级平均分对比.xlsx`）

- `班级 | 总分(得分,班主任,排名) | 学科(得分,教师,排名)…`，首行是「全部班级」汇总

**表头解析规则**：两级表头的第二行不可信——合并区会让二级行读出一串重复的「校次」。必须按一级表头的学科名定位起点、按到下一个学科的距离推组宽（5 或 3），二级行只在组内排角色。

## 2. v8 的 11 条改动

| # | 改动 | 解决的问题 |
|---|---|---|
| 1 | 新增 `ExamParticipation`，考号/准考证号从 Student 移入 | 每场考号独立，学生表不被覆盖 |
| 2 | 新增 `Enrollment`，删除 `Student.class_id` | 分班/转班/升年级有历史 |
| 3 | `ExamParticipation.class_id_at_exam` 冻结考试时班级 | 历史班次与班均分不因转班改变 |
| 4 | 删除 `RankSnapshot`，排名只存 `StudentScore` + `rank_origin` | 同一排名两处存储迟早不一致 |
| 5 | 删逐行 delta / compared_to_exam，改 `ExamSession.baseline_exam_id` + `imported_delta` | 「和哪次比」是考试级设定 |
| 6 | `ExamSession` 加 `total_source`、`partial_absent_in_rank`、`absent_in_denominator` | 总分口径、部分缺考、均分分母 |
| 7 | `SubjectAssessment` 加 `pass_score`、`excellent_score`、`counts_in_total`，科目改 `subject_id` | 阈值随满分走；体育等不计总分 |
| 8 | 新增 `Subject` + `SubjectAlias` | 表头写法统一 |
| 9 | 新增 `ImportBatch` / `ImportIssue` | 可整批撤销；歧义进审核队列 |
| 10 | `StudentScore` 加 CHECK + `UNIQUE(participation_id, assessment_id)` | 状态与分值一致；重导不产重复行 |
| 11 | `ItemAggregate` 改用 `assessment_id`，校验小题满分之和 | 键统一；发现小题与科目满分不符 |

## 3. 实测后补的 4 条

**（1）`unscanned_in_denominator` 要独立于 `absent_in_denominator`。**
8 班 49 人里 1 人全科未扫，全年级 20 人。口径天然不一致：文博自己算校次时按「未扫 = 0」计入，两校联排口径则排除。所以分母要两个开关；`exempt` / `excluded` 恒不计入。

**（2）`partial_absent_in_rank` 默认必须为 true。**
历史口径是 `sum(min_count=1)`：部分缺考按已考科目求和后照常参与排名（期中 4 人）。默认 false 会与平台历史数据对不上。

**（3）三个编号要写清映射。**
文件里同时有 `准考证号`（8 位）、`自定义考号`（9 位）、`序号`。建议：

- `ExamParticipation.admission_ticket` ← 准考证号
- `ExamParticipation.exam_number` ← 自定义考号（平台账号级 ID）
- `序号` 只作行序，不入库

**（4）状态保持 5 态，不加「已建行未录入」。**
文件里推不出第 6 态；它是 UI 中间态，放进 CHECK 会让导入校验永远处理一个文件不会出现的值。

**一条与 v8 前提不符的实测**：「考号每场都会变」在你们数据上不成立——阶段练习 4 与 5 对比，567 人中准考证号一致 566、自定义考号一致 566（唯一差异是页脚注释行）。per-exam 保存没问题，但**跨考试连人必须落到 `student_id`**。

## 4. 表清单

新增：`ExamParticipation`、`Subject`、`SubjectAlias`、`ImportBatch`、`ImportIssue`
改造：`Student`（去 class_id）、`ExamSession`、`SubjectAssessment`、`StudentScore`、`ItemAggregate`
不变：`SchoolClass`
删除：`RankSnapshot`（v7 草案，尚未实现）
导入器侧（非业务表）：`ImportProfile`

## 5. 与现有 v6 schema 的映射

v6 已有两张表可以直接复用，别重复建：

- **`Enrollment` ≈ 现有 `student_class_membership`**（membership_id / student_id / class_id / status / started_on / ended_on，已 `UNIQUE(student_id, class_id)`）→ 只补「当前班级唯一 active」约束
- **`ExamSession` = 现有 `exam` 表**（exam_id / class_id / title / exam_date / school_term / status）→ 加 `kind`、`scope`、`baseline_exam_id`、`total_source`、两个分母开关
- `SubjectAssessment` = 现有 `assessment`（已有 subject / maximum_score / kind / exam_id）→ subject 改 `subject_id` FK，加三个阈值/计入字段
- `StudentScore` 现有键是 `(assessment_id, student_id)` → 改 `(assessment_id, participation_id)`，需一次表重建（沿用 v4 重建套路）

`Student.class_name` 是 v1 遗留，删除前必须先回填 membership，否则历史班次丢失。

## 6. 关键约束（示意 SQL）

```sql
CREATE TABLE exam_participation (
    participation_id TEXT PRIMARY KEY,
    exam_id TEXT NOT NULL REFERENCES exam(exam_id),
    student_id TEXT NOT NULL REFERENCES student(student_id),
    exam_number TEXT,            -- 自定义考号
    admission_ticket TEXT,       -- 准考证号
    class_id_at_exam TEXT REFERENCES school_class(class_id),
    attendance TEXT NOT NULL DEFAULT 'full'
        CHECK (attendance IN ('full','partial','none')),
    created_at TEXT NOT NULL,
    UNIQUE(exam_id, student_id),
    UNIQUE(exam_id, admission_ticket)
);

-- student_score：一个参与记录 × 一个学科项只有一行
UNIQUE(participation_id, assessment_id)
CHECK ((score_status = 'scored' AND score_value IS NOT NULL)
    OR (score_status IN ('absent','exempt','unscanned','excluded') AND score_value IS NULL))

-- 班级排名按“考试当时班级”取，不能按当前班级
CREATE INDEX idx_score_class_rank ON student_score(assessment_id, class_rank);
```

## 7. 导入管线（自动导入四件套）

```
File → RawWorkbook → DetectedTable → ImportProfile → ImportBatch / ImportIssue → 领域表
```

- **ImportProfile**：`FormatSignature`（sheet 数、首列标题、学科组宽、是否有题号、列数）+ `ColumnBinding`（列号 → ColumnRole）。同指纹第二次出现直接导入，不再弹映射
- **ColumnRole**：`admissionTicket / examNumber / name / className / subjectScore(学科) / subjectSchoolRank / subjectClassRank / …Delta / totalScore / itemNumber / ignored`
- **页脚与脏值**：丢弃 `注：` 开头行；`未扫，不计排名` → `.unscanned`；`5，剔除` → 5 + `.excluded`；`-` → nil
- **预检**：人数与上一批对比（突变报警）、准考证号重复、名次与分数顺序矛盾、总分 ≠ Σ科目、小题分值之和 ≠ 科目满分

预检发现的问题**全部进 `ImportIssue`，不阻塞其余行入库**。

## 8. 文件 → 记录示例（B 型）

输入行（已脱敏）：`1 | 1346xxxx | 学生A | 101 | 3 | 1 | 117 | 12 | 4 | … | 433 | 1 | 1`

产出：1 条 `ExamParticipation`（exam_number、admission_ticket、class_id_at_exam）+ 6 条 `StudentScore`：

| subject | value | class_rank | school_rank | status |
|---|---:|---:|---:|---|
| 语文 | 101 | 1 | 3 | scored |
| 数学 | 117 | 4 | 12 | scored |
| 总分 | 433 | 1 | 1 | scored |

总分作为 `kind = 'total'` 的 `SubjectAssessment` 存，不另建列。

## 9. Stage 0 基准（文博初一 8 班，实测）

- 输入：`8班（A班）全科成绩排名.xlsx`（两个 sheet，取「汇总」）
- 规模：49 人 / 48 参与排名 / 1 人全科未扫
- 规范化：**294 条** StudentScore（49 × 6），288 scored + 6 unscanned
- 校验：总分 = 五科之和 **0 处不一致**；总分班次 **9 组并列**（确认 `rank(method='min')`）
- 跨场：与阶段练习 5 按准考证号 **49/49 全中**
- 两场只有数学可比：期中均分 110.5 → 阶段 5 107.7（−2.7）；班次 20 升 / 26 降 / 2 平
- 进退步符号：`上期名次 − 本期名次`，与文件值一致率 **98.0%**（反号仅 4.1%）
- 期中文件进退步列全为 `-`（无参照场次），阶段练习 5 才有值 → `baseline_exam_id` 允许为 nil

## 10. 实施顺序

- **Stage 0**：复用 membership 作 Enrollment + 建 `ExamParticipation` + `ExamSession` 扩列 + `StudentScore` 重建 + `ImportBatch/Issue` + `ImportProfile`。支持 B 型导入与逐人趋势
- **Stage 1**：A 型（单科全考生），补齐 `.unscanned/.excluded` 全链路
- **Stage 2**：`Subject` / `SubjectAlias` 字典 + `ItemAggregate` 小题矩阵
- **Stage 3**：联排（多校 scope、league_rank）

迁移策略：v6 → v8 不要一步到位。先加表（Participation、Subject），双写 `student_id` 与 `participation_id` 一段时间，导入器稳定后再删 `Student.class_name`。

## 11. 验收夹具

真实文件做夹具，但**只放本地测试，不进 Git**（含真实姓名成绩）：

- `【初一数学阶段练习5】全部考生成绩汇总.xls`：567 行，含 20 条「未扫」+ 1 条页脚注
- `8班（A班）全科成绩排名.xlsx`：49 人、294 条、9 组并列、1 人全科未扫
- 阶段练习 4 与 5：验证准考证号跨场匹配与进退步符号
- `…-数学-小题分析.xls`：26 题、分值合计 120

## 12. 明确不做

- 学生级小题明细（当前导出只有班级聚合）
- Excel 公式双算法校验、PPT 报表（iOS 无 Excel）
- 硬编码人数/班级名单断言（改成与上一批对比的软校验）
