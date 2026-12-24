---
name: winmon
description: 观测任意 Windows 进程卡在哪：线程级 CPU、GPU 3D 引擎占用、工作集、忙段切分，出离线 HTML 报告并自动给结论。用户说「××卡」「看看它现在在干什么」「监视一下线程/内存」「量一下换层多久」时用。
---

# winmon — Windows 运行时观测器

一个脚本，五条命令。回答"卡在哪"必须落到数字上，不靠感觉。

本技能目录下：`winmon.ps1`（本体）、`winmon.cmd`（入口，自动挑 pwsh 7 / powershell 5.1）、`SKILL.md`（本文）。采样落在 `%TEMP%\winmon\`。

**通用范围**：任何 Windows 进程都能测（3D 软件 / CAD / Python / Unity / 自家程序）。

```bat
winmon.cmd top                                   :: 谁在吃 CPU（核数/CPU%/WS/线程），用来挑目标
winmon.cmd find  [-Name 正则]                     :: 机器规格 + 最吃 CPU 的进程 + 目标进程
winmon.cmd cap   -Tag drag -Seconds 20 [-Hz 60] [-ProcId N | -Name 正则] [-Marks]
winmon.cmd watch [-ProcId N | -Name 正则] [-Interval 500]    :: 终端实时面板，q 退出
winmon.cmd report -Tag drag [-Steps 20] [-Html 输出路径] [-Open] [-Json]
```

也可以 `powershell -ExecutionPolicy Bypass -File winmon.ps1 ...`。

**目标解析**：`-ProcId` > `-Name` 正则（取工作集最大的）> 当前最吃 CPU 的进程。自动挑目标时 `cap` 会回显 `target=auto=<名字>`，**先确认是不是你要的那个再下结论**。

## 三种可视化

| 形态 | 何时用 | 命令 |
|---|---|---|
| 终端实时面板 | 边操作边看，确认"动一下真的产生负载了" | `watch` |
| 忙段表格 | 要数字、要对比两次采样 | `report` |
| 离线 HTML 报告 | 要截图、要发给人、要复盘 | `report -Html out.html` |

HTML 报告单文件、内联 SVG、不引 CDN，客户现场没网也能开，包含：自动结论 + 5 个 KPI + 时间线（核数折线 / GPU 面积 / 忙段竖条，可悬停读每个样本）+ 忙段表 + 线程排行。仓库 `examples/report-sample.html` 是一份真实输出，可先看效果。

## 自动判读（报告顶部那句话是算出来的）

阈值集中在 `Get-Verdict`：

| 现象 | 含义 |
|---|---|
| 空闲 ≥ 80% | 这段基本没在算 —— 先怀疑操作没生效，别下结论 |
| `cores_avg ≈ 1`，`busy_threads ≈ 1~2` | 单线程瓶颈：锁、UI 线程、逐像素串行 |
| `cores_avg` 高但 `busy_threads` 只有 2~3 | 少数线程吃满（多半是采样/gather 线程在搬数据） |
| `gpu_share < 5%` 而墙钟很长 | **GPU 不是瓶颈，别去优化渲染管线**，去查 CPU 填充 |
| `gpu_share > 60%` | 真的在等 GPU：查纹理上传/带宽/同步点 |
| 同一动作 `wall_ms` 忽大忽小、`cores_avg` 不变 | 排队或 IO 抖动，不是算力问题 |
| `idle_ratio` 很高但用户喊卡 | 卡在等事件/等锁，不在算：查主线程阻塞而不是算法 |

## 两个提高精度的开关

- **`-Steps N`**：告诉报告"这段里我滚了 N 格"，得到 `ms_per_step`。粗算够用，但 N 是猜的。
- **`-Marks`**：采样期间**每操作一次按一下键**，脚本记时间戳，report 自动按标记切窗，给出每次操作的 `平均 / p50 / p95 ms` 和对应核数、GPU 占比。比猜 N 准。

## 让目标真的产生负载（否则数据全废）

采样本身不会让程序动起来。必须用当前环境提供的 GUI 自动化能力（截屏定位 + 点击 / 滚轮）去驱动它：

1. 先截一次图确认窗口在前台、拿到坐标上下文，再发模拟输入；坐标上下文过期（换了 binding / 换了窗口）就重截。
2. 换层最可靠的输入是**鼠标滚轮落在视图区域**，不是拖切片滑条（滑条常常不在可访问性树里，点不中）。
3. 可访问性树的索引会随界面重排，每次操作前重新读树，不要复用上一轮的索引。
4. 大型 3D 软件打开大件后会跑"校验 / 数据生成"之类的后台任务，**这期间采到的数据全废**，等状态栏那行消失再开始。
5. 动一下再看 `watch` 面板：CPU 条没有明显突起，说明你根本没驱动到它。

## 已知死路（实测，别再试）

- `\Process(x)\% Processor Time` 常恒返回 0（计数器集没有该实例）——只能用每线程 `TotalProcessorTime` 求差。
- `Get-Counter` 自带 1 Hz 刷新，量不了单次操作；必须走 PDH P/Invoke（脚本里已封装 `WinPdh`）。
- `nvidia-smi` 能看整卡，但分不清是哪个进程/哪一帧；按 pid 的 `GPU Engine` 实例才有用。
- PowerShell 里对 `List[object]` 变量套 `@()` 会抛 "Argument types do not match"，要 `[object[]]$list`。
- PowerShell 5.1 的 `ConvertFrom-Json` 接在管道里不展开数组，必须"先赋值再包装"，否则拿到嵌套数组（线程排行会错乱）。

## 环境要求

- Windows + PowerShell 5.1 或 7 均可，**无外部模块**；`winmon.cmd` 自动挑版本。
- 首次运行用 `Add-Type` 现场编译 PDH 那段 C#，个别杀软会拦。
- `.ps1` 必须保存为 **UTF-8 with BOM**，否则 5.1 会把中文读成乱码。
- 采样开销：~60 Hz（实测 55~59 Hz），每样本 <1 ms。不要同时开两份 cap 采同一进程（抢 PDH 查询）。

## 一次典型会话

```bat
winmon.cmd top                                    :: 挑目标，拿 pid
winmon.cmd watch -ProcId 1234                     :: 另开窗口确认动起来有负载
winmon.cmd cap -Tag notch -Seconds 20 -Marks      :: 后台起采样，每滚一格按一下键
winmon.cmd report -Tag notch -Html notch.html -Open
```

对照结论写法：`单格 189 ms / 2.08 核 / GPU 3% / 落后输入 1.8 s`——直接指向"CPU 填充排队、不是 GPU"。
