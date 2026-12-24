# winmon

**Windows 进程运行时观测器** —— 一个 PowerShell 脚本，回答"它到底卡在哪"。

不是"看一眼任务管理器"，是把线程级 CPU、GPU 引擎占用、工作集按 60 Hz 采下来，自动切出忙段，算出**每次操作的耗时和并行度**，再给一句能落地的结论：

> 单格 189 ms / 2.08 核 / GPU 3% / 落后输入 1.8 s → CPU 填充排队，不是 GPU

零依赖、单文件、离线可用。

## 它解决什么问题

调优时最常见的两种误判：

- 看任务管理器"CPU 才 25%"就以为不是算力问题 —— 那其实是 4 核里跑满 1 核，**单线程串行**，正是最常见的瓶颈。
- 看 GPU 占用低就以为要优化渲染管线 —— 很多时候 GPU 根本没事，是 CPU 侧在填充/上传阶段排队。

winmon 用每线程 `TotalProcessorTime` 求差 + PDH 的 `GPU Engine` 实例，把这两件事分开量清楚，并直接给出判读。

## 快速开始

```powershell
git clone https://github.com/kelin188/winmon.git
cd winmon

# 谁在吃 CPU，先挑目标
.\winmon.cmd top

# 终端实时面板（确认"动一下真的产生负载了"）
.\winmon.cmd watch -ProcId 1234

# 后台采样 20 秒，每操作一次按一下键（打时间戳）
.\winmon.cmd cap -Tag drag -Seconds 20 -Marks

# 出报告：终端表格 + 离线 HTML
.\winmon.cmd report -Tag drag -Html .\drag.html -Open
```

`winmon.cmd` 会自动挑 `pwsh 7`，没有就退回系统自带的 `powershell 5.1`；也可以直接：

```powershell
powershell -ExecutionPolicy Bypass -File .\winmon.ps1 cap -Tag drag -Seconds 20
```

## 五条命令

| 命令 | 作用 |
|---|---|
| `top` | 谁在吃 CPU（核数 / CPU% / 工作集 / 线程数），用来挑目标 |
| `find` | 机器规格 + 最吃 CPU 的进程 + 目标进程 + 已装的相关软件 |
| `cap` | 按固定频率采样到 CSV（每样本含线程级 CPU、GPU、内存） |
| `watch` | 终端实时条形面板，采样期间就能看，`q` 退出 |
| `report` | 切忙段、算指标、打印表格，`-Html` 出离线报告 |

目标解析优先级：`-ProcId` > `-Name <正则>`（取工作集最大的）> 当前最吃 CPU 的进程。

## 输出形态

**终端实时面板** —— 边操作边确认负载有没有真的发生。

**离线 HTML 报告**（`-Html`）—— 单文件、内联 SVG、不引 CDN，没网也能开。包含自动结论、5 个 KPI、可悬停的时间线（核数折线 / GPU 面积 / 忙段竖条）、忙段表、线程排行。

仓库里带了一份真实采样生成的示例：[`examples/report-sample.html`](examples/report-sample.html)（下载后双击即可打开）。

## 自动判读

报告顶部那句话是算出来的，规则集中在 `Get-Verdict`：

| 现象 | 含义 |
|---|---|
| 空闲 ≥ 80% | 这段基本没在算 —— 先怀疑操作没生效，别下结论 |
| `cores_avg ≈ 1`、`busy_threads ≈ 1~2` | 单线程瓶颈：锁、UI 线程、逐像素串行 |
| `cores_avg` 高但 `busy_threads` 只有 2~3 | 少数线程吃满（采样/gather 线程在搬数据） |
| GPU < 5% 而墙钟很长 | **GPU 不是瓶颈**，别动渲染管线，查 CPU 填充 |
| GPU > 60% | 真在等 GPU：查纹理上传 / 带宽 / 同步点 |
| 同一动作耗时忽大忽小、核数不变 | 排队或 IO 抖动，不是算力问题 |

## 两个提高精度的开关

- `-Steps N`：告诉报告"这段滚了 N 格"，得到 `ms_per_step`。粗算够用，但 N 是猜的。
- `-Marks`：采样期间每操作一次按一下键，脚本记时间戳；report 按标记切窗，给出**每次操作的 平均 / p50 / p95**。比猜 N 准。

## 当作 AI agent 技能用

仓库根目录的 `SKILL.md` 是给 agent 的说明书（frontmatter + 操作手册），已按 Claude Code / DeepSeek Harness / 豆包等 harness 的 `.dsh/skills/`、`skills/` 约定写好：把整个目录放进技能目录即可被识别，agent 会按里面的判读口径调用。

## 已知死路（别再试）

- `\Process(x)\% Processor Time` 常恒返回 0（计数器集没该实例）——只能用每线程 `TotalProcessorTime` 求差。
- `Get-Counter` 自带 1 Hz 刷新，量不了单次操作；必须走 PDH P/Invoke（脚本内已封装 `WinPdh`）。
- `nvidia-smi` 能看整卡但分不清进程/帧；按 pid 的 `GPU Engine` 实例才有用。
- PowerShell 里对 `List[object]` 变量套 `@()` 会抛 `Argument types do not match`，要 `[object[]]$list`。
- PowerShell 5.1 的 `ConvertFrom-Json` 接在管道里不展开数组，必须先赋值再包装。

## 环境要求

- Windows，PowerShell **5.1 或 7** 均可，无外部模块。
- 首次运行会用 `Add-Type` 现场编译 PDH 那段 C#，个别杀软可能拦。
- `.ps1` 请保存为 **UTF-8 with BOM**，否则 5.1 下中文变乱码。
- 采样开销 ~60 Hz（实测 55~59 Hz），每样本 <1 ms；别同时开两份 `cap` 采同一进程。

## 相关

- [vg-lite](https://github.com/kelin188/vg-lite) —— VGSTUDIO MAX 的 1:1 复刻，winmon 最初就是为它做性能取证
- [zeiss-crash-collector](https://github.com/kelin188/zeiss-crash-collector) —— 蔡司系列软件崩溃证据采集
