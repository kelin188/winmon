#requires -Version 5.1
<#
winmon — Windows 进程运行时观测器（CPU / 线程 / GPU 3D 引擎 / 工作集 / 忙段）
把"人眼看不出卡在哪"变成可复现的数字。默认不绑任何产品，VGSTUDIO 只是一个 preset。

用法：
  winmon.ps1 top                                  谁在吃 CPU（本机前 N，含核数/WS/线程）
  winmon.ps1 find  [-Name 正则]                   机器规格 + 目标进程 + 已装 VG 版本
  winmon.ps1 dll   [-Version 20224 | -Dir 路径]   列渲染相关 DLL（反编译取证用）
  winmon.ps1 cap   -Tag drag -Seconds 20 [-Hz 60] [-ProcId N | -Name 正则] [-Marks]
  winmon.ps1 watch [-ProcId N | -Name 正则] [-Interval 500] [-Seconds 0]
  winmon.ps1 report -Tag drag [-Steps 20] [-Html 输出路径] [-Open] [-Json]

目标解析顺序：-ProcId 指定 > -Name 正则匹配（取工作集最大的）> 当前最吃 CPU 的进程。
不给目标的 cap 会在输出里回显它自己挑中的 pid —— 先确认再下结论。

要点（踩过的坑都封在代码里）：
  · CPU 不用 PDH 的 \Process(x)\% Processor Time —— 本机该计数器集没有实例，恒返回 0。
    改用每线程 TotalProcessorTime 求差，区间内 cpu_ms 精确到毫秒。
  · GPU 必须走 PDH（Get-Counter 自带 1 Hz，不够看）；按 pid_<id>*engtype_3d 取实例。
  · 采样循环里不要每帧 new Process —— 一个对象 + Refresh()，否则探针本身把 CPU 打满。
  · HTML 报告完全离线（内联 SVG + 原生 JS），客户现场没网也能开。
#>
param(
    [Parameter(Position = 0)][string]$Cmd = 'help',
    [string]$Tag = 'run',
    [int]$Seconds = 15,
    [int]$Hz = 60,
    [int]$ProcId = 0,
    [string]$Name = '',
    [int]$Top = 8,
    [double]$BusyMs = 3,
    [double]$GapMs = 120,
    [int]$Steps = 0,
    [string]$Version = '20224',
    [string]$Dir = '',
    [string]$Html = '',
    [switch]$Open,
    [switch]$Marks,
    [int]$Interval = 500,
    [switch]$Json
)

$ErrorActionPreference = 'Stop'
$Root = Join-Path $env:TEMP 'winmon'
New-Item -ItemType Directory -Force -Path $Root | Out-Null
$Ncpu = [Environment]::ProcessorCount
$esc = [char]27          # 5.1 不认 "`e"，只能用 [char]27

# 统一落盘：5.1 没有 -Encoding utf8NoBOM，且 CSV 需要 BOM 才不丢中文
function Write-Text {
    param([string]$Path, [string]$Text, [switch]$Bom)
    [System.IO.File]::WriteAllText($Path, $Text, (New-Object System.Text.UTF8Encoding($Bom.IsPresent)))
}

# ---------- 进程发现 ----------

# 本机最吃 CPU 的进程：两次采样求差。开销 ~SampleMs，只用于"找目标"和 top。
function Get-TopProcs {
    param([int]$N = 8, [int]$SampleMs = 400)
    $snap = New-Object System.Collections.Generic.List[object]
    foreach ($p in @(Get-Process -ErrorAction SilentlyContinue)) {
        if ($p.Id -le 4) { continue }
        try { $snap.Add([pscustomobject]@{ p = $p; t0 = $p.TotalProcessorTime.TotalMilliseconds }) } catch { }
    }
    Start-Sleep -Milliseconds $SampleMs
    $out = New-Object System.Collections.Generic.List[object]
    foreach ($x in $snap) {
        try {
            $x.p.Refresh()
            $d = $x.p.TotalProcessorTime.TotalMilliseconds - $x.t0
        } catch { continue }
        $cores = $d / $SampleMs
        $ws = 0; try { $ws = $x.p.WorkingSet64 } catch { }
        if ($cores -lt 0.01 -and $ws -lt 200MB) { continue }
        $thr = 0; try { $thr = $x.p.Threads.Count } catch { }
        $out.Add([pscustomobject]@{
                pid     = $x.p.Id
                name    = $x.p.ProcessName
                cores   = [math]::Round($cores, 2)
                cpu_pct = [math]::Round(100.0 * $cores / $Ncpu, 1)
                ws_mb   = [math]::Round($ws / 1MB, 0)
                threads = $thr
            })
    }
    return @($out | Sort-Object cores -Descending | Select-Object -First $N)
}

function Resolve-TargetPid {
    param([int]$Wanted, [string]$Pattern)
    if ($Wanted -gt 0) { return @{ pid = $Wanted; how = 'explicit' } }
    if ($Pattern) {
        $c = @(Get-Process -ErrorAction SilentlyContinue |
            Where-Object { $_.ProcessName -match $Pattern } |
            Sort-Object WorkingSet64 -Descending)
        if ($c.Count -eq 0) { throw "没有进程名匹配 '$Pattern'，先跑 winmon.ps1 top 看看" }
        return @{ pid = $c[0].Id; how = "name=$($c[0].ProcessName)" }
    }
    $t = @(Get-TopProcs -N 4 -SampleMs 300 | Where-Object { $_.pid -ne $PID })
    if ($t.Count -eq 0) { throw '没找到活跃进程，用 -ProcId 或 -Name 指定目标' }
    return @{ pid = $t[0].pid; how = "auto=$($t[0].name)" }
}

function Get-VgProcesses {
    $names = 'vgstudiomax*', 'myvgl*', 'vgis*', 'vgstudio*'
    $seen = @{}
    $list = New-Object System.Collections.Generic.List[object]
    foreach ($n in $names) {
        foreach ($p in @(Get-Process -Name $n -ErrorAction SilentlyContinue)) {
            if ($seen.ContainsKey($p.Id)) { continue }
            $seen[$p.Id] = 1
            $path = $null
            try { $path = $p.Path } catch { }
            $ver = $null
            if ($path -and (Test-Path -LiteralPath $path)) { try { $ver = (Get-Item -LiteralPath $path).VersionInfo.ProductVersion } catch { } }
            $st = ''
            try { $st = $p.StartTime.ToString('HH:mm:ss') } catch { }
            $list.Add([pscustomobject]@{
                pid     = $p.Id
                name    = $p.ProcessName
                threads = $p.Threads.Count
                ws_mb   = [math]::Round($p.WorkingSet64 / 1MB, 0)
                started = $st
                version = $ver
                path    = $path
            })
        }
    }
    return [object[]]($list | Sort-Object ws_mb -Descending)
}

function Get-VgInstalls {
    $roots = 'C:\Program Files\Volume Graphics', 'C:\Program Files\ZEISS'
    $res = New-Object System.Collections.Generic.List[object]
    foreach ($r in $roots) {
        if (-not (Test-Path -LiteralPath $r)) { continue }
        foreach ($d in @(Get-ChildItem -LiteralPath $r -Directory -ErrorAction SilentlyContinue)) {
            $exe = @(Get-ChildItem -LiteralPath $d.FullName -Filter '*.exe' -ErrorAction SilentlyContinue |
                    Where-Object { $_.Name -match 'vgstudio|myvgl|vgis' })
            if ($exe.Count -eq 0) { continue }
            $build = ''
            try { $build = (Get-Item -LiteralPath $exe[0].FullName).VersionInfo.ProductVersion } catch { }
            $res.Add([pscustomobject]@{
                    product = $d.Name
                    dir     = $d.FullName
                    exe     = ($exe | Select-Object -First 1).Name
                    build   = $build
                })
        }
    }
    # 不能用 @($res)：PS 对 List[object] 变量套 @() 会抛 "Argument types do not match"
    return [object[]]$res
}

