# docs/ui — 班匣 UI 设计稿（v3 · 与当前功能同步）

设计说明见 [`../ui-redesign.md`](../ui-redesign.md)；v2 评审整改逐条说明见 [`../ui-review-response.md`](../ui-review-response.md)。

> **v3 · 2026-12-13**：按 `main` 上已实现的功能重画全部界面稿，并重新渲染 preview PNG（3x，1179×2556）。
> 原则：**设计稿只描述已经存在的功能**。未实现的交互（考试类型筛选、搜索成绩、冻结姓名列、导入时逐行指派学生等）已从界面稿移除，不再作为「目标态」出现。
> `design-review.html` 保留为 v2 评审快照，不再随界面稿更新。

## 文件

| 文件 | 内容 |
| --- | --- |
| `styles.css` | 设计 token 与共享组件（393×852 画布） |
| `01-grades-empty.html` | 成绩 · 空状态（0 场考试，导入入口） |
| `02-grades-home.html` | 成绩 · 考试列表（考试卡、空考试、已归档区） |
| `03-exam-detail.html` | 考试详情 · 榜单（概览统计 + 学科 chips + 排名表） |
| `04-gradebook-matrix.html` | 考试详情 · 全部（横向总表、列头排序、汇总行） |
| `09-exam-distribution.html` | 考试详情 · 分布（四段柱状图 + 分段学生） |
| `10-exam-trend.html` | 考试详情 · 趋势（同科均分折线 + 进退步榜） |
| `05-score-editor.html` | 编辑成绩（状态、分数、名次、评语、删除） |
| `06a-import-setup.html` | 导入成绩 · 设置（班级、考试名称、选文件） |
| `06-import-review.html` | 导入成绩 · 核对（来源、自动检查结果、确认） |
| `07-student-detail.html` | 学生详情（资料、联系人、成绩记录） |
| `08-students.html` | 学生列表（班级 chips、搜索、性别配色） |
| `design-review.html` | v2 评审快照（单文件自包含，约 3 MB，不再更新） |
| `preview/*.png` | 3x 渲染结果（1179×2556） |
| `preview/00-overview.png` | 11 屏总览 |

## 重新渲染

HTML 是源文件，PNG 是产物。需要按 **393×852、3x** 截取首屏（输出 1179×2556）：

1. 浏览器打开对应 HTML，DevTools 设备模拟选 iPhone（393×852），DPR 3；
2. 或走 CDP：`Emulation.setDeviceMetricsOverride(width=393, height=852, deviceScaleFactor=3, mobile=true)`，再 `Page.captureScreenshot(clip=(0,0,393,852), scale=1)`。

注意：直接 `chrome --headless --window-size=393,852` 不可靠 —— 视口会被浏览器自身的高度吃掉一截，截图底部出现灰边（本机实测灰边从 766pt 开始）。用 DevTools/CDP 的方式可以稳定复现。

总览图用 PIL 拼：单图 180×390、4 列、标签 13px STHeiti Medium。

## 约定

- 画布固定 393×852，不缩放；所有间距使用 4 的倍数。
- 文案直接写在 HTML 里，改文案不需要动布局；**文案以 `TeacherWorkbench/UI/*.swift` 为准**。
- 颜色只用 `styles.css` 顶部的变量，不新增硬编码色值；状态色见 `--orange / --violet / --rose / --slate`。
- 底部 Dock 之上至少留 24pt：内容最后一项的底边不得进入 `y = 760` 以下。
