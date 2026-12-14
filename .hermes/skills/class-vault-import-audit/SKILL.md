---
name: class-vault-import-audit
description: Use when auditing grade-import against real sheets.
version: 1.0.0
author: hermes
license: MIT
metadata:
  hermes:
    tags: [swift, xlsx, import, testing]
    related_skills: []
---

# 班匣成绩导入格式审计

## When to Use

- 用户报告成绩表导入失败、字段识别错、班级对不上。
- 需要拿一批真实导出表（xlsx/xls/csv）批量验证表头识别与列映射。
- 修改了 `GradeImportPipeline` 的表头/列角色逻辑，需要回归真实格式。

项目：`~/Projects/class-vault-ios`（Swift 6，iOS 17）。成绩导入流水线是纯函数：
`GradeImportPipeline.inspect → proposedMapping → preview`，位于 `TeacherWorkbench/Import/`。

## 为什么搭独立 harness

Xcode 测试目标只能在模拟器里跑，不适合批量扫描真实表格；流水线源码只依赖 Foundation。
把源码复制到临时目录编成命令行程序，就能一次跑完整个目录。

## 步骤

1. 复制依赖（不含 DB/UI）：
   ```bash
   mkdir -p ~/.hermes/cache/scratch/gradecorpus && cd $_
   cp ~/Projects/class-vault-ios/TeacherWorkbench/Core/{ValueNormalizer,DomainModels}.swift \
      ~/Projects/class-vault-ios/TeacherWorkbench/Import/{ImportModels,GradePipelineModels,GradeImportPipeline,CSVParser,XLSXParser,RawWorkbookDecoder}.swift .
   ```
2. XLSX 需要 ZIPFoundation。把它的源码单独编成模块（不要和 harness 混编，否则 `import ZIPFoundation` 失败）：
   ```bash
   Z=~/Library/Developer/Xcode/DerivedData/TeacherWorkbench-*/SourcePackages/checkouts/ZIPFoundation/Sources/ZIPFoundation
   mkdir -p zipmod && swiftc -swift-version 5 -O -emit-module -emit-library -module-name ZIPFoundation \
     -o zipmod/libZIPFoundation.dylib $Z/Archive*.swift $Z/Data+*.swift $Z/Date+ZIP.swift \
     $Z/Entry*.swift $Z/Error+ZIP.swift $Z/FileManager+ZIP*.swift $Z/Shims.swift $Z/String+ZIP.swift $Z/URL+ZIP.swift \
     -emit-module-path zipmod/ZIPFoundation.swiftmodule
   ```
3. `main.swift` 遍历目录，`RawWorkbookDecoder().load` 后跑 inspect/mapping/preview，每个文件输出一行 JSON。
   构造 roster 时用表格自己的姓名/考号列，`confirmedClassName` 取首行班级列。
4. 编译：
   ```bash
   swiftc -swift-version 5 -O -I zipmod -L zipmod -lZIPFoundation \
     -Xlinker -rpath -Xlinker "$PWD/zipmod" -o corpus main.swift CSVParser.swift GradeImportPipeline.swift \
     GradePipelineModels.swift ImportModels.swift ValueNormalizer.swift XLSXParser.swift RawWorkbookDecoder.swift DomainModels.swift
   ```
5. `.xls` 是 BIFF 二进制，应用不支持；用 grade 项目的 pixi 环境（xlrd）转 CSV 再测。

## 已覆盖的真实表头（回归时直接对照）

- 合并标题行 + 两级表头：`序号|准考证号|班级|姓名|语文|校次|班次|…` + `得分|校次|班次|…`
- 标题被复制到每一格 + 单行表头，名次列紧跟科目：`总分|校次|班次|语文|校次|班次`
- 校表多班混排（1100+ 行），末尾有「注：…」说明行
- 班级写法：`七8班` = `七年级8班` = `初一（8）班` = `初一8班`

## 陷阱

- 跑 UI 测试不要加 `CODE_SIGNING_ALLOWED=NO`：Keychain 不可用会让应用显示「本地加密数据库无法初始化」。
- 导入器故意忽略 `准考证号`/`自定义考号`；不要把它们当学号匹配。
- 修改流水线后必须同步 harness 里的副本，否则测的是旧代码。

## 现行机制（2026-12）

- `GradeHeaderLexicon`（ImportModels.swift）集中所有“表头词 → 角色”词表，新增同义词只改这里。
- `proposedMapping` 给每列写 `columnConfidence`；`preview` 对 <0.75 的列追加 `low_confidence_mapping` 警告。
- `GradeImportLayoutStore`（GradeImportService.swift）把用户确认过的映射按“工作表名 + 表头文本”签名存进 UserDefaults，下次同表头自动套用；导入向导会显示“已套用上次确认的列映射”。
- 已固化测试：合并标题 + 两级表头、标题复制到每格、无班级列简表、混班校表、年级写法、500 行表尾说明、布局存储往返、低置信名次提示。