function Get-MachineLine {
    $cpu = ''
    try { $cpu = (Get-CimInstance Win32_Processor | Select-Object -First 1).Name } catch { }
    $ram = 0
    try { $ram = [math]::Round((Get-CimInstance Win32_ComputerSystem).TotalPhysicalMemory / 1GB, 0) } catch { }
    $gpu = ''
    try { $gpu = (Get-CimInstance Win32_VideoController | Select-Object -ExpandProperty Name) -join ' / ' } catch { }
    return "$cpu · $Ncpu 逻辑核 · ${ram}GB · $gpu"
}

# ---------- PDH（GPU 引擎占用） ----------
$PdhSrc = @'
using System;
using System.Runtime.InteropServices;
using System.Text;
using System.Globalization;

public static class WinPdh {
    [DllImport("pdh.dll", CharSet=CharSet.Unicode)] static extern uint PdhOpenQueryW(string src, IntPtr ud, out IntPtr q);
    [DllImport("pdh.dll", CharSet=CharSet.Unicode)] static extern uint PdhAddCounterW(IntPtr q, string path, IntPtr ud, out IntPtr c);
    [DllImport("pdh.dll")] static extern uint PdhCollectQueryData(IntPtr q);
    [DllImport("pdh.dll", CharSet=CharSet.Unicode)] static extern uint PdhGetFormattedCounterArrayW(IntPtr c, uint fmt, ref uint size, out uint count, IntPtr buf);
    [DllImport("pdh.dll")] static extern uint PdhCloseQuery(IntPtr q);

    [StructLayout(LayoutKind.Sequential)] struct FMT { public uint status; public double val; }
    [StructLayout(LayoutKind.Sequential)] struct ITEM { public IntPtr name; public FMT v; }

    static IntPtr q = IntPtr.Zero, gpu = IntPtr.Zero;

    public static string Open(string gpuPath) {
        uint r = PdhOpenQueryW(null, IntPtr.Zero, out q);
        if (r != 0) return "open_err_" + r;
        r = PdhAddCounterW(q, gpuPath, IntPtr.Zero, out gpu);
        if (r != 0) return "gpu_err_" + r;
        PdhCollectQueryData(q);
        return "ok";
    }

    // 返回 "max;sum"（所有 engtype_3d 实例里最大的一个 + 全部之和）
    public static string Gpu() {
        PdhCollectQueryData(q);
        uint size = 0; uint count = 0;
        PdhGetFormattedCounterArrayW(gpu, 0x00000200, ref size, out count, IntPtr.Zero);
        if (size == 0) return "0;0";
        IntPtr buf = Marshal.AllocHGlobal((int)size);
        try {
            uint r = PdhGetFormattedCounterArrayW(gpu, 0x00000200, ref size, out count, buf);
            if (r != 0) return "0;0";
            int step = Marshal.SizeOf(typeof(ITEM));
            double mx = 0, sum = 0;
            for (int i = 0; i < count; i++) {
                IntPtr p = (IntPtr)((long)buf + i * step);
                ITEM it = (ITEM)Marshal.PtrToStructure(p, typeof(ITEM));
                string nm = Marshal.PtrToStringUni(it.name);
                if (nm != null && nm.Contains("engtype_3d")) {
                    if (it.v.val > mx) mx = it.v.val;
                    sum += it.v.val;
                }
            }
            return mx.ToString("F1", CultureInfo.InvariantCulture) + ";" + sum.ToString("F1", CultureInfo.InvariantCulture);
        } finally { Marshal.FreeHGlobal(buf); }
    }

    public static void Close() { if (q != IntPtr.Zero) { PdhCloseQuery(q); q = IntPtr.Zero; } }
}
'@

function Open-GpuCounter { param([int]$ProcId)
    if (-not ('WinPdh' -as [type])) { Add-Type -TypeDefinition $PdhSrc }
    return [WinPdh]::Open("\GPU Engine(pid_${ProcId}*)\Utilization Percentage")
}

# 一个采样步：返回本次窗口的 cpu_ms / 忙线程数 / 每线程增量 / GPU
function Measure-Step {
    param($Proc, [hashtable]$Prev, [hashtable]$Acc, [int]$BusyMs)
    try { $Proc.Refresh() } catch { return $null }
    $snap = @{}
    $cpuMs = 0.0; $busy = 0; $thr = 0
    foreach ($t in $Proc.Threads) {
        $thr++
        $d = 0.0
        try {
            $c = $t.TotalProcessorTime.TotalSeconds
            if ($Prev.ContainsKey($t.Id)) {
                $d = ($c - $Prev[$t.Id]) * 1000.0
                if ($d -lt 0) { $d = 0 }
                $Acc[$t.Id] = $Acc[$t.Id] + $d
            }
            $Prev[$t.Id] = $c
        } catch { }
        if ($d -gt 0) {
            $cpuMs += $d
            if ($d -ge $BusyMs) { $busy++ }
            $snap[$t.Id] = $d
        }
    }
    return [pscustomobject]@{ cpu = $cpuMs; busy = $busy; thr = $thr; snap = $snap }
}

# ---------- cap：高频采样落盘 ----------
function Invoke-Cap {
    param([int]$ProcId, [string]$Tag, [int]$Seconds, [int]$Hz, [switch]$Marks)

    $pdh = Open-GpuCounter -ProcId $ProcId
    $csv = Join-Path $Root "$Tag.csv"
    $side = Join-Path $Root "$Tag.threads.json"
    $mkFile = Join-Path $Root "$Tag.marks.json"
    $metaFile = Join-Path $Root "$Tag.meta.json"
    # 同 tag 重采时清掉上一轮的标记，否则 report 会拿旧标记切新数据
    if (-not $Marks -and (Test-Path -LiteralPath $mkFile)) { Remove-Item -LiteralPath $mkFile -Force }

    $p = Get-Process -Id $ProcId
    $prev = @{}
    $acc = @{}
    foreach ($t in $p.Threads) {
        try { $prev[$t.Id] = $t.TotalProcessorTime.TotalSeconds; $acc[$t.Id] = 0.0 } catch { }
    }

    $rows = New-Object System.Collections.Generic.List[object]
    $mk = New-Object System.Collections.Generic.List[double]
    $t0 = [datetime]::Now
    $prevT = $t0
    $intervalMs = 1000.0 / [math]::Max(1, $Hz)
    $next = $t0

    if ($Marks) {
        try { "mark 模式：每按一次键记一个操作边界（Enter 或其他键均可），采完 Ctrl+C 或等时长结束" | Write-Host -ForegroundColor DarkGray } catch { }
    }

    while (([datetime]::Now - $t0).TotalSeconds -lt $Seconds) {
        $now = [datetime]::Now
        $dt = ($now - $prevT).TotalMilliseconds
        if ($dt -le 0) { $dt = 1 }

        $st = Measure-Step -Proc $p -Prev $prev -Acc $acc -BusyMs $BusyMs
        if ($null -eq $st) { break }

        $gm = 0.0; $gs = 0.0
        if ($pdh -eq 'ok') {
            $g = [WinPdh]::Gpu()
            $parts = $g.Split(';')
            if ($parts.Count -eq 2) { $gm = [double]$parts[0]; $gs = [double]$parts[1] }
        }

        $top3 = ($st.snap.GetEnumerator() | Sort-Object Value -Descending | Select-Object -First 3 |
            ForEach-Object { "$($_.Key):$([math]::Round($_.Value,1))" }) -join ' '

        $cores = $st.cpu / $dt
        if ($cores -gt $Ncpu) { $cores = $Ncpu }
        $rows.Add([pscustomobject]@{
                t      = [math]::Round(($now - $t0).TotalSeconds, 3)
                dt     = [math]::Round($dt, 1)
                cpu    = [math]::Round($st.cpu, 1)
                cores  = [math]::Round($cores, 2)
                thr    = $st.thr
                busy   = $st.busy
                gpu3d  = $gm
                gpusum = $gs
                ws     = [math]::Round($p.WorkingSet64 / 1MB, 0)
                top    = $top3
            })

        if ($Marks) {
            try {
                if ([Console]::KeyAvailable) {
                    $null = [Console]::ReadKey($true)
                    $mk.Add([math]::Round(($now - $t0).TotalSeconds, 3))
                }
            } catch { }
        }

        $prevT = $now
        $next = $next.AddMilliseconds($intervalMs)
        $sleep = ($next - [datetime]::Now).TotalMilliseconds
        if ($sleep -gt 1) { Start-Sleep -Milliseconds ([int]$sleep) }
        elseif ($sleep -lt -$intervalMs) { $next = [datetime]::Now }
    }

    if ($pdh -eq 'ok') { [WinPdh]::Close() }
    # 中文不落地成 CSV 的乱码源：自己拼 CSV 写 UTF8-BOM，Import-Csv 才认（5.1/7 一致）
    Write-Text -Path $csv -Text (($rows | ConvertTo-Csv -NoTypeInformation) -join "`r`n") -Bom
    $sideJson = $acc.GetEnumerator() | Sort-Object Value -Descending | Select-Object -First 40 |
        ForEach-Object { [pscustomobject]@{ id = $_.Key; ms = [math]::Round($_.Value, 1) } } |
        ConvertTo-Json -Compress
    Write-Text -Path $side -Text $sideJson
    if ($Marks) { Write-Text -Path $mkFile -Text ($mk | ConvertTo-Json -Compress) }

    $rate = if ($rows.Count) { [math]::Round($rows.Count / $Seconds, 1) } else { 0 }
    # meta 边车：CSV 里只有数字，进程身份 / 机器规格必须单独落一份，report 才有名字可显示
    $meta = [ordered]@{
        pid         = $ProcId
        name        = $p.ProcessName
        started     = $t0.ToString('yyyy-MM-dd HH:mm:ss')
        seconds     = $Seconds
        samples     = $rows.Count
        rate_hz     = $rate
        gpu_counter = $pdh
        ncpu        = $Ncpu
        machine     = (Get-MachineLine)
    }
    Write-Text -Path $metaFile -Text ($meta | ConvertTo-Json -Compress)

    return [pscustomobject]@{
        pid         = $ProcId
        name        = $p.ProcessName
        samples     = $rows.Count
        rate_hz     = $rate
        seconds     = $Seconds
        gpu_counter = $pdh
        marks       = $mk.Count
        csv         = $csv
        threads     = $side
        meta        = $metaFile
    }
}

# ---------- report：忙段切分 + 自动判读 ----------
function Get-Pctl {
    param([double[]]$Vals, [double]$P)
    if ($null -eq $Vals -or $Vals.Count -eq 0) { return 0 }
    $a = @($Vals | Sort-Object)
    $k = [math]::Min($a.Count - 1, [math]::Max(0, [int][math]::Floor(($a.Count - 1) * $P)))
    return $a[$k]
}

# 把 SKILL.md 里那张"判读口径"表写成规则：输出一句话结论 + 证据 + 下一步
function Get-Verdict {
    param($Rows, $Spans, [double]$WallMs, [double]$CpuMs, [double]$GpuMs, [double]$IdleRatio, [int]$CoreMax, [double]$PerOpMs)

    $gpuShare = if ($WallMs -gt 0) { 100.0 * $GpuMs / $WallMs } else { 0 }
    $cores = if ($WallMs -gt 0) { $CpuMs / $WallMs } else { 0 }
    $busiest = $null; $maxBusy = 0
    if ($Spans.Count) {
        $maxBusy = ($Spans | Measure-Object busy_threads -Maximum).Maximum
        $busiest = $Spans | Sort-Object wall_ms -Descending | Select-Object -First 1
    }

    $pts = New-Object System.Collections.Generic.List[string]
    if ($busiest) {
        $stepTxt = if ($PerOpMs -gt 0) { " · 每次操作 $([math]::Round($PerOpMs,0)) ms" } else { '' }
        $head = "最忙一段 $($busiest.wall_ms) ms / 均 $($busiest.cores_avg) 核 / p95 $($busiest.cores_p95) 核 / GPU $($busiest.gpu_share)%$stepTxt"
        $pts.Add($head)
    }
    $pts.Add("整窗 CPU $([math]::Round($CpuMs,0)) ms，GPU 3D $([math]::Round($GpuMs,0)) ms（$([math]::Round($gpuShare,1))% 占比），峰值并发 $CoreMax 核 / 共 $Ncpu 核")
    if ($maxBusy -gt 0) { $pts.Add("同时在跑的忙线程最多 $maxBusy 条（单样本 CPU ≥ $BusyMs ms 记一条）") }
    if ($IdleRatio -ge 30) { $pts.Add("$IdleRatio% 的样本 CPU 接近空转 —— 存在等锁 / 等事件 / 等 IO 的空窗") }

    $title = ''; $next = ''
    if ($IdleRatio -ge 80) {
        # 最高优先级：几乎没在算，任何"瓶颈"结论都不成立，先怀疑采样/操作没生效
        $title = "这段基本是空转：$IdleRatio% 的样本几乎没吃 CPU，只有 $($Spans.Count) 个短忙段"
        $next = '下一步：先确认操作真的作用到目标上（watch 里能看到负载突起再采），别拿这份数据下结论'
    }
    elseif ($gpuShare -ge 55) {
        $title = "GPU 才是瓶颈：GPU 3D 占用 $([math]::Round($gpuShare,0))%，CPU 只用了 $([math]::Round($cores,2)) 核"
        $next = '下一步：查纹理上传带宽、显存预算、同步点（glFinish / Map 等待），别在 CPU 算法上磨'
    }
    elseif ($cores -lt 1.3 -and $gpuShare -lt 10) {
        $title = "单线程串行：全程均价 $([math]::Round($cores,2)) 核，GPU 几乎没动（$([math]::Round($gpuShare,1))%）"
        $next = '下一步：找那把锁和 UI 主线程 —— 逐像素串行、BeginInvoke 排队、把计算塞回界面线程都会长这样'
    }
    elseif ($cores -ge 1.3 -and $gpuShare -lt 10 -and $maxBusy -le 3) {
        $title = "少数线程吃满：均价 $([math]::Round($cores,2)) 核，但只有 $maxBusy 条线程在跑，GPU $([math]::Round($gpuShare,1))%"
        $next = '下一步：多半是采样 / 搬数据的线程（见右侧线程排行），考虑拆并行度或改异步流水'
    }
    elseif ($cores -ge 1.3 -and $gpuShare -lt 10) {
        $title = "CPU 多线程算力打满：均价 $([math]::Round($cores,2)) 核 / $maxBusy 条忙线程，GPU $([math]::Round($gpuShare,1))%"
        $next = '下一步：算力已经用上了，看是否有重复计算、无效层请求、或可以下采样/缓存的中间结果'
    }
    else {
        $title = "混合负载：CPU 均价 $([math]::Round($cores,2)) 核、GPU 占用 $([math]::Round($gpuShare,1))%，需按忙段逐段看"
        $next = '下一步：对照下方忙段表，找墙钟最长的那一段单独复测'
    }
    if ($IdleRatio -ge 45 -and $IdleRatio -lt 80 -and $gpuShare -lt 10) {
        $next = '注意：近半样本在空转 —— 先把「等」和「算」分开测（用户感知的卡往往发生在空转之后的突发段）' + $next
    }

    return [pscustomobject]@{ title = $title; points = @($pts); next = $next }
}

function Invoke-Report {
    param([string]$Tag, [int]$Steps, [double]$BusyMs, [double]$GapMs, [int]$Top, [switch]$Json)

    $csv = Join-Path $Root "$Tag.csv"
    $side = Join-Path $Root "$Tag.threads.json"
    $mkFile = Join-Path $Root "$Tag.marks.json"
    $metaFile = Join-Path $Root "$Tag.meta.json"
    if (-not (Test-Path -LiteralPath $csv)) { throw "没有 $csv —— 先 winmon.ps1 cap -Tag $Tag" }
    $meta = $null
    if (Test-Path -LiteralPath $metaFile) {
        try { $meta = Get-Content -LiteralPath $metaFile -Raw | ConvertFrom-Json } catch { }
    }
    $rows = @(Import-Csv -LiteralPath $csv | ForEach-Object {
            [pscustomobject]@{
                t = [double]$_.t; dt = [double]$_.dt; cpu = [double]$_.cpu; cores = [double]$_.cores
                thr = [int]$_.thr; busy = [int]$_.busy; gpu3d = [double]$_.gpu3d; gpusum = [double]$_.gpusum
                ws = [double]$_.ws; top = $_.top
            }
        })
    if ($rows.Count -eq 0) { throw 'csv 是空的' }

    # 忙段切分：两段之间静默超过 GapMs 就断
    $spans = New-Object System.Collections.Generic.List[object]
    $cur = $null; $lastBusy = -1e9
    foreach ($r in $rows) {
        if ($r.cpu -ge $BusyMs) {
            if ($null -eq $cur -or (($r.t - $lastBusy) * 1000.0) -gt $GapMs) {
                if ($cur) { $spans.Add($cur) }
                $cur = [pscustomobject]@{ start = $r.t; end = $r.t; cpu = 0.0; maxcores = 0.0; maxbusy = 0; gpu = 0.0; n = 0; cs = New-Object System.Collections.Generic.List[double] }
            }
            $cur.end = $r.t
            $cur.cpu += $r.cpu
            $cur.gpu += ($r.gpu3d * $r.dt / 100.0)   # 占用% × 时长 = GPU 忙毫秒
            $cur.n++
            if ($r.dt -ge 8) { $cur.cs.Add($r.cores) }   # dt 太小的样本比值会爆（0.2ms 里干完 16 线程 → 80 核）
            if ($r.cores -gt $cur.maxcores -and $r.dt -ge 8) { $cur.maxcores = $r.cores }
            if ($r.busy -gt $cur.maxbusy) { $cur.maxbusy = $r.busy }
            $lastBusy = $r.t
        }
    }
    if ($cur) { $spans.Add($cur) }

    $medDt = ($rows | Select-Object -First ([math]::Min(50, $rows.Count)) | Measure-Object dt -Average).Average
    if (-not $medDt -or $medDt -le 0) { $medDt = 16 }
    $out = New-Object System.Collections.Generic.List[object]
    $i = 0
    foreach ($s in $spans) {
        $i++
        $wall = [math]::Round(($s.end - $s.start) * 1000.0 + $medDt, 0)
        $o = [ordered]@{
            span         = $i
            t_start      = [math]::Round($s.start, 2)
            wall_ms      = $wall
            cpu_ms       = [math]::Round($s.cpu, 0)
            cores_avg    = [math]::Round($s.cpu / [math]::Max(1, $wall), 2)
            cores_p95    = [math]::Round((Get-Pctl -Vals $s.cs.ToArray() -P 0.95), 2)
            cores_max    = [math]::Round($s.maxcores, 2)
            busy_threads = $s.maxbusy
            gpu_ms       = [math]::Round($s.gpu, 1)
            gpu_share    = [math]::Round(100.0 * $s.gpu / [math]::Max(1, $wall), 1)
            ms_per_step  = $null
        }
        if ($Steps -gt 0) { $o.ms_per_step = [math]::Round($wall / $Steps, 1) }
        $out.Add([pscustomobject]$o)
    }

    # 操作标记：把每两次按键之间的窗口当成一次"操作"，比手动猜 -Steps 准
    $markStats = $null
    if (Test-Path -LiteralPath $mkFile) {
        $mvRaw = Get-Content -LiteralPath $mkFile -Raw | ConvertFrom-Json
        $mv = @(@($mvRaw) | ForEach-Object { [double]$_ })
        if ($mv.Count -ge 2) {
            $walls = New-Object System.Collections.Generic.List[double]
            $cs = New-Object System.Collections.Generic.List[double]
            $gpuMsAcc = 0.0; $cpuMsAcc = 0.0
            for ($k = 1; $k -lt $mv.Count; $k++) {
                $a = [double]$mv[$k - 1]; $b = [double]$mv[$k]
                $w = ($b - $a) * 1000.0
                if ($w -le 0) { continue }
                $seg = @($rows | Where-Object { $_.t -ge $a -and $_.t -le $b })
                if ($seg.Count -eq 0) { continue }
                $c = ($seg | Measure-Object cpu -Sum).Sum
                $g = ($seg | ForEach-Object { $_.gpu3d * $_.dt / 100.0 } | Measure-Object -Sum).Sum
                $walls.Add($w); $cpuMsAcc += $c; $gpuMsAcc += $g
                if ($w -ge 8) { $cs.Add($c / $w) }
            }
            if ($walls.Count) {
                $sumWall = ($walls | Measure-Object -Sum).Sum
                $markStats = [pscustomobject]@{
                    ops       = $walls.Count
                    ms_avg    = [math]::Round($sumWall / $walls.Count, 1)
                    ms_p50    = [math]::Round((Get-Pctl -Vals $walls.ToArray() -P 0.5), 1)
                    ms_p95    = [math]::Round((Get-Pctl -Vals $walls.ToArray() -P 0.95), 1)
                    cores_avg = [math]::Round($cpuMsAcc / [math]::Max(1, $sumWall), 2)
                    gpu_share = [math]::Round(100.0 * $gpuMsAcc / [math]::Max(1, $sumWall), 1)
                }
            }
        }
    }

    $idle = @($rows | Where-Object { $_.cpu -lt $BusyMs })
    # 5.1 的 ConvertFrom-Json 接在管道里不展开数组，必须"先赋值再包装"，否则会拿到嵌套数组
    $thrTop = @()
    if (Test-Path -LiteralPath $side) {
        $allThr = Get-Content -LiteralPath $side -Raw | ConvertFrom-Json
        $thrTop = @(@($allThr) | Select-Object -First $Top)
    }

    $wallTotal = $rows[-1].t * 1000.0
    $cpuTotal = ($rows | Measure-Object cpu -Sum).Sum
    $gpuTotal = ($rows | ForEach-Object { $_.gpu3d * $_.dt / 100.0 } | Measure-Object -Sum).Sum
    $idleRatio = [math]::Round(100.0 * $idle.Count / $rows.Count, 1)
    $coreMax = ($rows | Measure-Object cores -Maximum).Maximum
    $perOp = if ($markStats) { $markStats.ms_avg } elseif ($Steps -gt 0 -and $spans.Count) { (($out | Measure-Object ms_per_step -Average).Average) } else { 0 }

    $verdict = Get-Verdict -Rows $rows -Spans $out -WallMs $wallTotal -CpuMs $cpuTotal -GpuMs $gpuTotal `
        -IdleRatio $idleRatio -CoreMax $coreMax -PerOpMs $perOp

    $summary = [pscustomobject]@{
        tag          = $Tag
        proc_name    = if ($meta) { $meta.name } else { '(未知进程：旧采样无 meta)' }
        proc_pid     = if ($meta) { $meta.pid } else { 0 }
        machine      = if ($meta) { $meta.machine } else { '' }
        started      = if ($meta) { $meta.started } else { '' }
        samples      = $rows.Count
        seconds      = [math]::Round($rows[-1].t, 2)
        ws_mb        = "$($rows[0].ws) -> $($rows[-1].ws)"
        idle_ratio   = $idleRatio
        span_count   = $spans.Count
        cpu_total_ms = [math]::Round($cpuTotal, 0)
        gpu_total_ms = [math]::Round($gpuTotal, 1)
        core_max     = [math]::Round($coreMax, 2)
        marks        = $markStats
        top_threads  = $thrTop
        spans        = $out
        verdict      = $verdict
        rows         = $rows
    }

    if ($Json) {
        $j = [ordered]@{
            tag = $summary.tag; samples = $summary.samples; seconds = $summary.seconds
            ws_mb = $summary.ws_mb; idle_ratio = $summary.idle_ratio; span_count = $summary.span_count
            cpu_total_ms = $summary.cpu_total_ms; gpu_total_ms = $summary.gpu_total_ms; core_max = $summary.core_max
            marks = $summary.marks; top_threads = $summary.top_threads; spans = $summary.spans; verdict = $summary.verdict
        }
        return ($j | ConvertTo-Json -Depth 5)
    }
    return $summary
}

# ---------- HTML 报告（单文件、离线、内联 SVG） ----------
$HtmlTpl = @'
<!doctype html>
<html lang="zh-CN"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>__TITLE__</title>
<style>
:root{--bg:#0e1216;--panel:#151c23;--line:#243039;--fg:#dbe7ee;--dim:#8aa0ad;--accent:#37d3c0;--warn:#e8a33d}
*{box-sizing:border-box}
body{margin:0;background:var(--bg);color:var(--fg);font:14px/1.55 ui-sans-serif,"Segoe UI","Microsoft YaHei",sans-serif}
.wrap{max-width:1120px;margin:0 auto;padding:26px 20px 56px}
h1{font-size:19px;margin:0 0 3px;font-weight:600}
.sub{color:var(--dim);font-size:12.5px;font-family:ui-monospace,Consolas,monospace}
.card{background:var(--panel);border:1px solid var(--line);border-radius:12px;padding:15px 17px;margin-top:14px}
.tag{font-size:11px;letter-spacing:.08em;color:var(--dim)}
.big{font-size:19px;font-weight:600;line-height:1.4;margin-top:4px}
ul.ev{margin:9px 0 0;padding-left:18px;color:#c3d2db;font-size:13px}
ul.ev li{margin:2px 0}
.next{margin-top:10px;font-size:13px;color:var(--warn);line-height:1.6}
.kpi{display:grid;grid-template-columns:repeat(5,1fr);gap:9px;margin-top:14px}
.kpi div{background:var(--panel);border:1px solid var(--line);border-radius:10px;padding:9px 11px}
.kpi b{display:block;font-size:18px;font-family:ui-monospace,Consolas,monospace}
.kpi span{font-size:11.5px;color:var(--dim)}
.chartbox{position:relative}
svg{display:block;width:100%;height:auto}
#tip{position:absolute;pointer-events:none;background:#0b1116f2;border:1px solid var(--line);border-radius:8px;padding:6px 9px;font:12px/1.5 ui-monospace,Consolas,monospace;display:none;white-space:nowrap;transform:translate(-50%,-115%)}
table{width:100%;border-collapse:collapse;font-size:12.5px;font-family:ui-monospace,Consolas,monospace}
#spans,#rubric{overflow-x:auto}
th,td{text-align:right;padding:5px 7px;border-bottom:1px solid #1d272f}
th:first-child,td:first-child{text-align:left}
th{color:var(--dim);font-weight:500}
tr.hot td{background:#1b262e;color:#fff}
.bars .row{display:grid;grid-template-columns:58px 1fr 74px;gap:9px;align-items:center;font:12px/1.95 ui-monospace,Consolas,monospace}
.track{background:#1b242c;height:9px;border-radius:5px;overflow:hidden}
.fill{height:100%;background:linear-gradient(90deg,#37d3c0,#2a8f9c)}
.note{color:var(--dim);font-size:12px;margin-top:7px;line-height:1.7}
h2{font-size:12.5px;margin:0 0 9px;color:var(--dim);font-weight:600;letter-spacing:.03em}
.cols{display:grid;grid-template-columns:1.3fr 1fr;gap:14px}
@media(max-width:880px){.cols{grid-template-columns:1fr}.kpi{grid-template-columns:repeat(2,1fr)}}
</style></head><body><div class="wrap">
<h1>__TITLE__</h1><div class="sub" id="sub"></div>

<div class="card"><div class="tag">结论</div>
<div class="big" id="vtitle"></div>
<ul class="ev" id="vpts"></ul>
<div class="next" id="vnext"></div></div>

<div class="kpi" id="kpi"></div>

<div class="card"><h2>时间线 · 线=并发核数（左轴） 面=GPU 3D 占用（右轴） 竖条=忙段</h2>
<div class="chartbox"><svg id="tl" viewBox="0 0 1000 300" style="aspect-ratio:1000/300"></svg><div id="tip"></div></div>
<div class="note" id="legend"></div></div>

<div class="cols">
<div class="card"><h2>忙段（两次静默超过阈值即断开）</h2><div id="spans"></div></div>
<div class="card"><h2>线程累计 CPU（ms）</h2><div class="bars" id="threads"></div>
<div class="note">线程 id 只在本次进程生命周期内有效；重启后编号会变。</div></div>
</div>

<div class="card" id="marksCard" style="display:none"><h2>按操作标记切分（每次按键 = 一次操作）</h2><div id="marks"></div></div>

<div class="card"><h2>判读口径</h2><div id="rubric"></div></div>
<script>
const D = __DATA__;
const M = D.meta, S = D.series, el = id => document.getElementById(id);

el('sub').textContent = M.name + ' (pid ' + M.pid + ') · ' + M.seconds + ' s · ' + M.samples +
  ' 样本 @ ' + M.hz + ' Hz · ' + M.machine;

el('vtitle').textContent = D.verdict.title;
el('vpts').innerHTML = (D.verdict.points || []).map(p => '<li>' + p + '</li>').join('');
el('vnext').textContent = D.verdict.next;

const kpis = [
  ['窗口', M.seconds + ' s'],
  ['CPU 累计', M.cpu_total_ms + ' ms'],
  ['GPU 3D 累计', M.gpu_total_ms + ' ms'],
  ['空闲样本占比', M.idle_ratio + ' %'],
  ['峰值并发核', M.core_max + ' / ' + M.ncpu]
];
el('kpi').innerHTML = kpis.map(k => '<div><b>' + k[1] + '</b><span>' + k[0] + '</span></div>').join('');

/* ---- 时间线 ---- */
const NS = 'http://www.w3.org/2000/svg', svg = el('tl'), tip = el('tip');
const W = 1000, H = 300, P = {l:46, r:48, t:14, b:26};
const sec = Math.max(0.001, M.seconds);
const X = t => P.l + (t / sec) * (W - P.l - P.r);
const coreAxis = Math.max(1, Math.ceil(M.core_max * 1.2));
const YC = c => P.t + (1 - c / coreAxis) * (H - P.t - P.b);
const YG = g => P.t + (1 - g / 100) * (H - P.t - P.b);
function add(tag, attrs, txt) {
  const e = document.createElementNS(NS, tag);
  for (const k in attrs) e.setAttribute(k, attrs[k]);
  if (txt !== undefined) e.textContent = txt;
  svg.appendChild(e); return e;
}
for (let i = 0; i <= 4; i++) {
  const c = coreAxis * i / 4, y = YC(c);
  add('line', {x1: P.l, x2: W - P.r, y1: y, y2: y, stroke: '#1d272f', 'stroke-width': 1});
  add('text', {x: P.l - 8, y: y + 4, fill: '#7d919d', 'font-size': 11, 'text-anchor': 'end',
               'font-family': 'ui-monospace,Consolas,monospace'}, (Math.round(c * 10) / 10).toString());
  add('text', {x: W - P.r + 8, y: y + 4, fill: '#a98446', 'font-size': 11,
               'font-family': 'ui-monospace,Consolas,monospace'}, (100 - 25 * i) + '%');
}
add('text', {x: P.l, y: H - 6, fill: '#7d919d', 'font-size': 11}, '0 s');
add('text', {x: W - P.r, y: H - 6, fill: '#7d919d', 'font-size': 11, 'text-anchor': 'end'}, sec.toFixed(1) + ' s');

(D.spans || []).forEach(s => {
  add('rect', {x: X(s.t_start), y: P.t, width: Math.max(1.5, X(s.t_start + s.wall_ms / 1000) - X(s.t_start)),
               height: H - P.t - P.b, fill: '#37d3c0', opacity: 0.10});
});
if (S.t.length > 1) {
  let ga = 'M' + X(S.t[0]) + ',' + (H - P.b);
  for (let i = 0; i < S.t.length; i++) ga += ' L' + X(S.t[i]).toFixed(1) + ',' + YG(S.gpu[i]).toFixed(1);
  ga += ' L' + X(S.t[S.t.length - 1]) + ',' + (H - P.b) + ' Z';
  add('path', {d: ga, fill: '#e8a33d', opacity: 0.16});
  let cp = '';
  for (let i = 0; i < S.t.length; i++) cp += (i ? ' L' : 'M') + X(S.t[i]).toFixed(1) + ',' + YC(S.cores[i]).toFixed(1);
  add('path', {d: cp, fill: 'none', stroke: '#37d3c0', 'stroke-width': 1.4, 'stroke-linejoin': 'round'});
}
const guide = add('line', {x1: P.l, x2: P.l, y1: P.t, y2: H - P.b, stroke: '#9fb3bf', 'stroke-dasharray': '3 3', opacity: 0});
const dot = add('circle', {cx: P.l, cy: P.t, r: 4, fill: '#37d3c0', opacity: 0});
const hit = add('rect', {x: P.l, y: P.t, width: W - P.l - P.r, height: H - P.t - P.b, fill: 'transparent'});

hit.addEventListener('mousemove', e => {
  const r = svg.getBoundingClientRect();
  const vx = (e.clientX - r.left) / r.width * W;
  const t = (vx - P.l) / (W - P.l - P.r) * sec;
  let i = Math.round(t / sec * (S.t.length - 1));
  i = Math.max(0, Math.min(S.t.length - 1, i));
  const gx = X(S.t[i]), gy = YC(S.cores[i]);
  guide.setAttribute('x1', gx); guide.setAttribute('x2', gx); guide.setAttribute('opacity', 0.55);
  dot.setAttribute('cx', gx); dot.setAttribute('cy', gy); dot.setAttribute('opacity', 1);
  tip.style.display = 'block';
  tip.style.left = (gx / W * r.width) + 'px';
  tip.style.top = (gy / H * r.height) + 'px';
  tip.innerHTML = 't=' + S.t[i].toFixed(2) + 's<br>核 ' + S.cores[i].toFixed(2) +
    ' · CPU ' + S.cpu[i].toFixed(1) + 'ms<br>GPU3D ' + Math.round(S.gpu[i]) +
    '% · busy ' + S.busy[i] + '/' + S.thr[i] + '<br>WS ' + Math.round(S.ws[i]) + ' MB';
});
hit.addEventListener('mouseleave', () => {
  tip.style.display = 'none'; guide.setAttribute('opacity', 0); dot.setAttribute('opacity', 0);
});
el('legend').textContent = '采样 ' + M.samples + ' 个点，平均间隔 ' + (sec * 1000 / Math.max(1, S.t.length)).toFixed(1) +
  ' ms；GPU 采用 GPU Engine 计数器按 pid 过滤，只统计 engtype_3d 实例。';

/* ---- 忙段表 ---- */
const hasStep = (D.spans || []).some(s => s.ms_per_step !== null && s.ms_per_step !== undefined);
let hotIdx = -1, hotWall = -1;
(D.spans || []).forEach((s, i) => { if (s.wall_ms > hotWall) { hotWall = s.wall_ms; hotIdx = i; } });
let th = '<table><tr><th>#</th><th>起点 s</th><th>墙钟 ms</th><th>CPU ms</th><th>核均</th><th>p95</th><th>busy</th><th>GPU%</th>' +
  (hasStep ? '<th>ms/步</th>' : '') + '</tr>';
(D.spans || []).forEach((s, i) => {
  th += '<tr' + (i === hotIdx ? ' class="hot"' : '') + '><td>' + s.span + '</td><td>' + s.t_start + '</td><td>' + s.wall_ms +
    '</td><td>' + s.cpu_ms + '</td><td>' + s.cores_avg + '</td><td>' + s.cores_p95 + '</td><td>' + s.busy_threads +
    '</td><td>' + s.gpu_share + '</td>' + (hasStep ? '<td>' + s.ms_per_step + '</td>' : '') + '</tr>';
});
th += '</table>';
el('spans').innerHTML = (D.spans && D.spans.length) ? th :
  '<div class="note">没有超过阈值的忙段 —— 这段时间进程基本在空转，或阈值（BusyMs）设得太高。</div>';

/* ---- 线程排行 ---- */
if (D.threads && D.threads.length) {
  const mx = Math.max.apply(null, D.threads.map(t => t.ms).concat([1]));
  el('threads').innerHTML = D.threads.slice(0, 12).map(t =>
    '<div class="row"><span>#' + t.id + '</span><div class="track"><div class="fill" style="width:' +
    (100 * t.ms / mx).toFixed(1) + '%"></div></div><span>' + Math.round(t.ms) + ' ms</span></div>').join('');
} else {
  el('threads').innerHTML = '<div class="note">（未采集到线程增量）</div>';
}

/* ---- 标记切分 ---- */
if (D.marks) {
  el('marksCard').style.display = '';
  const mk = D.marks;
  el('marks').innerHTML = '<div class="kpi" style="margin:0"><div><b>' + mk.ops + '</b><span>操作次数</span></div>' +
    '<div><b>' + mk.ms_avg + ' ms</b><span>平均每次</span></div>' +
    '<div><b>' + mk.ms_p50 + ' ms</b><span>中位数</span></div>' +
    '<div><b>' + mk.ms_p95 + ' ms</b><span>p95</span></div>' +
    '<div><b>' + mk.cores_avg + ' 核</b><span>平均并发 · GPU ' + mk.gpu_share + '%</span></div></div>';
}

/* ---- 口径表 ---- */
const rubric = [
  ['cores_avg ≈ 1，busy ≈ 1~2', '单线程瓶颈：锁、UI 线程、逐像素串行'],
  ['cores_avg 高但 busy 只有 2~3', '少数线程吃满（多半是采样 / gather 线程在搬数据）'],
  ['GPU 占比 < 5% 而墙钟很长', 'GPU 不是瓶颈，别去优化渲染管线，去查 CPU 填充'],
  ['GPU 占比 > 60%', '真的在等 GPU：查纹理上传 / 带宽 / 同步点'],
  ['同一动作墙钟忽大忽小、核数不变', '排队或 IO 抖动，不是算力问题'],
  ['空闲占比很高但用户喊卡', '卡在等事件 / 等锁，不在算：查主线程阻塞而不是算法']
];
el('rubric').innerHTML = '<table>' + rubric.map(r => '<tr><td>' + r[0] + '</td><td style="text-align:left">' + r[1] + '</td></tr>').join('') + '</table>';
</script>
</div></body></html>
'@

function Build-Html {
    param($Summary, [string]$Path)

    $rows = $Summary.rows
    $series = [ordered]@{ t = @(); cpu = @(); cores = @(); gpu = @(); busy = @(); thr = @(); ws = @() }
    foreach ($r in $rows) {
        $series.t += [math]::Round($r.t, 2)
        $series.cpu += [math]::Round($r.cpu, 1)
        $series.cores += [math]::Round($r.cores, 2)
        $series.gpu += [math]::Round($r.gpu3d, 1)
        $series.busy += $r.busy
        $series.thr += $r.thr
        $series.ws += $r.ws
    }
    $hz = [math]::Round($rows.Count / [math]::Max(0.001, $rows[-1].t), 1)

    $meta = [ordered]@{
        name         = $Summary.proc_name
        pid          = $Summary.proc_pid
        seconds      = $Summary.seconds
        samples      = $Summary.samples
        hz           = $hz
        machine      = $Summary.machine
        ncpu         = $Ncpu
        core_max     = $Summary.core_max
        cpu_total_ms = $Summary.cpu_total_ms
        gpu_total_ms = $Summary.gpu_total_ms
        idle_ratio   = $Summary.idle_ratio
    }
    $data = [ordered]@{
        meta    = $meta
        series  = $series
        # 注意：不能写 @($List) —— PS 对 List[object] 变量套 @() 会抛 "Argument types do not match"
        spans   = [object[]]$Summary.spans
        threads = [object[]]$Summary.top_threads
        marks   = $Summary.marks
        verdict = $Summary.verdict
    }
    $json = $data | ConvertTo-Json -Depth 8 -Compress
    $json = $json.Replace('</', '<\/')

    $title = "winmon 报告 · $($Summary.proc_name) (pid $($Summary.proc_pid))"
    $htmlOut = $HtmlTpl.Replace('__TITLE__', $title).Replace('__DATA__', $json)
    Write-Text -Path $Path -Text $htmlOut
    return $Path
}

# ---------- watch：终端实时面板 ----------
function New-Bar {
    param([double]$Frac, [int]$Width = 26)
    if ($Width -lt 4) { $Width = 4 }
    $f = [math]::Max(0, [math]::Min(1, $Frac))
    $n = [int][math]::Round($f * $Width)
    return ('█' * $n) + ('░' * ($Width - $n))
}

function Invoke-Watch {
    param([int]$ProcId, [int]$Seconds, [int]$Interval)

    $id = $ProcId
    $pdh = Open-GpuCounter -ProcId $id
    $p = Get-Process -Id $id
    $prev = @{}; $acc = @{}
    foreach ($t in $p.Threads) { try { $prev[$t.Id] = $t.TotalProcessorTime.TotalSeconds; $acc[$t.Id] = 0.0 } catch { } }

    $t0 = [datetime]::Now
    $prevT = $t0
    $lastBusyAt = -1.0
    $busyCount = 0; $busyWall = 0.0
    $w = 78
    try { $w = [math]::Min(92, [math]::Max(60, [Console]::WindowWidth - 1)) } catch { }
    $barW = [math]::Max(16, $w - 40)
    $first = $true

    try {
        while ($true) {
            $now = [datetime]::Now
            if ($Seconds -gt 0 -and ($now - $t0).TotalSeconds -ge $Seconds) { break }
            $dt = ($now - $prevT).TotalMilliseconds
            if ($dt -le 0) { $dt = 1 }
            $st = Measure-Step -Proc $p -Prev $prev -Acc $acc -BusyMs 3
            if ($null -eq $st) { break }

            $gm = 0.0
            if ($pdh -eq 'ok') {
                $g = [WinPdh]::Gpu(); $pp = $g.Split(';')
                if ($pp.Count -eq 2) { $gm = [double]$pp[0] }
            }
            $cores = [math]::Min($Ncpu, $st.cpu / $dt)
            if ($st.cpu -ge 3) { $lastBusyAt = ($now - $t0).TotalSeconds; $busyCount++; $busyWall += $st.cpu }

            $top3 = ($st.snap.GetEnumerator() | Sort-Object Value -Descending | Select-Object -First 3 |
                ForEach-Object { "$($_.Key):$([math]::Round($_.Value,0))ms" }) -join '  '
            $ws = 0; try { $ws = [math]::Round($p.WorkingSet64 / 1MB, 0) } catch { }
            $el = ($now - $t0).TotalSeconds
            $sinceBusy = if ($lastBusyAt -ge 0) { [math]::Round($el - $lastBusyAt, 1) } else { -1 }

            $lines = @()
            $lines += " winmon watch  $($p.ProcessName) (pid $id)  [$([math]::Round($el,1))s]"
            $lines += " WS ${ws} MB   threads $($st.thr)   busy $($st.busy)"
            $lines += " CPU [" + (New-Bar ($cores / $Ncpu) $barW) + "] $([math]::Round($cores,2))/$Ncpu 核"
            $lines += " GPU [" + (New-Bar ($gm / 100.0) $barW) + "] $([math]::Round($gm,0))%"
            $lines += " top  " + $top3
            if ($sinceBusy -lt 0) { $lines += " 还没出现忙段 —— 让目标动起来（换层/滚动/重算）才看得见东西" }
            elseif ($sinceBusy -lt 0.6) {
                $avg = if ($busyCount -gt 0) { [math]::Round($busyWall / $busyCount, 1) } else { 0 }
                $lines += " 正在忙 · 累计 $busyCount 个忙样本 · 平均单样本 $avg ms"
            }
            else { $lines += " 上次忙段在 $sinceBusy s 前（共 $busyCount 个忙样本）" }

            $buf = New-Object System.Text.StringBuilder
            if ($first) { [void]$buf.Append("$esc[2J$esc[H"); $first = $false } else { [void]$buf.Append("$esc[H") }
            foreach ($ln in $lines) {
                $s = $ln
                if ($s.Length -gt $w) { $s = $s.Substring(0, $w) }
                [void]$buf.Append($s.PadRight($w)).Append("$esc[K`n")
            }
            [void]$buf.Append(" q 退出").Append("$esc[K`n")
            try { [Console]::Write($buf.ToString()) } catch { Write-Output $lines }

            try {
                if ([Console]::KeyAvailable) {
                    $k = [Console]::ReadKey($true)
                    if ($k.Key -eq 'Q' -or $k.Key -eq 'Escape') { break }
                }
            } catch { }

            $prevT = $now
            $sleep = $Interval - ([datetime]::Now - $now).TotalMilliseconds
            if ($sleep -gt 1) { Start-Sleep -Milliseconds ([int]$sleep) }
        }
    } finally {
        if ($pdh -eq 'ok') { [WinPdh]::Close() }
        try { [Console]::Write("$esc[2J$esc[H") } catch { }
    }
}

# ---------- 入口 ----------
switch ($Cmd.ToLower()) {
    'top' {
        $t = @(Get-TopProcs -N $Top -SampleMs 500)
        if ($Json) { return ($t | ConvertTo-Json -Depth 3) }
        "== 谁在吃 CPU（$Ncpu 逻辑核，$([math]::Round(100.0/$Ncpu,1))% ≈ 1 核）=="
        $t | Format-Table @{n = 'pid'; e = { $_.pid } }, name, cores,
        @{n = 'cpu%'; e = { $_.cpu_pct } }, @{n = 'WS_MB'; e = { $_.ws_mb } }, threads -AutoSize |
            Out-String -Width 200
    }
    'find' {
        $sys = [pscustomobject]@{
            cpu_cores_logical = $Ncpu
            cpu_name          = (Get-CimInstance Win32_Processor | Select-Object -First 1).Name
            ram_gb            = [math]::Round((Get-CimInstance Win32_ComputerSystem).TotalPhysicalMemory / 1GB, 0)
            gpu               = (Get-CimInstance Win32_VideoController | Select-Object -ExpandProperty Name) -join ' / '
        }
        $procs = if ($Name) {
            @(Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.ProcessName -match $Name } |
                Select-Object @{n = 'pid'; e = { $_.Id } }, @{n = 'name'; e = { $_.ProcessName } },
                @{n = 'threads'; e = { $_.Threads.Count } }, @{n = 'ws_mb'; e = { [math]::Round($_.WorkingSet64 / 1MB, 0) } })
        } else { @(Get-VgProcesses) }
        $inst = @(Get-VgInstalls)
        $tops = @(Get-TopProcs -N 6 -SampleMs 400)
        if ($Json) {
            [pscustomobject]@{ system = $sys; target = $procs; running = $tops; installs = $inst } | ConvertTo-Json -Depth 5
        } else {
            '== 机器 =='
            "  $($sys.cpu_name)  |  $($sys.cpu_cores_logical) 逻辑核 | $($sys.ram_gb) GB RAM | $($sys.gpu)"
            '== 当前最吃 CPU 的进程 =='
            if ($tops.Count -eq 0) { '  （无）' } else { $tops | Format-Table -AutoSize | Out-String -Width 200 }
            "== 目标进程$([string]::Concat($(if ($Name) { "（-Name $Name）" } else { '（VG 预设）' }))) =="
            if ($procs.Count -eq 0) { '  （无）' } else { $procs | Format-Table -AutoSize | Out-String -Width 200 }
            '== 已安装 VG =='
            if ($inst.Count -eq 0) { '  （无 —— 通用模式下可忽略）' } else { $inst | Format-Table -AutoSize | Out-String -Width 200 }
        }
    }
    'dll' {
        if ($Dir) { $dirs = @($Dir) }
        else {
            $dirs = @(Get-VgInstalls | Where-Object { $_.product -match $Version } | Select-Object -ExpandProperty dir)
            if ($dirs.Count -eq 0) { $dirs = @(Get-VgInstalls | Select-Object -ExpandProperty dir) }
        }
        if ($dirs.Count -eq 0) { throw "没找到安装目录，用 -Dir 指定" }
        foreach ($d in $dirs) {
            "== $d =="
            Get-ChildItem -LiteralPath $d -Filter '*.dll' -ErrorAction SilentlyContinue |
                Where-Object { $_.Name -match 'grid_drawing|graphics|core|texture|multi|render' } |
                Select-Object Name, @{n = 'KB'; e = { [math]::Round($_.Length / 1KB, 1) } } |
                Format-Table -AutoSize | Out-String -Width 200
        }
    }
    'cap' {
        $res = Resolve-TargetPid -Wanted $ProcId -Pattern $Name
        $id = $res.pid
        $r = Invoke-Cap -ProcId $id -Tag $Tag -Seconds $Seconds -Hz $Hz -Marks:$Marks
        if ($Json) { $r | ConvertTo-Json -Depth 3 } else {
            "pid=$($r.pid) (target=$($res.how)) samples=$($r.samples) rate=$($r.rate_hz)Hz gpu_counter=$($r.gpu_counter) marks=$($r.marks)"
            "csv: $($r.csv)"
        }
    }
    'watch' {
        $res = Resolve-TargetPid -Wanted $ProcId -Pattern $Name
        Invoke-Watch -ProcId $res.pid -Seconds $Seconds -Interval $Interval
    }
    'report' {
        $r = Invoke-Report -Tag $Tag -Steps $Steps -BusyMs $BusyMs -GapMs $GapMs -Top $Top -Json:$Json
        if ($Json) { return $r }

        $pidTxt = if ($r.proc_pid -gt 0) { "(pid $($r.proc_pid))" } else { '' }
        "tag=$($r.tag)  目标=$($r.proc_name)$pidTxt  samples=$($r.samples) 窗口=$($r.seconds)s 空闲占比=$($r.idle_ratio)% WS=$($r.ws_mb)MB"
        "CPU总=$($r.cpu_total_ms)ms  GPU总=$($r.gpu_total_ms)ms  峰值核=$($r.core_max)  忙段=$($r.span_count)"
        if ($r.marks) { "标记：$($r.marks.ops) 次操作 · 平均 $($r.marks.ms_avg)ms / p50 $($r.marks.ms_p50) / p95 $($r.marks.ms_p95) · $($r.marks.cores_avg) 核 · GPU $($r.marks.gpu_share)%" }
        ''
        "【结论】$($r.verdict.title)"
        foreach ($pt in $r.verdict.points) { "  · $pt" }
        "  → $($r.verdict.next)"
        ''
        if ($r.top_threads.Count) {
            "线程累计(ms): " + (($r.top_threads | ForEach-Object { "$($_.id)=$($_.ms)" }) -join '  ')
        }
        if ($r.spans.Count) { $r.spans | Format-Table -AutoSize | Out-String -Width 200 }

        $outHtml = if ($Html) { $Html } else { Join-Path $Root "$($r.tag).html" }
        $p = Build-Html -Summary $r -Path $outHtml
        "html: $p"
        if ($Open) { Start-Process $p }
    }
    default {
        Get-Content -LiteralPath $PSCommandPath -TotalCount 26 | Select-Object -Skip 2
    }
}

