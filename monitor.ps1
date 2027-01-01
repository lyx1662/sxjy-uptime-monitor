#Requires -Version 5.1
<#
    山西省教育公共服务平台 · 可用性监测（单次执行）
    ------------------------------------------------------------------
    由 Windows 计划任务每 N 分钟调用一次；也可以手动运行。
    检测项：平台首页 / 首页正文 / 登录入口 / 统一认证后端 / 综评平台入口
    状态变化时：Server酱 / PushPlus / 本机弹窗 通知，并生成 dashboard.html 看板。
    作者：大肥鱼（为永祥搭建）
#>
[CmdletBinding()]
param(
    [switch]$Loop,
    [int]$LoopSeconds = 0,
    [switch]$NoNotify,
    [switch]$NoSessionCheck,
    [switch]$TestNotify,
    [switch]$TestEmail
)

$ErrorActionPreference = 'Stop'

$script:Root = $PSScriptRoot
if ([string]::IsNullOrEmpty($script:Root)) {
    $script:Root = Split-Path -Parent $MyInvocation.MyCommand.Path
}

$script:P = @{
    Config    = Join-Path $script:Root 'config.json'
    Template  = Join-Path $script:Root 'template.html'
    StateDir  = Join-Path $script:Root 'state'
    State     = Join-Path $script:Root 'state\state.json'
    History   = Join-Path $script:Root 'state\history.jsonl'
    Events    = Join-Path $script:Root 'state\events.jsonl'
    EventBundle = Join-Path $script:Root 'events-history.js'
    VersionFile = Join-Path $script:Root 'version.json'
    Changelog = Join-Path $script:Root 'changelog.html'
    ChangelogTpl = Join-Path $script:Root 'changelog-template.html'
    LogDir    = Join-Path $script:Root 'logs'
    Dashboard = Join-Path $script:Root 'dashboard.html'
    StatusTxt = Join-Path $script:Root 'status.txt'
    Lock      = Join-Path $script:Root '.monitor.lock'
}

foreach ($d in @($script:P.StateDir, $script:P.LogDir)) {
    if (-not (Test-Path -LiteralPath $d)) {
        New-Item -ItemType Directory -Path $d -Force | Out-Null
    }
}

# ------------------------------------------------------------------
# 配置
# ------------------------------------------------------------------
function Get-CfgValue {
    param($Object, [string]$Name, $Default)
    if ($null -eq $Object) { return $Default }
    try {
        $prop = $Object.PSObject.Properties[$Name]
        if ($null -ne $prop -and $null -ne $prop.Value) { return $prop.Value }
    } catch { }
    return $Default
}

$script:Config = $null
try {
    $script:Config = Get-Content -LiteralPath $script:P.Config -Raw -Encoding UTF8 | ConvertFrom-Json
} catch {
    Write-Host "读取 config.json 失败：$($_.Exception.Message)" -ForegroundColor Red
    exit 1
}
$script:NotifyCfg = $script:Config.notify
$script:NoNotifyMode = [bool]$NoNotify

# ------------------------------------------------------------------
# 小工具
# ------------------------------------------------------------------
function Format-Dt { param([datetime]$D) return $D.ToString('yyyy-MM-dd HH:mm:ss') }
function Format-DtShort { param([datetime]$D) return $D.ToString('MM-dd HH:mm') }

function Get-DurationText {
    param([datetime]$From, [datetime]$To)
    $span = $To - $From
    if ($span.TotalMinutes -lt 1) { return '不到 1 分钟' }
    if ($span.TotalMinutes -lt 60) { return ('{0} 分钟' -f [int]$span.TotalMinutes) }
    if ($span.TotalHours -lt 24) { return ('{0} 小时 {1} 分钟' -f [int]$span.TotalHours, $span.Minutes) }
    return ('{0} 天 {1} 小时' -f [int]$span.TotalDays, $span.Hours)
}

function Get-StatusLabel {
    param([string]$S)
    switch ($S) {
        'UP' { return '正常' }
        'DOWN' { return '异常' }
        default { return '检测中' }
    }
}

function Get-HttpReason {
    param([int]$Code)
    switch ($Code) {
        400 { return '（请求错误）' }
        403 { return '（拒绝访问）' }
        404 { return '（页面不存在）' }
        405 { return '（方法不允许）' }
        500 { return '（服务器内部错误）' }
        502 { return '（网关错误：后端服务未响应）' }
        503 { return '（服务不可用）' }
        504 { return '（网关超时）' }
        default { return '' }
    }
}

function Write-MonitorLog {
    param([string]$Level, [string]$Message)
    try {
        $now = Get-Date
        $file = Join-Path $script:P.LogDir ('monitor-{0}.log' -f $now.ToString('yyyyMM'))
        $line = '[{0}] [{1}] {2}' -f $now.ToString('yyyy-MM-dd HH:mm:ss'), $Level, $Message
        [System.IO.File]::AppendAllText($file, $line + [Environment]::NewLine, [System.Text.UTF8Encoding]::new($false))
    } catch { }
}

# ------------------------------------------------------------------
# 状态文件
# ------------------------------------------------------------------
function New-MonitorState {
    return [pscustomobject]@{
        version            = 1
        initialized        = $false
        overall            = 'UNKNOWN'
        overallSince       = $null
        platformSince      = $null
        platformStatus     = ''
        platformExcludedSeconds = 0
        localNetBad        = $false
        localNetReason     = ''
        localNetNotifiedAt = $null
        localNetSince      = $null
        sessionBadSince    = $null
        lastSessionBad     = $false
        lastNotifiedStatus = ''
        lastNotifyAt       = $null
        suppressUntil      = $null
        flapNotifiedAt     = $null
        lastCheck          = $null
        lastSuccess        = $null
        targets            = @{}
        history            = @()
        events             = @()
        transitions        = @()
    }
}

function Read-MonitorState {
    $state = $null
    if (Test-Path -LiteralPath $script:P.State) {
        try {
            $state = Get-Content -LiteralPath $script:P.State -Raw -Encoding UTF8 | ConvertFrom-Json
        } catch {
            Write-MonitorLog 'WARN' ('状态文件损坏，已重建：' + $_.Exception.Message)
            $state = $null
        }
    }
    if ($null -eq $state) { return (New-MonitorState) }

    # 补齐字段
    foreach ($n in @('version', 'initialized', 'overall', 'overallSince', 'platformSince', 'platformStatus', 'platformExcludedSeconds', 'localNetBad', 'localNetReason', 'localNetNotifiedAt', 'localNetSince', 'sessionBadSince', 'lastSessionBad', 'lastNotifiedStatus', 'lastNotifyAt',
                     'suppressUntil', 'flapNotifiedAt', 'lastCheck', 'lastSuccess')) {
        if ($null -eq $state.PSObject.Properties[$n]) {
            $state | Add-Member -NotePropertyName $n -NotePropertyValue $null
        }
    }
    # targets 转成哈希表
    $tbl = @{}
    if ($null -ne $state.targets) {
        foreach ($p in $state.targets.PSObject.Properties) { $tbl[$p.Name] = $p.Value }
    }
    $state.targets = $tbl
    foreach ($n in @('history', 'events', 'transitions')) {
        if ($null -eq $state.PSObject.Properties[$n]) {
            $state | Add-Member -NotePropertyName $n -NotePropertyValue @()
        } else {
            $state.$n = @($state.$n)
        }
    }
    return $state
}

function Save-MonitorState {
    param($State)
    $tmp = $script:P.State + '.tmp'
    $json = $State | ConvertTo-Json -Depth 20
    [System.IO.File]::WriteAllText($tmp, $json, [System.Text.UTF8Encoding]::new($false))
    Move-Item -LiteralPath $tmp -Destination $script:P.State -Force
}

function Add-MonitorEvent {
    param($State, [string]$Kind, [string]$Text)
    $now = Get-Date
    $ms = [DateTimeOffset]::Now.ToUnixTimeMilliseconds()
    # 持久化到 events.jsonl（看板“最近事件”从这里读，保留完整历史）
    try {
        $obj = [pscustomobject]@{ t = $ms; kind = $Kind; text = $Text }
        [System.IO.File]::AppendAllText($script:P.Events, (($obj | ConvertTo-Json -Compress) + "`n"), [System.Text.UTF8Encoding]::new($false))
    } catch { }
    $State.events = @($State.events) + @([pscustomobject]@{
        t    = $now.ToString('o')
        kind = $Kind
        text = $Text
    })
    if ($State.events.Count -gt 120) {
        $State.events = @($State.events | Select-Object -Last 120)
    }
    Write-MonitorLog $Kind $Text
}

# ------------------------------------------------------------------
# 历史记录（单独文件，和 state.json 解耦，状态被重置也不丢时间轴）
# ------------------------------------------------------------------
function ConvertTo-DateTimeSafe {
    param($Value)
    if ($null -eq $Value) { return $null }
    if ($Value -is [datetime]) { return [datetime]$Value }
    $s = [string]$Value
    if ([string]::IsNullOrWhiteSpace($s)) { return $null }
    try { return [datetime]::Parse($s, [System.Globalization.CultureInfo]::InvariantCulture) } catch { }
    try { return [datetime]::Parse($s) } catch { }
    $formats = @('yyyy-MM-ddTHH:mm:ss.fffffffzzz', 'yyyy-MM-ddTHH:mm:sszzz', 'yyyy-MM-dd HH:mm:ss', 'M/d/yyyy H:mm:ss', 'M/d/yyyy h:mm:ss tt')
    foreach ($f in $formats) {
        try { return [datetime]::ParseExact($s, $f, [System.Globalization.CultureInfo]::InvariantCulture) } catch { }
    }
    return $null
}

function ConvertTo-IsoString {
    param($Value)
    if ($null -eq $Value) { return '' }
    $dt = ConvertTo-DateTimeSafe $Value
    if ($null -eq $dt) { return [string]$Value }
    return $dt.ToString('o')
}

function Add-MonitorHistoryRecord {
    param([string]$Mark, [string]$SessionMark = '')
    $ms = [DateTimeOffset]::Now.ToUnixTimeMilliseconds()
    $line = '{"t":' + $ms + ',"o":"' + $Mark + '"'
    if (-not [string]::IsNullOrEmpty($SessionMark)) { $line = $line + ',"s":"' + $SessionMark + '"' }
    $line = $line + '}'
    try {
        [System.IO.File]::AppendAllText($script:P.History, $line + "`n", [System.Text.UTF8Encoding]::new($false))
    } catch { }
}

function Repair-MonitorHistoryMarks {
    # 旧版本把所有登录异常都记成 A，无法区分“平台登录后异常”和“本机会话失效”。
    # 这里用 events.jsonl 里的 SESSION_CHECK/NOTIFY 记录做一次性迁移：A -> P 或 L。
    $flag = Join-Path $script:P.StateDir 'history-marks-v2.flag'
    if (Test-Path -LiteralPath $flag) { return }
    $histFile = $script:P.History
    if (-not (Test-Path -LiteralPath $histFile)) { return }
    $lines = @()
    try { $lines = [System.IO.File]::ReadAllLines($histFile, [System.Text.Encoding]::UTF8) } catch { return }
    if ($lines.Count -eq 0) { return }

    # 收集登录态事件，按时间排序，并归类 P（平台侧）/ L（本机侧）/ OK
    $sessionEvents = New-Object System.Collections.Generic.List[object]
    foreach ($e in @(Read-MonitorEvents -Max 200000)) {
        $kind = [string]$e.kind
        $text = [string]$e.text
        $cls = $null
        if ($kind -eq 'SESSION_CHECK') {
            if ($text -like '*正常*') { $cls = 'OK' }
            elseif ($text -like '*登录会话已失效*' -or $text -like '*需要重新双击*') { $cls = 'L' }
            else { $cls = 'P' }
        } elseif ($kind -eq 'SESSION_OK') { $cls = 'OK' }
        elseif ($kind -eq 'SESSION_EXPIRED' -or $kind -eq 'SESSION_NOSESSION') { $cls = 'L' }
        elseif ($kind -eq 'SESSION_NOAUTH' -or $kind -eq 'SESSION_ERROR') { $cls = 'P' }
        elseif ($kind -eq 'NOTIFY') {
            if ($text -like '*登录会话失效*' -or $text -like '*请更新*') { $cls = 'L' }
            elseif ($text -like '*已恢复正常*') { $cls = 'OK' }
            elseif ($text -like '*登录态检测异常*' -or $text -like '*未授权*' -or $text -like '*nginx*') { $cls = 'P' }
        }
        if ($null -ne $cls) { $sessionEvents.Add([pscustomobject]@{ t = [long]$e.t; cls = $cls }) }
    }
    $ev = @($sessionEvents | Sort-Object t)

    $changed = 0
    $out = New-Object System.Collections.Generic.List[string]
    foreach ($line in $lines) {
        $text = $line.Trim()
        if ($text -eq '') { continue }
        try { $o = $text | ConvertFrom-Json } catch { $out.Add($text); continue }
        $ms = [long]0
        try { $ms = [long]$o.t } catch { }
        $mark = ''
        if ($null -ne $o.PSObject.Properties['s']) { $mark = [string]$o.s }
        if (($mark -eq 'A' -or $mark -eq '') -and [string]$o.o -ne '?' -and $ms -gt 0 -and $ev.Count -gt 0) {
            $best = $null
            foreach ($x in $ev) {
                if ($x.t -le ($ms + 180000) -and $x.t -ge ($ms - 1200000)) { $best = $x } else { if ($x.t -gt ($ms + 180000)) { break } }
            }
            if ($null -ne $best) {
                if ($best.cls -eq 'P') { $mark = 'P' }
                elseif ($best.cls -eq 'L') { $mark = 'L' }
                elseif ($best.cls -eq 'OK' -and $mark -eq 'A') { $mark = 'O' }
                $changed++
            }
        }
        $out.Add('{"t":' + $ms + ',"o":"' + [string]$o.o + '"' + $(if ($mark -ne '') { ',"s":"' + $mark + '"' } else { '' }) + '}')
    }
    if ($changed -gt 0) {
        try {
            $tmp = $histFile + '.tmp'
            [System.IO.File]::WriteAllLines($tmp, $out.ToArray(), [System.Text.UTF8Encoding]::new($false))
            Move-Item -LiteralPath $tmp -Destination $histFile -Force
        } catch { }
    }
    # 用迁移后的历史重建这些天的每日统计（保证 P/L 口径正确）
    if ($changed -gt 0) {
        try {
            $dailyFile = Join-Path $script:P.StateDir 'daily.jsonl'
            $dayMap = @{}
            if (Test-Path -LiteralPath $dailyFile) {
                foreach ($dl in [System.IO.File]::ReadAllLines($dailyFile, [System.Text.Encoding]::UTF8)) {
                    $dtxt = $dl.Trim()
                    if ($dtxt -eq '') { continue }
                    try { $do = $dtxt | ConvertFrom-Json } catch { continue }
                    $dd = [string]$do.d
                    if ($dd -eq '') { continue }
                    $dayMap[$dd] = $do
                }
            }
            $calc = @{}
            foreach ($line in $out) {
                $txt = $line.Trim()
                if ($txt -eq '') { continue }
                try { $o = $txt | ConvertFrom-Json } catch { continue }
                $ms = [long]0
                try { $ms = [long]$o.t } catch { }
                if ($ms -le 0) { continue }
                $dd = [DateTimeOffset]::FromUnixTimeMilliseconds($ms).LocalDateTime.ToString('yyyy-MM-dd')
                if (-not $calc.ContainsKey($dd)) { $calc[$dd] = [pscustomobject]@{ d = $dd; n = 0; u = 0; h = 0; a = 0; x = 0 } }
                $e = $calc[$dd]
                $mark = [string]$o.s
                $e.n = $e.n + 1
                if ([string]$o.o -eq 'U' -and $mark -ne 'P') { $e.u = $e.u + 1 }
                if ([string]$o.o -eq 'D') { $e.h = $e.h + 1 }
                if ($mark -eq 'P') { $e.a = $e.a + 1 }
                elseif ($mark -eq 'L' -or $mark -eq 'A') { $e.x = $e.x + 1 }
            }
            foreach ($dd in $calc.Keys) { $dayMap[$dd] = $calc[$dd] }
            $outLines = @($dayMap.Values | Sort-Object d | ForEach-Object { $_ | ConvertTo-Json -Compress })
            [System.IO.File]::WriteAllLines($dailyFile, $outLines, [System.Text.UTF8Encoding]::new($false))
        } catch { }
    }
    try { [System.IO.File]::WriteAllText($flag, (Get-Date).ToString('o'), [System.Text.UTF8Encoding]::new($false)) } catch { }
}
function Initialize-MonitorHistory {
    param($State)
    if (Test-Path -LiteralPath $script:P.History) { return }
    $lines = New-Object System.Collections.Generic.List[string]
    foreach ($h in @($State.history)) {
        $dt = ConvertTo-DateTimeSafe $h.t
        if ($null -eq $dt) { continue }
        $ms = [DateTimeOffset]::new($dt).ToUnixTimeMilliseconds()
        $lines.Add('{"t":' + $ms + ',"o":"' + [string]$h.o + '"}')
    }
    if ($lines.Count -gt 0) {
        try {
            [System.IO.File]::WriteAllLines($script:P.History, $lines.ToArray(), [System.Text.UTF8Encoding]::new($false))
        } catch { }
    }
}

function Read-MonitorHistory {
    param([int]$Hours = 24)
    $objects = New-Object System.Collections.Generic.List[object]
    if (-not (Test-Path -LiteralPath $script:P.History)) { return $objects.ToArray() }
    $lines = @()
    try { $lines = [System.IO.File]::ReadAllLines($script:P.History, [System.Text.Encoding]::UTF8) } catch { return $objects.ToArray() }
    $cutMs = [DateTimeOffset]::UtcNow.AddHours(-$Hours).ToUnixTimeMilliseconds()
    $kept = New-Object System.Collections.Generic.List[string]
    foreach ($line in $lines) {
        $text = $line.Trim()
        if ($text -eq '') { continue }
        try { $o = $text | ConvertFrom-Json } catch { continue }
        $ms = [long]0
        try { $ms = [long]$o.t } catch { $ms = 0 }
        if ($ms -le 0) {
            $dt = ConvertTo-DateTimeSafe $o.t
            if ($null -ne $dt) { $ms = [DateTimeOffset]::new($dt).ToUnixTimeMilliseconds() }
        }
        if ($ms -le 0 -or $ms -lt $cutMs) { continue }
        $kept.Add($text)
        $sMark = ''
        if ($null -ne $o.PSObject.Properties['s']) { $sMark = [string]$o.s }
        $objects.Add([pscustomobject]@{ t = $ms; o = [string]$o.o; s = $sMark })
    }
    # 只保留 24 小时内的记录，顺手把文件压缩一下
    if ($kept.Count -ne $lines.Count) {
        try {
            $tmp = $script:P.History + '.tmp'
            [System.IO.File]::WriteAllLines($tmp, $kept.ToArray(), [System.Text.UTF8Encoding]::new($false))
            Move-Item -LiteralPath $tmp -Destination $script:P.History -Force
        } catch { }
    }
    return $objects.ToArray()
}

# ------------------------------------------------------------------
# 完整事件记录（events.jsonl，从搭建第一天开始一直保留）
# ------------------------------------------------------------------
$script:EventKinds = @(
    'STARTUP', 'TARGET_DOWN', 'TARGET_UP', 'NOTIFY', 'FLAP',
    'SESSION_CHECK', 'SESSION_OK', 'SESSION_NOAUTH', 'SESSION_ERROR', 'SESSION_EXPIRED', 'SESSION_NOSESSION',
    'LOCAL_NET', 'ERROR'
)

function Initialize-MonitorEvents {
    if (Test-Path -LiteralPath $script:P.Events) { return }
    $lines = New-Object System.Collections.Generic.List[string]
    $files = @()
    try { $files = @(Get-ChildItem -LiteralPath $script:P.LogDir -Filter 'monitor-*.log' -File -ErrorAction SilentlyContinue | Sort-Object Name) } catch { }
    foreach ($f in $files) {
        $texts = @()
        try { $texts = [System.IO.File]::ReadAllLines($f.FullName, [System.Text.Encoding]::UTF8) } catch { continue }
        foreach ($line in $texts) {
            $m = [regex]::Match($line, '^\[(?<t>[^\]]+)\] \[(?<k>[^\]]+)\] (?<msg>.*)$')
            if (-not $m.Success) { continue }
            $kind = $m.Groups['k'].Value
            if ($script:EventKinds -notcontains $kind) { continue }
            $msgText = $m.Groups['msg'].Value
            if ($msgText -match '缺少关键字|测试关键字|绝对不会出现') { continue }
            $dt = ConvertTo-DateTimeSafe $m.Groups['t'].Value
            if ($null -eq $dt) { continue }
            $ms = [DateTimeOffset]::new($dt).ToUnixTimeMilliseconds()
            $obj = [pscustomobject]@{ t = $ms; kind = $kind; text = $msgText }
            $lines.Add(($obj | ConvertTo-Json -Compress))
        }
    }
    if ($lines.Count -gt 0) {
        try {
            [System.IO.File]::WriteAllLines($script:P.Events, $lines.ToArray(), [System.Text.UTF8Encoding]::new($false))
        } catch { }
    }
}

function Read-MonitorEvents {
    param([int]$Max = 5000)
    $objects = New-Object System.Collections.Generic.List[object]
    if (-not (Test-Path -LiteralPath $script:P.Events)) { return $objects.ToArray() }
    $lines = @()
    try { $lines = [System.IO.File]::ReadAllLines($script:P.Events, [System.Text.Encoding]::UTF8) } catch { return $objects.ToArray() }
    foreach ($line in $lines) {
        $text = $line.Trim()
        if ($text -eq '') { continue }
        try { $o = $text | ConvertFrom-Json } catch { continue }
        $ms = [long]0
        try { $ms = [long]$o.t } catch { $ms = 0 }
        if ($ms -le 0) { continue }
        $kind = [string]$o.kind
        if ($script:EventKinds -notcontains $kind) { continue }
        $objects.Add([pscustomobject]@{ t = $ms; kind = $kind; text = [string]$o.text })
    }
    if ($objects.Count -gt $Max) {
        $objects = @($objects | Select-Object -Last $Max)
    }
    return $objects.ToArray()
}

# ------------------------------------------------------------------
# 磁盘占用自动清理（默认超过 1GB 时清理 Chrome 缓存 / 旧日志 / 旧事件）
# ------------------------------------------------------------------
function Get-DirSizeBytes {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return [long]0 }
    $sum = [long]0
    try {
        foreach ($f in @(Get-ChildItem -LiteralPath $Path -Recurse -File -Force -ErrorAction SilentlyContinue)) {
            $sum += [long]$f.Length
        }
    } catch { }
    return $sum
}

function Clear-MonitorBrowserCache {
    $profile = Join-Path $script:Root 'browser-profile'
    $dirs = @(
        'Default\Cache', 'Default\Code Cache', 'Default\GPUCache', 'Default\DawnCache',
        'Default\GrShaderCache', 'Default\ShaderCache', 'Default\Media Cache',
        'Default\Service Worker\CacheStorage',
        'GPUPersistentCache', 'GrShaderCache', 'ShaderCache', 'DawnCache', 'GraphiteDawnCache',
        'BrowserMetrics', 'component_crx_cache'
    )
    $removed = 0
    foreach ($d in $dirs) {
        $p = Join-Path $profile $d
        if (Test-Path -LiteralPath $p) {
            try {
                Remove-Item -LiteralPath $p -Recurse -Force -ErrorAction SilentlyContinue
                $removed++
            } catch { }
        }
    }
    Write-MonitorLog 'INFO' ('已清理 Chrome 缓存目录 ' + $removed + ' 个（不会动登录 Cookie / 本地存储）')
}

function Remove-OldMonitorLogs {
    param([int]$KeepDays = 90)
    $cut = (Get-Date).AddDays(-$KeepDays)
    try {
        foreach ($f in @(Get-ChildItem -LiteralPath $script:P.LogDir -Filter 'monitor-*.log' -File -ErrorAction SilentlyContinue)) {
            if ($f.LastWriteTime -lt $cut) {
                try { Remove-Item -LiteralPath $f.FullName -Force -ErrorAction SilentlyContinue } catch { }
            }
        }
    } catch { }
}

function Trim-MonitorEvents {
    param([int]$KeepDays = 90)
    if (-not (Test-Path -LiteralPath $script:P.Events)) { return }
    $lines = @()
    try { $lines = [System.IO.File]::ReadAllLines($script:P.Events, [System.Text.Encoding]::UTF8) } catch { return }
    if ($lines.Count -eq 0) { return }
    $cutMs = [DateTimeOffset]::UtcNow.AddDays(-$KeepDays).ToUnixTimeMilliseconds()
    $kept = New-Object System.Collections.Generic.List[string]
    foreach ($line in $lines) {
        $text = $line.Trim()
        if ($text -eq '') { continue }
        try { $o = $text | ConvertFrom-Json } catch { continue }
        $ms = [long]0
        try { $ms = [long]$o.t } catch { }
        if ($ms -le 0 -or $ms -lt $cutMs) { continue }
        $kept.Add($text)
    }
    if ($kept.Count -ne $lines.Count) {
        try {
            $tmp = $script:P.Events + '.tmp'
            [System.IO.File]::WriteAllLines($tmp, $kept.ToArray(), [System.Text.UTF8Encoding]::new($false))
            Move-Item -LiteralPath $tmp -Destination $script:P.Events -Force
        } catch { }
    }
}

function Invoke-MonitorCleanup {
    param([datetime]$Now, $State)
    $cfg = Get-CfgValue $script:Config 'cleanup' $null
    if ($null -eq $cfg -or -not [bool](Get-CfgValue $cfg 'enabled' $false)) { return }

    $stateFile = Join-Path $script:P.StateDir 'cleanup-state.json'
    $cs = $null
    if (Test-Path -LiteralPath $stateFile) {
        try { $cs = Get-Content -LiteralPath $stateFile -Raw -Encoding UTF8 | ConvertFrom-Json } catch { $cs = $null }
    }
    if ($null -eq $cs) {
        $cs = [pscustomobject]@{ lastCheck = ''; lastSize = [long]0; lastCleanup = ''; lastResult = '' }
    }
    $last = ConvertTo-DateTimeSafe $cs.lastCheck
    $intervalH = [int](Get-CfgValue $cfg 'checkIntervalHours' 6)
    if ($null -ne $last -and ($Now - $last).TotalHours -lt $intervalH) { return }

    $thresholdGB = [double](Get-CfgValue $cfg 'thresholdGB' 1)
    if ($thresholdGB -le 0) { $thresholdGB = 1 }
    $threshold = [long]($thresholdGB * 1GB)
    $size = Get-DirSizeBytes -Path $script:Root
    $resultText = '当前占用 ' + [math]::Round($size / 1MB, 1) + ' MB，未超过阈值'
    if ($size -gt $threshold) {
        $before = $size
        Clear-MonitorBrowserCache
        Remove-OldMonitorLogs -KeepDays ([int](Get-CfgValue $cfg 'keepDays' 90))
        $size = Get-DirSizeBytes -Path $script:Root
        if ($size -gt $threshold) {
            Remove-OldMonitorLogs -KeepDays ([int](Get-CfgValue $cfg 'minKeepDays' 7))
            $size = Get-DirSizeBytes -Path $script:Root
        }
        $resultText = '已自动清理：' + [math]::Round($before / 1MB, 1) + ' MB → ' + [math]::Round($size / 1MB, 1) + ' MB'
        # 清理报告只写技术日志和 cleanup-state.json，不放进看板事件（看板只显示监测状态）
        Write-MonitorLog 'INFO' $resultText
    } else {
        Write-MonitorLog 'INFO' ('磁盘检查：' + [math]::Round($size / 1MB, 1) + ' MB（阈值 ' + [math]::Round($threshold / 1MB, 1) + ' MB）')
    }
    $cs.lastCheck = $Now.ToString('o')
    $cs.lastSize = [long]$size
    $cs.lastResult = $resultText
    if ($resultText -like '已自动清理*') { $cs.lastCleanup = $Now.ToString('o') }
    try { $cs | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $stateFile -Encoding UTF8 } catch { }
}

function ConvertTo-JsString {
    param([string]$Text)
    if ($null -eq $Text) { return '""' }
    $s = $Text.Replace('\', '\\').Replace('"', '\"').Replace("`r", '\r').Replace("`n", '\n').Replace("`t", '\t')
    return '"' + $s + '"'
}

# 生成“完整历史”数据文件（events-history.js），看板点按钮时才加载，不影响日常刷新
function Write-EventHistoryBundle {
    param([datetime]$Now)
    if (-not (Test-Path -LiteralPath $script:P.Events)) { return }
    $stateFile = Join-Path $script:P.StateDir 'event-history-state.json'
    $hs = $null
    if (Test-Path -LiteralPath $stateFile) {
        try { $hs = Get-Content -LiteralPath $stateFile -Raw -Encoding UTF8 | ConvertFrom-Json } catch { $hs = $null }
    }
    $written = 0
    $lastWrite = $null
    if ($null -ne $hs) {
        try { $written = [int]$hs.written } catch { $written = 0 }
        $lastWrite = ConvertTo-DateTimeSafe $hs.lastWrite
    }
    if ($null -ne $lastWrite -and ($Now - $lastWrite).TotalMinutes -lt 5 -and (Test-Path -LiteralPath $script:P.EventBundle)) { return }

    $lines = @()
    try { $lines = @([System.IO.File]::ReadAllLines($script:P.Events, [System.Text.Encoding]::UTF8) | Where-Object { $_.Trim() -ne '' }) } catch { return }
    $total = $lines.Count
    if ($total -eq 0) { return }
    $rebuild = $false
    if (-not (Test-Path -LiteralPath $script:P.EventBundle)) { $rebuild = $true }
    elseif ($written -gt $total) { $rebuild = $true }
    elseif ($written -eq 0) { $rebuild = $true }
    if ($written -ge $total -and -not $rebuild) {
        try {
            $hs = [pscustomobject]@{ written = $total; lastWrite = $Now.ToString('o') }
            $hs | ConvertTo-Json | Set-Content -LiteralPath $stateFile -Encoding UTF8
        } catch { }
        return
    }

    $sb = New-Object System.Text.StringBuilder
    if ($rebuild) { [void]$sb.AppendLine('window.__ALL_EVENTS__ = window.__ALL_EVENTS__ || [];') }
    $startIdx = $written
    if ($rebuild) { $startIdx = 0 }
    $batch = New-Object System.Collections.Generic.List[string]
    for ($i = $startIdx; $i -lt $total; $i++) {
        $o = $null
        try { $o = $lines[$i] | ConvertFrom-Json } catch { continue }
        if ($script:EventKinds -notcontains [string]$o.kind) { continue }
        $ms = [long]0
        try { $ms = [long]$o.t } catch { continue }
        if ($ms -le 0) { continue }
        $iso = [DateTimeOffset]::FromUnixTimeMilliseconds($ms).ToString('o')
        $item = '[' + (ConvertTo-JsString $iso) + ',' + (ConvertTo-JsString ([string]$o.kind)) + ',' + (ConvertTo-JsString ([string]$o.text)) + ']'
        $batch.Add($item)
        if ($batch.Count -ge 200) {
            [void]$sb.AppendLine('window.__ALL_EVENTS__.push(' + ($batch -join ',') + ');')
            $batch.Clear()
        }
    }
    if ($batch.Count -gt 0) { [void]$sb.AppendLine('window.__ALL_EVENTS__.push(' + ($batch -join ',') + ');') }
    if ($sb.Length -eq 0) { return }
    $enc = [System.Text.UTF8Encoding]::new($false)
    try {
        if ($rebuild) { [System.IO.File]::WriteAllText($script:P.EventBundle, $sb.ToString(), $enc) }
        else { [System.IO.File]::AppendAllText($script:P.EventBundle, $sb.ToString(), $enc) }
    } catch { return }
    try {
        $hs = [pscustomobject]@{ written = $total; lastWrite = $Now.ToString('o') }
        $hs | ConvertTo-Json | Set-Content -LiteralPath $stateFile -Encoding UTF8
    } catch { }
}

# ------------------------------------------------------------------
# 每日统计（月度可用性用；每天一行，永久保留）
# ------------------------------------------------------------------
function Update-DailyStats {
    param([datetime]$Now, [string]$HttpMark, [string]$SessionMark)
    $file = Join-Path $script:P.StateDir 'daily.jsonl'
    $map = @{}
    $hadFile = Test-Path -LiteralPath $file
    if ($hadFile) {
        try {
            foreach ($line in [System.IO.File]::ReadAllLines($file, [System.Text.Encoding]::UTF8)) {
                $text = $line.Trim()
                if ($text -eq '') { continue }
                try { $o = $text | ConvertFrom-Json } catch { continue }
                $d = [string]$o.d
                if ($d -eq '') { continue }
                $a = [int]$o.a
                $x = 0
                if ($null -ne $o.PSObject.Properties['x']) { $x = [int]$o.x }
                else { $x = $a; $a = 0 }   # 兼容旧数据：旧版 a 混入了本机会话失效，迁移到 x
                $map[$d] = [pscustomobject]@{ d = $d; n = [int]$o.n; u = [int]$o.u; h = [int]$o.h; a = $a; x = $x }
            }
        } catch { }
    }
    $backfilled = $false
    if (-not $hadFile) {
        # 第一次启用：用现有历史回填最近 24 小时
        foreach ($r in @(Read-MonitorHistory -Hours 24)) {
            $dt = [DateTimeOffset]::FromUnixTimeMilliseconds([long]$r.t).LocalDateTime
            $d = $dt.ToString('yyyy-MM-dd')
            if (-not $map.ContainsKey($d)) { $map[$d] = [pscustomobject]@{ d = $d; n = 0; u = 0; h = 0; a = 0; x = 0 } }
            $e = $map[$d]
            $sMark = [string]$r.s
            $e.n = $e.n + 1
            if ([string]$r.o -eq 'U' -and $sMark -ne 'P') { $e.u = $e.u + 1 }
            if ([string]$r.o -eq 'D') { $e.h = $e.h + 1 }
            if ($sMark -eq 'P') { $e.a = $e.a + 1 }
            elseif ($sMark -eq 'L' -or $sMark -eq 'A') { $e.x = $e.x + 1 }
        }
        $backfilled = $true
    }
    if (-not $backfilled) {
        $today = $Now.ToString('yyyy-MM-dd')
        if (-not $map.ContainsKey($today)) { $map[$today] = [pscustomobject]@{ d = $today; n = 0; u = 0; h = 0; a = 0; x = 0 } }
        $e = $map[$today]
        $e.n = $e.n + 1
        if ($HttpMark -eq 'U' -and $SessionMark -ne 'P') { $e.u = $e.u + 1 }
        if ($HttpMark -eq 'D') { $e.h = $e.h + 1 }
        if ($SessionMark -eq 'P') { $e.a = $e.a + 1 }
        elseif ($SessionMark -eq 'L') { $e.x = $e.x + 1 }
    }
    try {
        $out = @($map.Values | Sort-Object d | ForEach-Object { $_ | ConvertTo-Json -Compress })
        [System.IO.File]::WriteAllLines($file, $out, [System.Text.UTF8Encoding]::new($false))
    } catch { }
}

# ------------------------------------------------------------------
# HTTP 探测
# ------------------------------------------------------------------
function Invoke-WebProbe {
    param(
        [string]$Url,
        [int]$TimeoutSec = 15,
        [string]$UserAgent = ''
    )
    $result = [pscustomobject]@{
        Url         = $Url
        StatusCode  = 0
        ElapsedMs   = 0
        Body        = ''
        Error       = ''
        ContentType = ''
    }
    $handler = $null
    $client = $null
    $response = $null
    try {
        if ($PSVersionTable.PSVersion.Major -lt 6) {
            try {
                [System.Net.ServicePointManager]::SecurityProtocol =
                    [System.Net.SecurityProtocolType]::Tls12 -bor [System.Net.SecurityProtocolType]::Tls11
            } catch { }
        }
        $handler = [System.Net.Http.HttpClientHandler]::new()
        $handler.AllowAutoRedirect = $false
        $handler.UseCookies = $false
        $client = [System.Net.Http.HttpClient]::new($handler)
        $client.Timeout = [TimeSpan]::FromSeconds($TimeoutSec)
        $request = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::Get, $Url)
        if (-not [string]::IsNullOrWhiteSpace($UserAgent)) {
            [void]$request.Headers.UserAgent.TryParseAdd($UserAgent)
        }
        [void]$request.Headers.Accept.TryParseAdd('text/html,application/xhtml+xml,application/xml;q=0.9,image/webp,*/*;q=0.8')
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $response = $client.SendAsync($request).GetAwaiter().GetResult()
        $sw.Stop()
        $result.StatusCode = [int]$response.StatusCode
        $result.ElapsedMs = [int]$sw.ElapsedMilliseconds
        if ($null -ne $response.Content.Headers.ContentType) {
            $result.ContentType = [string]$response.Content.Headers.ContentType
        }
        $result.Body = $response.Content.ReadAsStringAsync().GetAwaiter().GetResult()
    } catch {
        $base = $_.Exception.GetBaseException()
        $result.Error = $base.Message
        if ($base -is [System.Threading.Tasks.TaskCanceledException]) {
            $result.Error = '请求超时（超过 ' + $TimeoutSec + ' 秒）'
        } elseif ($result.Error -match 'canceled|cancelled|已取消') {
            $result.Error = '请求超时（超过 ' + $TimeoutSec + ' 秒）'
        } elseif ($result.Error -match 'thread exit|I/O operation|I/O 操作|已中止') {
            $result.Error = '连接被中断（服务器或网络提前断开连接）'
        } elseif ($result.Error -match 'unexpected EOF|0 bytes from the transport stream') {
            $result.Error = '连接被断开（服务器没有返回数据）'
        }
    } finally {
        if ($null -ne $response) { $response.Dispose() }
        if ($null -ne $client) { $client.Dispose() }
        if ($null -ne $handler) { $handler.Dispose() }
    }
    return $result
}

function Add-UrlCacheBuster {
    param([string]$Url, $Target)
    if (-not [bool](Get-CfgValue $Target 'cacheBust' $false)) { return $Url }
    $ts = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
    if ($Url.Contains('?')) { return $Url + '&_t=' + $ts }
    return $Url + '?_t=' + $ts
}

function Test-ProbeTarget {
    param($Probe, $Target)
    $mode = [string](Get-CfgValue $Target 'mode' 'status')
    $code = [int]$Probe.StatusCode
    $body = [string]$Probe.Body
    if ($null -eq $body) { $body = '' }
    $pass = $false
    $reason = ''
    if ($code -eq 0) {
        $reason = '连不上：' + $Probe.Error
    } elseif ($mode -eq 'not5xx') {
        if ($code -ge 100 -and $code -lt 500) { $pass = $true }
        else { $reason = 'HTTP ' + $code + (Get-HttpReason $code) }
    } else {
        $codes = @(Get-CfgValue $Target 'status' @(200))
        if ($codes -notcontains $code) {
            $reason = 'HTTP ' + $code + (Get-HttpReason $code)
        } elseif ($mode -eq 'keyword') {
            $kw = [string](Get-CfgValue $Target 'keyword' '')
            $minBytes = [int](Get-CfgValue $Target 'minBytes' 0)
            if ($kw -ne '' -and $body.IndexOf($kw) -lt 0) {
                $reason = '页面内容不正确（缺少关键字）'
            } elseif ($body.Length -lt $minBytes) {
                $reason = '页面内容过短（' + $body.Length + ' 字节，疑似错误页）'
            } else {
                $pass = $true
            }
        } else {
            $pass = $true
        }
    }
    return [pscustomobject]@{
        Pass       = $pass
        Code       = $code
        ElapsedMs  = [int]$Probe.ElapsedMs
        Reason     = $reason
        BodyLength = $body.Length
    }
}

# ------------------------------------------------------------------
# 状态机
# ------------------------------------------------------------------
function Update-TargetState {
    param($State, $Target, $Eval)
    $id = [string]$Target.id
    $now = Get-Date
    $ts = $State.targets[$id]
    if ($null -eq $ts) {
        $ts = [pscustomobject]@{
            state = 'UNKNOWN'; fails = 0; ok = 0; code = 0; ms = 0
            reason = ''; lastCheck = ''; lastOk = ''
        }
        $State.targets[$id] = $ts
    }
    $ts.code = [int]$Eval.Code
    $ts.ms = [int]$Eval.ElapsedMs
    $ts.reason = [string]$Eval.Reason
    $ts.lastCheck = $now.ToString('o')

    if ($Eval.Pass) {
        $ts.ok = [int]$ts.ok + 1
        $ts.fails = 0
        $ts.lastOk = $now.ToString('o')
        if ([string]$ts.state -ne 'UP') {
            $recoveryThreshold = [int](Get-CfgValue $script:Config 'recoveryThreshold' 2)
            if ([string]$ts.state -eq 'DOWN' -and [int]$ts.ok -lt $recoveryThreshold) {
                # 恢复中：等连续成功次数达标
            } else {
                $old = [string]$ts.state
                $ts.state = 'UP'
                if ($old -eq 'DOWN') {
                    Add-MonitorEvent $State 'TARGET_UP' ('{0} 恢复正常（HTTP {1}）' -f $Target.name, $Eval.Code)
                }
            }
        }
    } else {
        $ts.fails = [int]$ts.fails + 1
        $ts.ok = 0
        if ([int]$ts.fails -eq 1) {
            Write-MonitorLog 'WARN' ('监测点首次失败：' + $Target.name + '（HTTP ' + $Eval.Code + ': ' + $Eval.Reason + '）')
        }
        if ([string]$ts.state -ne 'DOWN') {
            $failureThreshold = [int](Get-CfgValue $script:Config 'failureThreshold' 2)
            if ([int]$ts.fails -ge $failureThreshold) {
                $ts.state = 'DOWN'
                Add-MonitorEvent $State 'TARGET_DOWN' ('{0} 异常：{1}（连续 {2} 次失败）' -f $Target.name, $Eval.Reason, $ts.fails)
            }
        }
    }
}

function Get-OverallState {
    param($State, $Targets)
    $anyDown = $false
    $anyUnknown = $false
    foreach ($t in $Targets) {
        if ((Get-CfgValue $t 'group' '') -eq 'network') { continue }
        if ((Get-CfgValue $t 'critical' $true) -eq $false) { continue }
        $ts = $State.targets[[string]$t.id]
        if ($null -eq $ts) { $anyUnknown = $true; continue }
        $s = [string]$ts.state
        if ($s -eq 'DOWN') { $anyDown = $true }
        elseif ($s -ne 'UP') { $anyUnknown = $true }
    }
    if ($anyDown) { return 'DOWN' }
    if ($anyUnknown) { return 'UNKNOWN' }
    return 'UP'
}

function Get-RelevantFailing {
    param($State)
    $list = @()
    foreach ($t in @($script:Config.targets)) {
        if ((Get-CfgValue $t 'group' '') -eq 'network') { continue }
        $ts = $State.targets[[string]$t.id]
        if ($null -ne $ts -and [string]$ts.state -eq 'DOWN') { $list += $t }
    }
    return $list
}

function Test-AnyJitter {
    param($State)
    foreach ($t in @($script:Config.targets)) {
        if ((Get-CfgValue $t 'group' '') -eq 'network') { continue }
        $ts = $State.targets[[string]$t.id]
        if ($null -ne $ts -and [string]$ts.state -eq 'UP' -and [int]$ts.fails -gt 0) { return $true }
    }
    return $false
}

# ------------------------------------------------------------------
# 通知决策
# ------------------------------------------------------------------
function Get-NotifyDecision {
    param($State, [string]$Overall, [datetime]$Now)
    $prevNotified = [string]$State.lastNotifiedStatus
    if ($Overall -eq 'UP' -and $prevNotified -ne 'DOWN') { return $null }
    if ($Overall -eq $prevNotified) { return $null }
    if ($Overall -ne 'UP' -and $Overall -ne 'DOWN') { return $null }

    if ($State.suppressUntil) {
        try {
            $suppressUntil = ConvertTo-DateTimeSafe $State.suppressUntil
            if ($null -ne $suppressUntil -and $Now -lt $suppressUntil) { return $null }
        } catch { }
    }

    $flapCfg = Get-CfgValue $script:Config 'flap' $null
    $windowMinutes = [int](Get-CfgValue $flapCfg 'windowMinutes' 30)
    $maxTransitions = [int](Get-CfgValue $flapCfg 'maxTransitions' 4)
    $suppressMinutes = [int](Get-CfgValue $flapCfg 'suppressMinutes' 15)

    $from = $Now.AddMinutes(-$windowMinutes)
    $recent = @($State.transitions | Where-Object {
        $dt = ConvertTo-DateTimeSafe $_.t
        if ($null -eq $dt) { return $false }
        return ($dt -ge $from)
    })
    if ($recent.Count -ge $maxTransitions) {
        $flapRecent = $false
        if ($State.flapNotifiedAt) {
            try {
                $lastFlap = ConvertTo-DateTimeSafe $State.flapNotifiedAt
                if ($null -ne $lastFlap -and ($Now - $lastFlap).TotalMinutes -lt $windowMinutes) { $flapRecent = $true }
            } catch { }
        }
        if (-not $flapRecent) {
            $State.flapNotifiedAt = $Now.ToString('o')
            $State.suppressUntil = $Now.AddMinutes($suppressMinutes).ToString('o')
            return 'FLAP'
        }
        return $null
    }

    if ($Overall -eq 'DOWN') { return 'DOWN' }
    if ($Overall -eq 'UP') { return 'RECOVERY' }
    return $null
}

function Get-NotifyTitle {
    param([string]$Kind, [string]$Overall, $State)
    if ($Kind -eq 'RECOVERY') { return '【综评平台】已恢复正常' }
    if ($Kind -eq 'FLAP') { return '【综评平台】服务反复抖动' }
    if ($Kind -eq 'STARTUP') {
        if ($Overall -eq 'UP') { return '【综评监测】已启动，当前正常' }
        return '【综评监测】已启动，当前异常'
    }
    $portalDown = $false
    $loginDown = $false
    $authDown = $false
    $appDown = $false
    foreach ($t in (Get-RelevantFailing -State $State)) {
        $g = [string](Get-CfgValue $t 'group' '')
        if ($g -eq 'portal') { $portalDown = $true }
        if ($g -eq 'login') { $loginDown = $true }
        if ($g -eq 'auth') { $authDown = $true }
        if ($g -eq 'app') { $appDown = $true }
    }
    if ($portalDown -and $loginDown) { return '【综评平台】官网和登录入口故障' }
    if ($appDown -and -not $portalDown -and -not $loginDown -and -not $authDown) { return '【综评平台】综评应用打不开' }
    if ($authDown -and -not $portalDown -and -not $loginDown -and -not $appDown) { return '【综评平台】认证授权服务异常' }
    if ($portalDown) { return '【综评平台】官网打不开了' }
    if ($loginDown) { return '【综评平台】登录入口故障' }
    if ($appDown) { return '【综评平台】综评应用访问异常' }
    if ($authDown) { return '【综评平台】认证授权服务异常' }
    return '【综评平台】服务异常'
}

function Get-CopyText {
    param($State, [string]$Overall, [datetime]$Now, [switch]$IgnoreSession)
    $tsText = $Now.ToString('M月d日 HH:mm')
    if (-not $IgnoreSession) {
        $sessionInfo = Get-SessionDisplay
        if ($Overall -eq 'UP' -and [bool]$sessionInfo.bad) {
            return ('【平台状态通知】山西省教育公共服务平台网站正常，但登录后访问“高中综评入口”异常，暂时无法填报。请各班同学先不要反复尝试，等恢复后我会第一时间通知。— 校宣传部技术组 {0}' -f $tsText)
        }
    }
    $failing = @(Get-RelevantFailing -State $State)
    if ($Overall -eq 'DOWN') {
        $hasLogin = $false
        $hasPortal = $false
        $hasAuth = $false
        $hasApp = $false
        foreach ($t in $failing) {
            $g = [string](Get-CfgValue $t 'group' '')
            if ($g -eq 'login') { $hasLogin = $true }
            if ($g -eq 'portal') { $hasPortal = $true }
            if ($g -eq 'auth') { $hasAuth = $true }
            if ($g -eq 'app') { $hasApp = $true }
        }
        $what = '网站'
        if ($hasApp -and -not $hasPortal -and -not $hasLogin -and -not $hasAuth) { $what = '综评应用' }
        elseif ($hasAuth -and -not $hasLogin -and -not $hasPortal) { $what = '认证授权服务' }
        elseif (($hasLogin -or $hasAuth) -and -not $hasPortal) { $what = '登录入口' }
        elseif ($hasPortal) { $what = '网站和登录入口' }
        $detail = ''
        if ($failing.Count -gt 0) {
            $detail = '（' + (($failing | ForEach-Object { $_.name }) -join '、') + '）'
        }
        if ($hasAuth) {
            return ('【平台状态通知】山西省教育公共服务平台{0}当前异常{1}，可能会出现“登录后提示账号未被授权”的情况，请大家先暂缓登录填报，等恢复后我会第一时间通知。— 校宣传部技术组 {2}' -f $what, $detail, $tsText)
        }
        if ($hasApp) {
            return ('【平台状态通知】山西省教育公共服务平台{0}当前异常{1}，点击“高中综评专用入口”可能会打不开，请大家先暂缓登录填报，等恢复后我会第一时间通知。— 校宣传部技术组 {2}' -f $what, $detail, $tsText)
        }
        return ('【平台状态通知】山西省教育公共服务平台{0}当前异常{1}，暂时无法登录填报。请各班同学先不要反复刷新，等恢复后我会第一时间通知。— 校宣传部技术组 {2}' -f $what, $detail, $tsText)
    } elseif ($Overall -eq 'UP') {
        return ('【平台状态通知】山西省教育公共服务平台已恢复正常，可以登录填报了（监测时间 {0}）。— 校宣传部技术组' -f $tsText)
    }
    return ('【平台状态通知】山西省教育公共服务平台正在检测中，请稍候（{0}）。' -f $tsText)
}

function New-NotifyBody {
    param([string]$Kind, [string]$Overall, $State, [datetime]$Now)
    $lines = New-Object System.Collections.Generic.List[string]

    $statusIcon = '⏳'
    if ($Overall -eq 'UP') { $statusIcon = '✅' }
    elseif ($Overall -eq 'DOWN') { $statusIcon = '❌' }

    $lines.Add('**监测时间**：' + (Format-Dt $Now))
    $lines.Add('')
    $lines.Add('**整体状态**：' + $statusIcon + ' ' + (Get-StatusLabel $Overall) + $(if (Test-AnyJitter -State $State) { '（抖动中）' } else { '' }))
    $since = ConvertTo-DateTimeSafe $State.overallSince
    if ($null -ne $since) {
        $lines.Add('**本轮状态开始**：' + (Format-DtShort $since) + '（已持续 ' + (Get-DurationText -From $since -To $Now) + '）')
    }
    $lastOkTime = ConvertTo-DateTimeSafe $State.lastSuccess
    if ($null -ne $lastOkTime) {
        $lines.Add('**最近一次正常**：' + (Format-DtShort $lastOkTime))
    }
    $lines.Add('')
    $lines.Add('**各监测点**')
    foreach ($t in @($script:Config.targets)) {
        if ((Get-CfgValue $t 'group' '') -eq 'network') {
            $ts = $State.targets[[string]$t.id]
            if ($null -ne $ts) {
                $icon = '✅'
                if ([string]$ts.state -eq 'DOWN') { $icon = '❌' }
                $lines.Add('- ' + $icon + ' ' + $t.name + '：HTTP ' + $ts.code)
            }
            continue
        }
        $ts = $State.targets[[string]$t.id]
        if ($null -eq $ts) { continue }
        $s = [string]$ts.state
        if ($s -eq 'UP') {
            $lines.Add('- ✅ ' + $t.name + '：正常（HTTP ' + $ts.code + '，' + $ts.ms + 'ms）')
        } elseif ($s -eq 'DOWN') {
            $lines.Add('- ❌ ' + $t.name + '：' + $ts.reason + '（连续 ' + $ts.fails + ' 次失败）')
        } else {
            $lines.Add('- ⏳ ' + $t.name + '：检测中（HTTP ' + $ts.code + '）')
        }
    }
    $lines.Add('')
    if ($Kind -eq 'DOWN' -or $Kind -eq 'FLAP') {
        $lines.Add('**建议**：先通知各班暂缓登录、避免反复刷新；恢复后会自动再发通知。')
        $lines.Add('')
    }
    return ($lines -join "`n")
}

function New-NotifyShort {
    param([string]$Kind, [string]$Overall, $State, [datetime]$Now)
    $failing = @(Get-RelevantFailing -State $State)
    if ($failing.Count -gt 0) {
        $text = '异常：' + (($failing | ForEach-Object { $_.name + '（HTTP ' + $_.code + '）' }) -join '；')
        return $text
    }
    if ($Overall -eq 'UP') { return '所有监测点正常，平台可用' }
    return '正在检测中…'
}

# ------------------------------------------------------------------
# 通知发送
# ------------------------------------------------------------------
function Send-ServerChan {
    param([string]$Key, [string]$Title, [string]$Body)
    $channel = 'Server酱'
    $keyText = $Key.Trim()
    $uri = 'https://sctapi.ftqq.com/' + $keyText + '.send'
    if ($keyText -match '^sctp(\d+)t') {
        $uri = 'https://' + $Matches[1] + '.push.ft07.com/send/' + $keyText + '.send'
    }
    $client = $null
    $content = $null
    try {
        $pairs = @(
            ('title=' + [System.Uri]::EscapeDataString($Title)),
            ('desp=' + [System.Uri]::EscapeDataString($Body))
        )
        $content = [System.Net.Http.StringContent]::new(($pairs -join '&'), [System.Text.Encoding]::UTF8, 'application/x-www-form-urlencoded')
        $client = [System.Net.Http.HttpClient]::new()
        $client.Timeout = [TimeSpan]::FromSeconds(25)
        $resp = $client.PostAsync($uri, $content).GetAwaiter().GetResult()
        $body = $resp.Content.ReadAsStringAsync().GetAwaiter().GetResult()
        $code = [int]$resp.StatusCode
        $resp.Dispose()
        if ($code -ne 200) {
            $detail = ''
            try {
                $errJson = $body | ConvertFrom-Json
                $detail = [string](Get-CfgValue $errJson 'message' '')
            } catch { }
            $msg = 'HTTP ' + $code
            if (-not [string]::IsNullOrWhiteSpace($detail)) { $msg = $msg + '：' + $detail }
            return [pscustomobject]@{ Channel = $channel; Ok = $false; Message = $msg }
        }
        $json = $null
        try { $json = $body | ConvertFrom-Json } catch { }
        if ($null -ne $json) {
            $apiCode = Get-CfgValue $json 'code' $null
            if ($null -ne $apiCode) {
                if ([int]$apiCode -eq 0) {
                    return [pscustomobject]@{ Channel = $channel; Ok = $true; Message = 'ok' }
                }
                return [pscustomobject]@{ Channel = $channel; Ok = $false; Message = ([string](Get-CfgValue $json 'message' 'code=' + $apiCode)) }
            }
        }
        return [pscustomobject]@{ Channel = $channel; Ok = $true; Message = 'ok' }
    } catch {
        return [pscustomobject]@{ Channel = $channel; Ok = $false; Message = $_.Exception.GetBaseException().Message }
    } finally {
        if ($null -ne $client) { $client.Dispose() }
    }
}

function Send-PushPlus {
    param([string]$Token, [string]$Title, [string]$Body)
    $channel = 'PushPlus'
    $client = $null
    try {
        $payload = @{
            token    = $Token
            title    = $Title
            content  = $Body
            template = 'markdown'
        } | ConvertTo-Json -Compress
        $content = [System.Net.Http.StringContent]::new($payload, [System.Text.Encoding]::UTF8, 'application/json')
        $client = [System.Net.Http.HttpClient]::new()
        $client.Timeout = [TimeSpan]::FromSeconds(25)
        $resp = $client.PostAsync('https://www.pushplus.plus/send', $content).GetAwaiter().GetResult()
        $body = $resp.Content.ReadAsStringAsync().GetAwaiter().GetResult()
        $code = [int]$resp.StatusCode
        $resp.Dispose()
        if ($code -ne 200) {
            return [pscustomobject]@{ Channel = $channel; Ok = $false; Message = ('HTTP ' + $code) }
        }
        $json = $null
        try { $json = $body | ConvertFrom-Json } catch { }
        if ($null -ne $json) {
            $apiCode = Get-CfgValue $json 'code' $null
            if ($null -ne $apiCode) {
                if ([int]$apiCode -eq 200) {
                    return [pscustomobject]@{ Channel = $channel; Ok = $true; Message = 'ok' }
                }
                return [pscustomobject]@{ Channel = $channel; Ok = $false; Message = ([string](Get-CfgValue $json 'msg' ('code=' + $apiCode))) }
            }
        }
        return [pscustomobject]@{ Channel = $channel; Ok = $true; Message = 'ok' }
    } catch {
        return [pscustomobject]@{ Channel = $channel; Ok = $false; Message = $_.Exception.GetBaseException().Message }
    } finally {
        if ($null -ne $client) { $client.Dispose() }
    }
}

# ---- 轻量 SMTP 客户端（不依赖 System.Net.Mail，规避 .NET 新版兼容问题） ----
function Read-SmtpLine {
    param($Stream)
    $bytes = New-Object System.Collections.Generic.List[byte]
    while ($true) {
        $b = $Stream.ReadByte()
        if ($b -lt 0) { throw 'SMTP 服务器断开连接' }
        if ($b -eq 10) { break }
        if ($b -ne 13) { $bytes.Add([byte]$b) }
        if ($bytes.Count -gt 4000) { throw 'SMTP 响应过长' }
    }
    return [System.Text.Encoding]::ASCII.GetString($bytes.ToArray())
}

function Read-SmtpReply {
    param($Stream)
    $lines = New-Object System.Collections.Generic.List[string]
    while ($true) {
        $line = Read-SmtpLine $Stream
        $lines.Add($line)
        if ($line.Length -ge 4 -and $line[3] -ne '-') { break }
        if ($lines.Count -gt 50) { throw 'SMTP 响应异常' }
    }
    return $lines.ToArray()
}

function Get-SmtpReplyCode {
    param($Reply)
    $arr = @($Reply)
    if ($arr.Count -lt 1) { return 0 }
    $last = [string]$arr[$arr.Count - 1]
    if ($last.Length -ge 3) { return [int]$last.Substring(0, 3) }
    return 0
}

function Write-SmtpRaw {
    param($Stream, [string]$Text)
    $bytes = [System.Text.Encoding]::ASCII.GetBytes($Text)
    $Stream.Write($bytes, 0, $bytes.Length)
    $Stream.Flush()
}

function Write-SmtpLine {
    param($Stream, [string]$Text)
    Write-SmtpRaw -Stream $Stream -Text ($Text + "`r`n")
}

function Send-SmtpMail {
    param(
        [string]$SmtpHost,
        [int]$SmtpPort,
        [bool]$UseSsl,
        [bool]$ImplicitSsl,
        [string]$User,
        [string]$Pass,
        [string]$From,
        [string]$To,
        [string]$FromName,
        [string]$Subject,
        [string]$Body
    )
    $tcp = $null
    $stream = $null
    $ssl = $null
    try {
        $tcp = [System.Net.Sockets.TcpClient]::new()
        $tcp.ReceiveTimeout = 20000
        $tcp.Connect($SmtpHost, $SmtpPort)
        $stream = $tcp.GetStream()
        $stream.ReadTimeout = 20000
        $ehloName = [System.Net.Dns]::GetHostName()

        if ($ImplicitSsl) {
            $ssl = [System.Net.Security.SslStream]::new($stream, $false)
            $ssl.ReadTimeout = 20000
            $ssl.AuthenticateAsClient($SmtpHost)
            $stream = $ssl
        }

        $reply = Read-SmtpReply $stream
        if ((Get-SmtpReplyCode $reply) -ne 220) { throw ('服务器欢迎异常：' + ($reply -join ' | ')) }

        Write-SmtpLine -Stream $stream -Text ('EHLO ' + $ehloName)
        $reply = Read-SmtpReply $stream
        if ((Get-SmtpReplyCode $reply) -ne 250) { throw ('EHLO 失败：' + ($reply -join ' | ')) }

        if (-not $ImplicitSsl -and $UseSsl) {
            Write-SmtpLine -Stream $stream -Text 'STARTTLS'
            $reply = Read-SmtpReply $stream
            if ((Get-SmtpReplyCode $reply) -ne 220) { throw ('STARTTLS 被拒绝：' + ($reply -join ' | ')) }
            $ssl = [System.Net.Security.SslStream]::new($stream, $false)
            $ssl.ReadTimeout = 20000
            $ssl.AuthenticateAsClient($SmtpHost)
            $stream = $ssl
            Write-SmtpLine -Stream $stream -Text ('EHLO ' + $ehloName)
            $reply = Read-SmtpReply $stream
            if ((Get-SmtpReplyCode $reply) -ne 250) { throw ('TLS 后 EHLO 失败：' + ($reply -join ' | ')) }
        }

        Write-SmtpLine -Stream $stream -Text 'AUTH LOGIN'
        $reply = Read-SmtpReply $stream
        if ((Get-SmtpReplyCode $reply) -ne 334) { throw ('AUTH 未就绪：' + ($reply -join ' | ')) }
        Write-SmtpLine -Stream $stream -Text ([Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($User)))
        $reply = Read-SmtpReply $stream
        if ((Get-SmtpReplyCode $reply) -ne 334) { throw ('用户名被拒绝：' + ($reply -join ' | ')) }
        Write-SmtpLine -Stream $stream -Text ([Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($Pass)))
        $reply = Read-SmtpReply $stream
        if ((Get-SmtpReplyCode $reply) -ne 235) { throw ('登录失败：' + ($reply -join ' | ')) }

        Write-SmtpLine -Stream $stream -Text ('MAIL FROM:<' + $From + '>')
        $reply = Read-SmtpReply $stream
        if ((Get-SmtpReplyCode $reply) -ne 250) { throw ('MAIL FROM 失败：' + ($reply -join ' | ')) }

        Write-SmtpLine -Stream $stream -Text ('RCPT TO:<' + $To + '>')
        $reply = Read-SmtpReply $stream
        if ((Get-SmtpReplyCode $reply) -ne 250) { throw ('RCPT TO 失败：' + ($reply -join ' | ')) }

        Write-SmtpLine -Stream $stream -Text 'DATA'
        $reply = Read-SmtpReply $stream
        if ((Get-SmtpReplyCode $reply) -ne 354) { throw ('DATA 失败：' + ($reply -join ' | ')) }

        $now = Get-Date
        $encSubject = '=?UTF-8?B?' + [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($Subject)) + '?='
        $encFromName = '=?UTF-8?B?' + [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($FromName)) + '?='
        $bodyB64 = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($Body))
        $sb = New-Object System.Text.StringBuilder
        [void]$sb.Append('From: ' + $encFromName + ' <' + $From + '>' + "`r`n")
        [void]$sb.Append('To: <' + $To + '>' + "`r`n")
        [void]$sb.Append('Subject: ' + $encSubject + "`r`n")
        [void]$sb.Append('Date: ' + $now.ToString('r') + "`r`n")
        [void]$sb.Append('MIME-Version: 1.0' + "`r`n")
        [void]$sb.Append('Content-Type: text/plain; charset=UTF-8' + "`r`n")
        [void]$sb.Append('Content-Transfer-Encoding: base64' + "`r`n")
        [void]$sb.Append("`r`n")
        for ($i = 0; $i -lt $bodyB64.Length; $i += 76) {
            $len = [Math]::Min(76, $bodyB64.Length - $i)
            [void]$sb.Append($bodyB64.Substring($i, $len) + "`r`n")
        }
        [void]$sb.Append('.' + "`r`n")
        Write-SmtpRaw -Stream $stream -Text $sb.ToString()
        $reply = Read-SmtpReply $stream
        if ((Get-SmtpReplyCode $reply) -ne 250) { throw ('邮件正文被拒绝：' + ($reply -join ' | ')) }

        Write-SmtpLine -Stream $stream -Text 'QUIT'
        try { [void](Read-SmtpReply $stream) } catch { }
    } finally {
        if ($null -ne $ssl) { try { $ssl.Dispose() } catch { } }
        if ($null -ne $stream) { try { $stream.Dispose() } catch { } }
        if ($null -ne $tcp) { try { $tcp.Close() } catch { } }
    }
}

function Send-Email {
    param([string]$Title, [string]$Body)
    $channel = '邮件'
    $cfg = Get-CfgValue $script:NotifyCfg 'email' $null
    if ($null -eq $cfg -or -not [bool](Get-CfgValue $cfg 'enabled' $false)) {
        return [pscustomobject]@{ Channel = $channel; Ok = $false; Message = '未启用' }
    }
    $smtpHost = [string](Get-CfgValue $cfg 'smtpHost' 'smtp.qq.com')
    $smtpPort = [int](Get-CfgValue $cfg 'smtpPort' 587)
    $useSsl = [bool](Get-CfgValue $cfg 'useSsl' $true)
    $implicitSsl = [bool](Get-CfgValue $cfg 'implicitSsl' $false)
    $user = [string](Get-CfgValue $cfg 'user' '')
    $pass = [string](Get-CfgValue $cfg 'password' '')
    $to = [string](Get-CfgValue $cfg 'to' '')
    $fromName = [string](Get-CfgValue $cfg 'fromName' '综评平台监测')
    if ([string]::IsNullOrWhiteSpace($to)) { $to = $user }
    if ([string]::IsNullOrWhiteSpace($user) -or [string]::IsNullOrWhiteSpace($pass) -or [string]::IsNullOrWhiteSpace($to)) {
        return [pscustomobject]@{ Channel = $channel; Ok = $false; Message = '邮箱配置不完整（user / password / to）' }
    }
    try {
        $plain = $Body.Replace('**', '').Replace('> ', '')
        Send-SmtpMail -SmtpHost $smtpHost -SmtpPort $smtpPort -UseSsl $useSsl -ImplicitSsl $implicitSsl `
            -User $user -Pass $pass -From $user -To $to -FromName $fromName -Subject $Title -Body $plain
        return [pscustomobject]@{ Channel = $channel; Ok = $true; Message = 'ok' }
    } catch {
        return [pscustomobject]@{ Channel = $channel; Ok = $false; Message = $_.Exception.Message }
    }
}

function Send-RemoteNotifications {
    param([string]$Title, [string]$Body, [switch]$ForceEmail)
    $results = @()
    $sc = Get-CfgValue $script:NotifyCfg 'serverChan' $null
    if ($null -ne $sc -and [bool](Get-CfgValue $sc 'enabled' $false)) {
        $key = [string](Get-CfgValue $sc 'sendKey' '')
        if ([string]::IsNullOrWhiteSpace($key)) {
            Write-MonitorLog 'WARN' 'Server酱 已启用但 sendKey 为空，跳过发送'
        } else {
            $r = Send-ServerChan -Key $key -Title $Title -Body $Body
            $results += $r
            if ($r.Ok) { Write-MonitorLog 'INFO' ('Server酱 发送成功：' + $Title) }
            else { Write-MonitorLog 'WARN' ('Server酱 发送失败：' + $r.Message) }
        }
    }
    $pp = Get-CfgValue $script:NotifyCfg 'pushPlus' $null
    if ($null -ne $pp -and [bool](Get-CfgValue $pp 'enabled' $false)) {
        $token = [string](Get-CfgValue $pp 'token' '')
        if ([string]::IsNullOrWhiteSpace($token)) {
            Write-MonitorLog 'WARN' 'PushPlus 已启用但 token 为空，跳过发送'
        } else {
            $r = Send-PushPlus -Token $token -Title $Title -Body $Body
            $results += $r
            if ($r.Ok) { Write-MonitorLog 'INFO' ('PushPlus 发送成功：' + $Title) }
            else { Write-MonitorLog 'WARN' ('PushPlus 发送失败：' + $r.Message) }
        }
    }

    # 邮件兜底 / 双发（微信额度用完时自动走这里）
    $em = Get-CfgValue $script:NotifyCfg 'email' $null
    if ($null -ne $em -and [bool](Get-CfgValue $em 'enabled' $false)) {
        $mode = [string](Get-CfgValue $em 'mode' 'fallback')
        $sentAny = $false
        foreach ($r in $results) { if ($r.Ok) { $sentAny = $true } }
        if ($mode -eq 'always' -or $ForceEmail -or -not $sentAny) {
            $r = Send-Email -Title $Title -Body $Body
            $results += $r
            if ($r.Ok) { Write-MonitorLog 'INFO' ('邮件 发送成功：' + $Title) }
            else { Write-MonitorLog 'WARN' ('邮件 发送失败：' + $r.Message) }
        }
    }
    return $results
}

function Show-LocalToast {
    param([string]$Title, [string]$Text, [string]$Level = 'info')
    if (-not [bool](Get-CfgValue $script:NotifyCfg 'localToast' $true)) { return }
    $balloonText = $Text
    if ($balloonText.Length -gt 500) { $balloonText = $balloonText.Substring(0, 497) + '...' }

    # 计划任务在后台隐藏运行，托盘气泡有时会被 Windows 通知设置/专注助手静默吞掉；
    # 这里优先用 WScript.Popup 弹一个自动关闭的窗口，确保本机一定能看到。
    try {
        $sh = New-Object -ComObject WScript.Shell
        $icon = 0
        if ($Level -eq 'down') { $icon = 16 }
        $null = $sh.Popup($balloonText, 20, $Title, $icon)
        Write-MonitorLog 'INFO' '本机弹窗已显示（WScript.Popup）'
    } catch {
        Write-MonitorLog 'WARN' ('本机弹窗失败：' + $_.Exception.Message)
    }
    if ([bool](Get-CfgValue $script:NotifyCfg 'sound' $true)) {
        try {
            if ($Level -eq 'down') { [System.Media.SystemSounds]::Hand.Play() }
            else { [System.Media.SystemSounds]::Asterisk.Play() }
        } catch { }
    }
}

# ------------------------------------------------------------------
# 看板 & 状态文本
# ------------------------------------------------------------------
function Get-SessionDisplay {
    $ssFile = Join-Path $script:P.StateDir 'session-state.json'
    $ss = $null
    if (Test-Path -LiteralPath $ssFile) {
        try { $ss = Get-Content -LiteralPath $ssFile -Raw -Encoding UTF8 | ConvertFrom-Json } catch { }
    }
    if ($null -eq $ss) {
        return [pscustomobject]@{ status = 'UNKNOWN'; label = '还没检查'; detail = ''; href = ''; lastCheck = ''; bad = $false }
    }
    $status = [string]$ss.status
    $label = '还没检查'
    switch ($status) {
        'OK' { $label = '正常' }
        'NOAUTH' { $label = '登录后未授权' }
        'ERROR' { $label = '登录后访问异常' }
        'BUSY' { $label = '平台繁忙' }
        'MAINTENANCE' { $label = '平台维护' }
        'EXPIRED' { $label = '登录会话失效' }
        'NOSESSION' { $label = '未配置登录会话' }
    }
    $platformBad = ($status -in @('NOAUTH', 'ERROR', 'BUSY', 'MAINTENANCE'))
    $localBad = ($status -in @('EXPIRED', 'NOSESSION'))
    $bad = ($platformBad -or $localBad)
    return [pscustomobject]@{
        status      = $status
        label       = $label
        detail      = [string]$ss.detail
        href        = [string]$ss.href
        lastCheck   = ConvertTo-IsoString $ss.lastCheck
        bad         = $bad
        platformBad = $platformBad
        localBad    = $localBad
    }
}

function Get-CombinedDisplay {
    param([string]$HttpOverall, [bool]$SessionBad, [bool]$PlatformBad, $Hist, $Events)
    # 顶部显示用：网站故障=DOWN；登录态异常（平台侧或本机侧）=DEGRADED；都正常=UP
    $combined = 'UP'
    if ($HttpOverall -eq 'DOWN') { $combined = 'DOWN' }
    elseif ($SessionBad) { $combined = 'DEGRADED' }

    # “当前状态已持续 / 最近一次完全正常”只看官方平台状态：网站 + 平台侧登录异常；
    # 本机会话失效（s=L）不算平台异常，不重置计时。
    $platformStatus = 'UP'
    if ($HttpOverall -eq 'DOWN') { $platformStatus = 'DOWN' }
    elseif ($PlatformBad) { $platformStatus = 'DEGRADED' }

    $history = @($Hist)
    $since = $null
    $lastOk = $null
    if ($history.Count -gt 0) {
        for ($i = $history.Count - 1; $i -ge 0; $i--) {
            $h = $history[$i]
            $c = 'UP'
            if ([string]$h.o -eq 'D') { $c = 'DOWN' }
            elseif ([string]$h.s -in @('A', 'P')) { $c = 'DEGRADED' }
            # L（本机会话失效）按平台正常算，不打断持续时间
            if ($c -eq $platformStatus) { $since = $h.t } else { break }
        }
        for ($i = $history.Count - 1; $i -ge 0; $i--) {
            $h = $history[$i]
            if ([string]$h.o -eq 'U' -and [string]$h.s -notin @('A', 'P')) { $lastOk = $h.t; break }
        }
    }

    return [pscustomobject]@{
        overall        = $combined
        platformStatus = $platformStatus
        since          = $since
        lastOk         = $lastOk
    }
}

function Format-DurationSeconds {
    param([long]$Seconds)
    if ($Seconds -lt 60) { return '不到 1 分钟' }
    $m = [long][math]::Floor($Seconds / 60)
    if ($m -lt 60) { return ('{0} 分钟' -f $m) }
    $h = [long][math]::Floor($m / 60)
    $rm = $m % 60
    if ($h -lt 24) {
        if ($rm -eq 0) { return ('{0} 小时' -f $h) }
        return ('{0} 小时 {1} 分钟' -f $h, $rm)
    }
    $d = [long][math]::Floor($h / 24)
    $rh = $h % 24
    return ('{0} 天 {1} 小时 {2} 分钟' -f $d, $rh, $rm)
}

function Get-MonitoredTimeInfo {
    # 只统计“电脑开机、真正有检测记录”的时间；睡眠/关机造成的空档单独统计
    param([long]$FromMs, [long]$ToMs, $Hist)
    $info = [pscustomobject]@{ activeSeconds = [long]0; excludedSeconds = [long]0 }
    if ($FromMs -le 0 -or $ToMs -le $FromMs) { return $info }
    $records = New-Object System.Collections.Generic.List[long]
    foreach ($h in @($Hist)) {
        $t = [long]0
        try { $t = [long]$h.t } catch { }
        if ($t -ge $FromMs -and $t -le $ToMs) { $records.Add($t) }
    }
    if ($records.Count -lt 2) { return $info }
    $sorted = @($records | Sort-Object)
    $maxGap = 600000   # 超过 10 分钟没有记录，视为睡眠/关机空档
    $active = [long]0
    $excluded = [long]0
    for ($i = 1; $i -lt $sorted.Count; $i++) {
        $gap = [long]$sorted[$i] - [long]$sorted[$i - 1]
        if ($gap -le 0) { continue }
        if ($gap -le $maxGap) { $active += $gap } else { $excluded += $gap }
    }
    $info.activeSeconds = [long][math]::Floor($active / 1000)
    $info.excludedSeconds = [long][math]::Floor($excluded / 1000)
    return $info
}

function Get-MonitoredSeconds {
    param([long]$FromMs, [long]$ToMs, $Hist)
    return [long](Get-MonitoredTimeInfo -FromMs $FromMs -ToMs $ToMs -Hist $Hist).activeSeconds
}

function Write-MonitorChangelog {
    if (-not (Test-Path -LiteralPath $script:P.VersionFile)) { return }
    if (-not (Test-Path -LiteralPath $script:P.ChangelogTpl)) { return }
    $verJson = ''
    $tpl = ''
    try { $verJson = [System.IO.File]::ReadAllText($script:P.VersionFile, [System.Text.Encoding]::UTF8) } catch { return }
    try { $tpl = [System.IO.File]::ReadAllText($script:P.ChangelogTpl, [System.Text.Encoding]::UTF8) } catch { return }
    if ([string]::IsNullOrWhiteSpace($verJson) -or [string]::IsNullOrWhiteSpace($tpl)) { return }
    $html = $tpl.Replace('__CHANGELOG_JSON__', $verJson)
    try { [System.IO.File]::WriteAllText($script:P.Changelog, $html, [System.Text.UTF8Encoding]::new($false)) } catch { }
}

function Get-PlatformRunStartFromEvents {
    # 从事件日志还原“当前平台状态”的起点（不受 24 小时历史窗口影响）
    param($Events)
    $arr = @($Events)
    if ($arr.Count -eq 0) { return $null }
    $relevant = New-Object System.Collections.Generic.List[object]
    foreach ($e in $arr) {
        $k = [string]$e.kind
        $tx = [string]$e.text
        $cls = $null
        if ($k -eq 'SESSION_CHECK') {
            if ($tx -like '*正常*') { $cls = 'OK' }
            elseif ($tx -like '*登录会话已失效*' -or $tx -like '*需要重新双击*' -or $tx -like '*没见过的页面*' -or $tx -like '*检查工具异常*' -or $tx -like '*已忽略*') { $cls = $null }
            else { $cls = 'P' }
        } elseif ($k -eq 'SESSION_OK') { $cls = 'OK' }
        elseif ($k -in @('SESSION_NOAUTH', 'SESSION_ERROR')) { $cls = 'P' }
        elseif ($k -in @('SESSION_EXPIRED', 'SESSION_NOSESSION')) { $cls = $null }
        if ($null -ne $cls) {
            $dt = ConvertTo-DateTimeSafe $e.t
            if ($null -eq $dt) {
                try { $dt = [DateTimeOffset]::FromUnixTimeMilliseconds([long]$e.t).LocalDateTime } catch { }
            }
            if ($null -ne $dt) { $relevant.Add([pscustomobject]@{ t = $dt; cls = $cls }) }
        }
    }
    if ($relevant.Count -eq 0) { return $null }
    $latest = [string]$relevant[$relevant.Count - 1].cls
    $start = $relevant[$relevant.Count - 1].t
    for ($i = $relevant.Count - 1; $i -ge 0; $i--) {
        if ([string]$relevant[$i].cls -eq $latest) { $start = $relevant[$i].t } else { break }
    }
    return $start
}

function Get-LocalSessionBadStartFromEvents {
    # 从事件记录还原“本轮连续登录会话失效”的起点：
    # 迁移/重启时如果已经处于失效状态，仅用 session-state.lastCheck 会漏掉前面一段暂停。
    try {
        $evs = @(Read-MonitorEvents -Max 5000)
        $start = $null
        foreach ($e in $evs) {
            if ([string]$e.kind -ne 'SESSION_CHECK') { continue }
            $txt = [string]$e.text
            if ($txt -match '登录会话已失效|未配置登录会话') {
                if ($null -eq $start) {
                    $start = [DateTimeOffset]::FromUnixTimeMilliseconds([long]$e.t).LocalDateTime
                }
            } else {
                $start = $null
            }
        }
        return $start
    } catch { return $null }
}

function Update-PlatformRunStats {
    # 平台连续状态起点 + 本轮累计的睡眠/关机空档（以 state 为准，不受 24 小时历史窗口影响）
    param([datetime]$Now, $State, [string]$Overall, $PrevCheck)
    $historyHours = [int](Get-CfgValue $script:Config 'historyHours' 24)
    $hist = @(Read-MonitorHistory -Hours $historyHours)
    $sess = Get-SessionDisplay
    $combined = Get-CombinedDisplay -HttpOverall $Overall -SessionBad ([bool]$sess.bad) -PlatformBad ([bool]$sess.platformBad) -Hist $hist -Events $State.events
    $currentStatus = [string]$combined.platformStatus
    $prevStatus = [string]$State.platformStatus
    $sessionBadNow = [bool]$sess.bad
    $sessionChanged = ($sessionBadNow -ne [bool]$State.lastSessionBad)
    $State.lastSessionBad = $sessionBadNow
    $prevRun = ConvertTo-DateTimeSafe $State.platformSince
    $localBadNow = [bool]$sess.localBad
    # 本机登录会话失效时，主计时暂停（不重置）；恢复后把这段空档累计到“未计”
    if ($localBadNow) {
        if ([string]::IsNullOrWhiteSpace([string]$State.sessionBadSince)) {
            $pauseStart = Get-LocalSessionBadStartFromEvents
            if ($null -eq $pauseStart) { $pauseStart = ConvertTo-DateTimeSafe $sess.lastCheck }
            if ($null -eq $pauseStart) { $pauseStart = $Now }
            # 平台状态起点之前的时间不属于本轮，不参与本轮“未监测未计”
            if ($null -ne $prevRun -and $pauseStart -lt $prevRun) { $pauseStart = $prevRun }
            $State.sessionBadSince = $pauseStart.ToString('o')
            # 如果唤醒后第一次检查就发现会话失效，先把睡前空档补进“未计”
            if ($null -ne $PrevCheck) {
                $sleepGap = [long](($pauseStart - $PrevCheck).TotalSeconds)
                if ($sleepGap -ge 600 -and $PrevCheck -ge $prevRun.AddSeconds(-60)) {
                    $State.platformExcludedSeconds = [long]$State.platformExcludedSeconds + $sleepGap
                }
            }
        }
    } else {
        $pauseSince = ConvertTo-DateTimeSafe $State.sessionBadSince
        if ($null -ne $pauseSince) {
            $pauseOverlapStart = $pauseSince
            if ($null -ne $prevRun -and $pauseOverlapStart -lt $prevRun) { $pauseOverlapStart = $prevRun }
            $pauseSec = [long](($Now - $pauseOverlapStart).TotalSeconds)
            if ($pauseSec -gt 0) { $State.platformExcludedSeconds = [long]$State.platformExcludedSeconds + $pauseSec }
            $State.sessionBadSince = $null
        }
    }

    # 首次启用 / 旧状态没有记录平台状态：用事件日志还原真实起点，保留已累计空档
    if ([string]::IsNullOrEmpty($prevStatus)) {
        $evStart = Get-PlatformRunStartFromEvents -Events (Read-MonitorEvents -Max 200000)
        if ($null -ne $evStart) { $State.platformSince = $evStart.ToString('o') }
        elseif ($null -ne $combined.since) {
            $State.platformSince = [DateTimeOffset]::FromUnixTimeMilliseconds([long]$combined.since).ToString('o')
        }
        if ($null -eq $State.PSObject.Properties['platformExcludedSeconds'] -or $null -eq $State.platformExcludedSeconds) {
            $State.platformExcludedSeconds = 0
        }
        $State.platformStatus = $currentStatus
        return
    }

    if ($null -eq $prevRun -or $prevStatus -ne $currentStatus) {
        # 平台状态发生变化：新一轮从变化点重新开始，空档归零
        $runStart = $Now
        if ($sessionChanged) {
            $sessTime = ConvertTo-DateTimeSafe $sess.lastCheck
            if ($null -ne $sessTime) { $runStart = $sessTime }
        }
        $State.platformSince = $runStart.ToString('o')
        $State.platformStatus = $currentStatus
        $State.platformExcludedSeconds = 0
        if ($localBadNow) {
            $curPause = ConvertTo-DateTimeSafe $State.sessionBadSince
            if ($null -eq $curPause -or $curPause -lt $runStart) { $State.sessionBadSince = $runStart.ToString('o') }
        }
        return
    }

    if (-not $localBadNow -and $null -ne $PrevCheck) {
        $gapSec = [long](($Now - $PrevCheck).TotalSeconds)
        if ($gapSec -ge 600 -and $PrevCheck -ge $prevRun.AddSeconds(-60)) {
            $State.platformExcludedSeconds = [long]$State.platformExcludedSeconds + $gapSec
        }
    }
}
function Write-MonitorDashboard {
    param($State, [datetime]$Now, [string]$Overall)
    $intervalMinutes = [int](Get-CfgValue $script:Config 'intervalMinutes' 2)

    $targetsOut = New-Object System.Collections.Generic.List[object]
    foreach ($t in @($script:Config.targets)) {
        $ts = $State.targets[[string]$t.id]
        if ($null -eq $ts) {
            $ts = [pscustomobject]@{ state = 'UNKNOWN'; fails = 0; ok = 0; code = 0; ms = 0; reason = ''; lastCheck = ''; lastOk = '' }
        }
        $crit = $true
        $critValue = Get-CfgValue $t 'critical' $true
        if ($critValue -eq $false) { $crit = $false }
        $targetsOut.Add([ordered]@{
            id        = [string]$t.id
            name      = [string]$t.name
            group     = [string](Get-CfgValue $t 'group' '')
            critical  = $crit
            state     = [string]$ts.state
            code      = [int]$ts.code
            ms        = [int]$ts.ms
            reason    = [string]$ts.reason
            fails     = [int]$ts.fails
            ok        = [int]$ts.ok
            lastCheck = ConvertTo-IsoString $ts.lastCheck
            lastOk    = ConvertTo-IsoString $ts.lastOk
        })
    }

    # 24 小时可用率（用独立的历史文件，状态重置也不会丢；网站+登录态合并计算）
    $historyHours = [int](Get-CfgValue $script:Config 'historyHours' 24)
    $hist = @(Read-MonitorHistory -Hours $historyHours)
    $upCount = 0
    $totalCount = 0
    $authBadCount = 0
    foreach ($h in $hist) {
        $o = [string]$h.o
        if ($o -eq 'U' -or $o -eq 'D') { $totalCount++ }
        if ($o -eq 'U' -and [string]$h.s -ne 'P') { $upCount++ }
        if ([string]$h.s -eq 'A') { $authBadCount++ }
    }
    $uptime = $null
    if ($totalCount -gt 0) { $uptime = [math]::Round(($upCount * 100.0 / $totalCount), 1) }

    $notifyConfigured = $false
    $sc = Get-CfgValue $script:NotifyCfg 'serverChan' $null
    if ($null -ne $sc -and [bool](Get-CfgValue $sc 'enabled' $false) -and -not [string]::IsNullOrWhiteSpace([string](Get-CfgValue $sc 'sendKey' ''))) { $notifyConfigured = $true }
    $pp = Get-CfgValue $script:NotifyCfg 'pushPlus' $null
    if ($null -ne $pp -and [bool](Get-CfgValue $pp 'enabled' $false) -and -not [string]::IsNullOrWhiteSpace([string](Get-CfgValue $pp 'token' ''))) { $notifyConfigured = $true }
    $em = Get-CfgValue $script:NotifyCfg 'email' $null
    if ($null -ne $em -and [bool](Get-CfgValue $em 'enabled' $false) -and -not [string]::IsNullOrWhiteSpace([string](Get-CfgValue $em 'user' '')) -and -not [string]::IsNullOrWhiteSpace([string](Get-CfgValue $em 'password' ''))) { $notifyConfigured = $true }

    # 登录态结果并入整体显示：网站正常但登录后异常时，整体显示“登录后异常”
    $sessionInfo = Get-SessionDisplay
    $sessionAgeMin = $null
    $sessionDt = ConvertTo-DateTimeSafe $sessionInfo.lastCheck
    if ($null -ne $sessionDt) { $sessionAgeMin = [int][math]::Round(($Now - $sessionDt).TotalMinutes, 0) }
    $sessionStale = ($null -ne $sessionAgeMin -and $sessionAgeMin -ge 10)
    $combinedInfo = Get-CombinedDisplay -HttpOverall $Overall -SessionBad ([bool]$sessionInfo.bad) -PlatformBad ([bool]$sessionInfo.platformBad) -Hist $hist -Events $State.events
    $overallSinceIso = ''
    $stateSinceIso = ConvertTo-DateTimeSafe $State.platformSince
    if ($null -ne $stateSinceIso) {
        $overallSinceIso = $stateSinceIso.ToString('o')
    } elseif ($null -ne $combinedInfo.since) {
        $overallSinceIso = [DateTimeOffset]::FromUnixTimeMilliseconds([long]$combinedInfo.since).ToString('o')
    }
    $lastFullOkIso = ''
    if ($null -ne $combinedInfo.lastOk) {
        $lastFullOkIso = [DateTimeOffset]::FromUnixTimeMilliseconds([long]$combinedInfo.lastOk).ToString('o')
    }
    $overallActiveText = ''
    $overallExcludedText = ''
    $overallWallText = ''
    $stateSince = ConvertTo-DateTimeSafe $State.platformSince
    if ($null -ne $stateSince) {
        $activeEnd = $Now
        if ([bool]$State.localNetBad) {
            $localSince = ConvertTo-DateTimeSafe $State.localNetSince
            if ($null -ne $localSince -and $localSince -gt $stateSince) { $activeEnd = $localSince }
        }
        if ([bool]$sessionInfo.localBad) {
            $sessionSince = ConvertTo-DateTimeSafe $State.sessionBadSince
            if ($null -ne $sessionSince -and $sessionSince -lt $activeEnd) {
                if ($sessionSince -gt $stateSince) { $activeEnd = $sessionSince } else { $activeEnd = $stateSince }
            }
        }
        $nowMs = [DateTimeOffset]::new($activeEnd).ToUnixTimeMilliseconds()
        $wallSec = [long][math]::Max(0, ($activeEnd - $stateSince).TotalSeconds)
        $overallWallText = Format-DurationSeconds -Seconds $wallSec
        $excludedSec = [long]$State.platformExcludedSeconds
        $timeInfo = [pscustomobject]@{ activeSeconds = [long][math]::Max(0, $wallSec - $excludedSec); excludedSeconds = $excludedSec }
    } elseif ($null -ne $combinedInfo.since) {
        $nowMs = [DateTimeOffset]::new($Now).ToUnixTimeMilliseconds()
        $timeInfo = Get-MonitoredTimeInfo -FromMs ([long]$combinedInfo.since) -ToMs $nowMs -Hist $hist
    } else {
        $timeInfo = [pscustomobject]@{ activeSeconds = [long]0; excludedSeconds = [long]0 }
    }
    if ($timeInfo.activeSeconds -gt 0 -or $timeInfo.excludedSeconds -gt 0) {
        $overallActiveText = Format-DurationSeconds -Seconds $timeInfo.activeSeconds
        if ($timeInfo.excludedSeconds -gt 60) {
            $overallExcludedText = Format-DurationSeconds -Seconds $timeInfo.excludedSeconds
        }
    }

    $eventsAll = @(Read-MonitorEvents -Max 5000)
    # 事件文件里的真实总条数（看板最多嵌入 5000 条，但文件里永远保留全部）
    $eventsTrueTotal = 0
    try {
        if (Test-Path -LiteralPath $script:P.Events) {
            $evLines = [System.IO.File]::ReadAllLines($script:P.Events, [System.Text.Encoding]::UTF8)
            $eventsTrueTotal = @($evLines | Where-Object { $_.Trim() -ne '' }).Count
        }
    } catch { }
    $eventsOut = @()
    $eventsStartIso = ''
    foreach ($e in $eventsAll) {
        $iso = [DateTimeOffset]::FromUnixTimeMilliseconds([long]$e.t).ToString('o')
        if ($eventsStartIso -eq '') { $eventsStartIso = $iso }
        $eventsOut += [ordered]@{ t = $iso; kind = [string]$e.kind; text = [string]$e.text }
    }

    # 每日统计（月度可用性）
    $dailyOut = @()
    $dailyFile = Join-Path $script:P.StateDir 'daily.jsonl'
    if (Test-Path -LiteralPath $dailyFile) {
        try {
            foreach ($line in [System.IO.File]::ReadAllLines($dailyFile, [System.Text.Encoding]::UTF8)) {
                $text = $line.Trim()
                if ($text -eq '') { continue }
                try { $o = $text | ConvertFrom-Json } catch { continue }
                $dx = 0; if ($null -ne $o.PSObject.Properties['x']) { $dx = [int]$o.x }
                $dailyOut += [ordered]@{ d = [string]$o.d; n = [int]$o.n; u = [int]$o.u; h = [int]$o.h; a = [int]$o.a; x = $dx }
            }
        } catch { }
    }

    $verInfo = $null
    try {
        if (Test-Path -LiteralPath $script:P.VersionFile) {
            $verInfo = Get-Content -LiteralPath $script:P.VersionFile -Raw -Encoding UTF8 | ConvertFrom-Json
        }
    } catch { $verInfo = $null }
    if ($null -eq $verInfo) { $verInfo = [pscustomobject]@{ version = ''; build = ''; buildDate = ''; updatedAt = '' } }

    $data = [ordered]@{
        generatedAt      = $Now.ToString('o')
        version          = [string]$verInfo.version
        build            = [string]$verInfo.build
        buildDate        = [string]$verInfo.buildDate
        updatedAt        = ConvertTo-IsoString $verInfo.updatedAt
        overall          = $combinedInfo.overall
        localNetBad      = [bool]$State.localNetBad
        localNetReason   = [string]$State.localNetReason
        httpOverall      = $Overall
        overallSince     = $overallSinceIso
        overallWallText   = $overallWallText
        overallActiveText = $overallActiveText
        overallActiveSeconds = [long]$timeInfo.activeSeconds
        overallExcludedSecondsNum = [long]$timeInfo.excludedSeconds
        overallExcludedText = $overallExcludedText
        lastCheck        = ConvertTo-IsoString $State.lastCheck
        lastSuccess      = $lastFullOkIso
        intervalMinutes  = $intervalMinutes
        uptime24h        = $uptime
        checkCount24h    = $totalCount
        authBadCount24h  = $authBadCount
        targets          = $targetsOut.ToArray()
        history          = @($hist)
        events           = $eventsOut
        eventsTotal      = $eventsTrueTotal
        eventsShown      = $eventsAll.Count
        eventsStart      = $eventsStartIso
        daily            = $dailyOut
        sessionAgeMinutes = $sessionAgeMin
        sessionStale     = $sessionStale
        session          = [ordered]@{
            status    = [string]$sessionInfo.status
            label     = [string]$sessionInfo.label
            detail    = [string]$sessionInfo.detail
            href      = [string]$sessionInfo.href
            lastCheck = [string]$sessionInfo.lastCheck
            bad       = [bool]$sessionInfo.bad
            platformBad = [bool]$sessionInfo.platformBad
            localBad  = [bool]$sessionInfo.localBad
        }
        notifyConfigured = $notifyConfigured
        monitorRoot      = $script:Root
    }
    $json = $data | ConvertTo-Json -Depth 12 -Compress

    $tpl = ''
    if (Test-Path -LiteralPath $script:P.Template) {
        try { $tpl = [System.IO.File]::ReadAllText($script:P.Template, [System.Text.Encoding]::UTF8) } catch { $tpl = '' }
    }
    if ([string]::IsNullOrWhiteSpace($tpl)) {
        $tpl = '<!DOCTYPE html><html><head><meta charset="utf-8"></head><body style="font-family:sans-serif;padding:24px"><h2>综评平台监测</h2><pre id="d"></pre><script>window.__MONITOR_DATA__ = __MONITOR_JSON__;document.getElementById("d").textContent=JSON.stringify(window.__MONITOR_DATA__,null,2);</script></body></html>'
    }
    $html = $tpl.Replace('__MONITOR_JSON__', $json)
    [System.IO.File]::WriteAllText($script:P.Dashboard, $html, [System.Text.UTF8Encoding]::new($false))
}

function Write-MonitorStatusText {
    param($State, [datetime]$Now, [string]$Overall)
    $anyJitter = Test-AnyJitter -State $State
    $lines = New-Object System.Collections.Generic.List[string]
    $lines.Add('山西省教育公共服务平台 · 监测状态')
    $lines.Add('更新时间：' + (Format-Dt $Now))
    $sessionInfo = Get-SessionDisplay
    $historyHours = [int](Get-CfgValue $script:Config 'historyHours' 24)
    $hist = @(Read-MonitorHistory -Hours $historyHours)
    $combinedInfo = Get-CombinedDisplay -HttpOverall $Overall -SessionBad ([bool]$sessionInfo.bad) -PlatformBad ([bool]$sessionInfo.platformBad) -Hist $hist -Events $State.events
    $overallText = '正常'
    if ([bool]$State.localNetBad) { $overallText = '本地网络异常（暂停平台判定）' }
    elseif ($combinedInfo.overall -eq 'DOWN') { $overallText = '异常' }
    elseif ($combinedInfo.overall -eq 'DEGRADED') { $overallText = '网站正常，但登录后访问综评应用异常' }
    if ($combinedInfo.overall -eq 'UP' -and $anyJitter) { $overallText = '正常（抖动中：最近一次探测有失败，等待确认）' }
    $lines.Add('整体状态：' + $overallText)
    $sessionText = [string]$sessionInfo.label
    if (-not [string]::IsNullOrEmpty([string]$sessionInfo.detail)) {
        $sessionText = $sessionText + '（' + [string]$sessionInfo.detail + '）'
    }
    $lines.Add('登录后状态：' + $sessionText)
    $statusSince = ConvertTo-DateTimeSafe $State.platformSince
    if ($null -ne $statusSince) {
        $since = $statusSince
        $excludedSec = [long]$State.platformExcludedSeconds
        $wallSec = [long][math]::Max(0, ($Now - $since).TotalSeconds)
        $timeInfo = [pscustomobject]@{ activeSeconds = [long][math]::Max(0, $wallSec - $excludedSec); excludedSeconds = $excludedSec }
        $durationText = '（已监测 ' + (Format-DurationSeconds -Seconds $timeInfo.activeSeconds)
        if ($timeInfo.excludedSeconds -gt 60) { $durationText += '；睡眠/关机/断网 ' + (Format-DurationSeconds -Seconds $timeInfo.excludedSeconds) + ' 未计' }
        $durationText += '）'
        $lines.Add('本轮状态开始：' + (Format-DtShort $since) + $durationText)
    }
    if ($null -ne $combinedInfo.lastOk) {
        $lastOk = [DateTimeOffset]::FromUnixTimeMilliseconds([long]$combinedInfo.lastOk).LocalDateTime
        $lines.Add('最近一次完全正常（网站+登录态）：' + (Format-DtShort $lastOk))
    }
    $lines.Add('')
    foreach ($t in @($script:Config.targets)) {
        $ts = $State.targets[[string]$t.id]
        if ($null -eq $ts) { continue }
        $s = [string]$ts.state
        $label = '检测中'
        if ($s -eq 'UP') { $label = '正常' }
        elseif ($s -eq 'DOWN') { $label = '异常' }
        $extra = ''
        if ($s -eq 'DOWN') {
            $extra = '  ' + $ts.reason + '（连续 ' + $ts.fails + ' 次失败）'
        } elseif ($s -eq 'UP') {
            if ([int]$ts.fails -gt 0) {
                $label = '正常（抖动中）'
                $extra = '  最近一次探测失败：' + $ts.reason
            } else {
                $extra = '  HTTP ' + $ts.code + '  ' + $ts.ms + 'ms'
            }
        } else {
            $extra = '  HTTP ' + $ts.code
        }
        $lines.Add(('[{0}] {1}{2}' -f $label, $t.name, $extra))
    }
    [System.IO.File]::WriteAllText($script:P.StatusTxt, ($lines -join [Environment]::NewLine), [System.Text.UTF8Encoding]::new($false))
}

# ------------------------------------------------------------------
# 登录态监测（每 5 分钟检查一次“登录后能不能进综评应用”）
# ------------------------------------------------------------------
function Invoke-SessionMonitor {
    param([datetime]$Now, $State)

    $profileDir = Join-Path $script:Root 'browser-profile'
    $ssFile = Join-Path $script:P.StateDir 'session-state.json'
    $ss = $null
    if (Test-Path -LiteralPath $ssFile) {
        try { $ss = Get-Content -LiteralPath $ssFile -Raw -Encoding UTF8 | ConvertFrom-Json } catch { $ss = $null }
    }
    if ($null -eq $ss) {
        $ss = [pscustomobject]@{ lastCheck = ''; lastAttempt = ''; staleNotifiedAt = ''; status = 'UNKNOWN'; cat = ''; count = 0; lastNotifiedCat = ''; lastNotifiedStatus = ''; lastNotifyAt = ''; detail = ''; href = '' }
    }
    foreach ($field in @('cat', 'lastNotifiedCat', 'lastNotifiedStatus', 'lastNotifyAt', 'lastAttempt', 'staleNotifiedAt')) {
        if ($null -eq $ss.PSObject.Properties[$field]) { $ss | Add-Member -NotePropertyName $field -NotePropertyValue '' }
    }
    $last = ConvertTo-DateTimeSafe $ss.lastCheck
    $lastAttempt = ConvertTo-DateTimeSafe $ss.lastAttempt
    $lastGate = $last
    if ($null -ne $lastAttempt -and ($null -eq $lastGate -or $lastAttempt -gt $lastGate)) { $lastGate = $lastAttempt }
    if ($null -ne $lastGate -and ($Now - $lastGate).TotalMinutes -lt 5) { return }

    if (-not (Test-Path -LiteralPath $profileDir)) {
        $res = [pscustomobject]@{ status = 'NOSESSION'; detail = '还没有登录会话：请双击“更新登录会话.cmd”登录一次'; href = '' }
    } else {
        $res = $null
        for ($attempt = 1; $attempt -le 2; $attempt++) {
            $raw = $null
            try {
                $raw = & pwsh -NoProfile -ExecutionPolicy Bypass -File (Join-Path $script:Root 'session-check.ps1') -Json 2>$null
            } catch { }
            if ($raw) {
                $line = [string](@($raw)[-1])
                try { $res = $line | ConvertFrom-Json } catch { $res = $null }
            }
            $toolErr = ($null -eq $res) -or ([string]$res.detail -match '没有返回结果|另一个登录态检查|Chrome 没起来|页面没有加载出来|没见过的页面|about:blank')
            if (-not $toolErr) { break }
            if ($attempt -lt 2) { Start-Sleep -Seconds 5 }
        }
        if ($null -eq $res) {
            $res = [pscustomobject]@{ status = 'ERROR'; detail = '登录态检查没有返回结果（可能是 Chrome 没启动成功）'; href = '' }
        }
    }

    $status = [string]$res.status
    if ($status -eq 'ERROR' -and ([string]$res.detail -match '没有返回结果|另一个登录态检查|Chrome 没起来|页面没有加载出来|没见过的页面|about:blank')) {
        # 检测工具自身的问题，不当作平台故障：只记录尝试时间，保留上次成功检查时间
        $ss.lastAttempt = (Get-Date).ToString('o')
        Write-MonitorLog 'INFO' ('登录态检查跳过（工具自身问题）：' + [string]$res.detail)
        $lastOk = ConvertTo-DateTimeSafe $ss.lastCheck
        if ($null -ne $lastOk -and ((Get-Date) - $lastOk).TotalMinutes -ge 15) {
            $lastStaleNotice = ConvertTo-DateTimeSafe $ss.staleNotifiedAt
            if ($null -eq $lastStaleNotice -or ((Get-Date) - $lastStaleNotice).TotalMinutes -ge 60) {
                $ageMin = [int][math]::Round(((Get-Date) - $lastOk).TotalMinutes, 0)
                $staleTitle = '【综评平台】登录态检查长时间未成功'
                $staleBody = '登录态检查已 ' + $ageMin + ' 分钟没有成功更新，当前无法判断能否登录综评。这不是确认登录会话失效。'
                if (-not $script:NoNotifyMode) {
                    $null = Send-RemoteNotifications -Title $staleTitle -Body $staleBody
                    Show-LocalToast -Title $staleTitle -Text $staleBody -Level 'info'
                }
                Add-MonitorEvent $State 'NOTIFY' ('发送登录态检查失联通知：' + $ageMin + ' 分钟未成功')
                $ss.staleNotifiedAt = (Get-Date).ToString('o')
                Write-MonitorLog 'WARN' ('登录态检查已 ' + $ageMin + ' 分钟未成功，已发送失联通知')
            }
        }
        Add-MonitorEvent $State 'SESSION_CHECK' ('登录态检查：未成功（' + [string]$res.detail + '）')
        Save-MonitorState $State
        try { $ss | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $ssFile -Encoding UTF8 } catch { }
        return
    }
    $prevStatus = [string]$ss.status
    # 每次登录态检查都写一条事件，保证看板“最近事件”能实时更新
    $checkText = '登录态检查：正常'
    if ($status -ne 'OK') {
        $checkText = '登录态检查：异常'
        if (-not [string]::IsNullOrEmpty([string]$res.detail)) { $checkText = $checkText + '（' + [string]$res.detail + '）' }
    }
    Add-MonitorEvent $State 'SESSION_CHECK' $checkText
    $cat = 'OK'
    if ($status -ne 'OK') { $cat = 'BAD' }
    $prevCat = [string]$ss.cat
    if ([string]::IsNullOrEmpty($prevCat)) {
        $prevCat = 'OK'
        if ($prevStatus -in @('NOAUTH', 'ERROR', 'BUSY', 'MAINTENANCE', 'EXPIRED', 'NOSESSION')) { $prevCat = 'BAD' }
    }
    $count = 1
    if ($cat -eq $prevCat) { $count = [int]$ss.count + 1 }

    $lastNotifyAt = ConvertTo-DateTimeSafe $ss.lastNotifyAt
    $cooldownOk = ($null -eq $lastNotifyAt) -or (($Now - $lastNotifyAt).TotalMinutes -ge 15)
    $lastNotifiedCat = [string]$ss.lastNotifiedCat
    if ([string]::IsNullOrEmpty($lastNotifiedCat)) { $lastNotifiedCat = 'OK' }
    $lastNotifiedStatus = [string]$ss.lastNotifiedStatus
    $statusChangedSinceNotify = ($lastNotifiedStatus -ne $status)
    $wasLocalNotified = ($lastNotifiedStatus -in @('EXPIRED', 'NOSESSION'))

    $notify = $false
    if ($cat -eq 'BAD') {
        if ($status -in @('EXPIRED', 'NOSESSION')) {
            $notify = ($prevStatus -ne $status) -and $statusChangedSinceNotify
        } else {
            $notify = ($count -ge 2) -and $statusChangedSinceNotify -and ($wasLocalNotified -or ($lastNotifiedCat -ne 'BAD') -or $cooldownOk -or ($lastNotifiedStatus -in @('OK', 'NOAUTH', 'ERROR', 'BUSY', 'MAINTENANCE')))
        }
    } else {
        # 恢复通知不再受 15 分钟冷却影响；本机会话失效恢复时第一次正常就通知
        $notify = ($lastNotifiedCat -eq 'BAD') -and (($count -ge 2) -or ($lastNotifiedStatus -in @('EXPIRED', 'NOSESSION')))
    }

    if ($notify) {
        $titles = @{
            'NOAUTH'    = '【综评平台】登录后未授权（需暂缓填报）'
            'EXPIRED'   = '【综评平台】登录会话失效，请更新'
            'NOSESSION' = '【综评平台】还没有登录会话'
            'ERROR'     = '【综评平台】登录态检测异常'
            'BUSY'      = '【综评平台】平台繁忙（登录人数较多）'
            'MAINTENANCE' = '【综评平台】平台维护中（官方停机升级）'
            'OK'        = '【综评平台】登录后已恢复正常'
        }
        $title = [string]$titles[$status]
        if ([string]::IsNullOrEmpty($title)) { $title = '【综评平台】登录态状态变化' }

        $lines = New-Object System.Collections.Generic.List[string]
        $lines.Add('**检测时间**：' + (Format-Dt $Now))
        $lines.Add('')
        $lines.Add('**登录态结果**：' + $status)
        $lines.Add('**详情**：' + [string]$res.detail)
        if (-not [string]::IsNullOrEmpty([string]$res.href)) {
            $lines.Add('**最终页面**：' + [string]$res.href)
        }
        if ($status -eq 'EXPIRED') {
            $lines.Add('')
            $lines.Add('（这是监测用的登录会话过期，不是平台故障；双击“更新登录会话.cmd”重新登录即可。）')
        }
        $body = $lines -join "`n"

        if (-not $script:NoNotifyMode) {
            $null = Send-RemoteNotifications -Title $title -Body $body
            $sessionLevel = if ($cat -eq 'BAD') { 'down' } else { 'info' }
            Show-LocalToast -Title $title -Text ([string]$res.detail) -Level $sessionLevel
        }
        Write-MonitorLog 'SESSION' ($title + ' | ' + [string]$res.detail)
        Add-MonitorEvent $State 'NOTIFY' ('发送登录态通知：' + $title)
        $ss.lastNotifiedCat = $cat
        $ss.lastNotifiedStatus = $status
        $ss.lastNotifyAt = $Now.ToString('o')
        Write-Host ('[' + (Format-DtShort $Now) + '] 登录态通知：' + $status + ' / ' + $title) -ForegroundColor Cyan
    }

    if (-not $notify -and $status -eq 'OK') { $ss.lastNotifiedStatus = 'OK' }
    $ss.lastCheck = (Get-Date).ToString('o')
    $ss.lastAttempt = $ss.lastCheck
    $ss.staleNotifiedAt = ''
    $ss.status = $status
    $ss.cat = $cat
    $ss.count = $count
    $ss.detail = [string]$res.detail
    $ss.href = [string]$res.href
    try { $ss | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $ssFile -Encoding UTF8 } catch { }
}

# ------------------------------------------------------------------
# 单轮检测
# ------------------------------------------------------------------
function Invoke-CheckCycle {
    $now = Get-Date
    $state = Read-MonitorState
    $prevCheckBefore = ConvertTo-DateTimeSafe $state.lastCheck
    Initialize-MonitorHistory -State $state
    Repair-MonitorHistoryMarks
    Initialize-MonitorEvents
    $targets = @($script:Config.targets)
    $timeout = [int](Get-CfgValue $script:Config 'timeoutSeconds' 15)
    $ua = [string](Get-CfgValue $script:Config 'userAgent' 'Mozilla/5.0')

    $evalMap = @{}
    foreach ($t in $targets) {
        $probeUrl = Add-UrlCacheBuster -Url ([string]$t.url) -Target $t
        $probe = Invoke-WebProbe -Url $probeUrl -TimeoutSec $timeout -UserAgent $ua
        $eval = Test-ProbeTarget -Probe $probe -Target $t
        $evalMap[[string]$t.id] = $eval
    }

    # 本地网络闸门：本地断网时不误报平台故障
    $netTarget = $null
    foreach ($t in $targets) {
        if ((Get-CfgValue $t 'group' '') -eq 'network') { $netTarget = $t; break }
    }
    $netOk = $true
    if ($null -ne $netTarget) {
        $netOk = [bool]$evalMap[[string]$netTarget.id].Pass
        if (-not $netOk) {
            # 单个网络探测可能偶发超时：如果平台监测点仍然可达，说明网络实际是通的，
            # 不要误报“本地网络异常”，也不要跳过这一轮平台判定。
            $platformReachable = $false
            foreach ($p in $targets) {
                if ([string]$p.id -eq [string]$netTarget.id) { continue }
                if ((Get-CfgValue $p 'critical' $true) -eq $false) { continue }
                $pe = $evalMap[[string]$p.id]
                if ($null -ne $pe -and [bool]$pe.Pass) { $platformReachable = $true; break }
            }
            if ($platformReachable) {
                $tsNet = $state.targets[[string]$netTarget.id]
                if ($null -eq $tsNet) {
                    $tsNet = [pscustomobject]@{ state = 'UP'; fails = 0; ok = 1; code = 0; ms = 0; reason = ''; lastCheck = ''; lastOk = '' }
                    $state.targets[[string]$netTarget.id] = $tsNet
                }
                $tsNet.state = 'UP'
                $tsNet.fails = 0
                $tsNet.ok = [math]::Max(1, [int]$tsNet.ok)
                $tsNet.reason = ''
                $tsNet.lastCheck = $now.ToString('o')
                $tsNet.lastOk = $now.ToString('o')
                $netOk = $true
                Write-MonitorLog 'WARN' '本地网络探测超时，但平台监测点可达，按网络正常处理'
            } else {
                Update-TargetState -State $state -Target $netTarget -Eval $evalMap[[string]$netTarget.id]
            }
        } else {
            Update-TargetState -State $state -Target $netTarget -Eval $evalMap[[string]$netTarget.id]
        }
    }
    if (-not $netOk) {
        $reason = [string]$evalMap[[string]$netTarget.id].Reason
        $first = -not [bool]$state.localNetBad
        $state.localNetBad = $true
        $state.localNetReason = $reason
        if ([string]::IsNullOrWhiteSpace([string]$state.localNetSince)) { $state.localNetSince = $now.ToString('o') }
        # 不更新 lastCheck：保留最后一次成功检测时间，供恢复时计算断网空档
        Add-MonitorEvent $state 'LOCAL_NET' ('本地网络异常（' + $reason + '），本轮暂停平台判定')
        $state.history = @($state.history) + @([pscustomobject]@{ t = $now.ToString('o'); o = '?' })
        Add-MonitorHistoryRecord -Mark '?'
        if ($first) {
            $state.localNetNotifiedAt = $now.ToString('o')
            if (-not $script:NoNotifyMode) {
                $title = '【本地网络】网络异常，已暂停平台判定'
                $body = '本地网络异常：' + $reason + "`n已暂停平台判定，网络恢复后会自动继续检测。"
                $null = Send-RemoteNotifications -Title $title -Body $body
                Show-LocalToast -Title $title -Text $reason -Level 'down'
            }
            Add-MonitorEvent $state 'NOTIFY' ('发送本地网络通知：' + $reason)
        }
        Save-MonitorState $state
        Write-MonitorDashboard -State $state -Now $now -Overall ([string]$state.overall)
        Write-MonitorStatusText -State $state -Now $now -Overall ([string]$state.overall)
        Write-Host ('[' + (Format-DtShort $now) + '] 本地网络异常，本轮暂停平台判定') -ForegroundColor Yellow
        return
    }

    if ([bool]$state.localNetBad) {
        $localNetStart = ConvertTo-DateTimeSafe $state.localNetSince
        $state.localNetBad = $false
        $state.localNetReason = ''
        $state.localNetSince = $null
        # 网络恢复的这一轮直接把本地网络监测点标为正常，避免看板出现“顶部正常、圆点仍红”的一轮延迟
        $tsNet = $state.targets[[string]$netTarget.id]
        if ($null -ne $tsNet -and [string]$tsNet.state -eq 'DOWN') {
            $tsNet.state = 'UP'
            $tsNet.fails = 0
            $tsNet.lastOk = $now.ToString('o')
            Add-MonitorEvent $state 'TARGET_UP' ('本地网络 恢复正常（HTTP ' + [int]$tsNet.code + '）')
        }
        if (-not $script:NoNotifyMode) {
            $title = '【本地网络】已恢复正常'
            $null = Send-RemoteNotifications -Title $title -Body '本地网络已恢复，监测将继续。'
            Show-LocalToast -Title $title -Text '本地网络已恢复' -Level 'info'
        }
        Add-MonitorEvent $state 'NOTIFY' '发送本地网络通知：本地网络已恢复'
        if ($null -ne $prevCheckBefore -or $null -ne $localNetStart) {
            $gapFrom = if ($null -ne $localNetStart) { $localNetStart } else { $prevCheckBefore }
            $gapSec = [long](($now - $gapFrom).TotalSeconds)
            if ($gapSec -gt 0) { $state.platformExcludedSeconds = [long]$state.platformExcludedSeconds + $gapSec }
        }
        $prevCheckBefore = $now
    }

    foreach ($t in $targets) {
        if ($null -ne $netTarget -and [string]$t.id -eq [string]$netTarget.id) { continue }
        Update-TargetState -State $state -Target $t -Eval $evalMap[[string]$t.id]
    }

    $overall = Get-OverallState -State $state -Targets $targets
    $prevOverall = [string]$state.overall
    if ($overall -ne $prevOverall) {
        $state.overallSince = $now.ToString('o')
        $state.transitions = @($state.transitions) + @([pscustomobject]@{ t = $now.ToString('o'); o = $overall })
        $keepFrom = $now.AddHours(-6)
        $state.transitions = @($state.transitions | Where-Object {
            $dt = ConvertTo-DateTimeSafe $_.t
            if ($null -eq $dt) { return $true }
            return ($dt -ge $keepFrom)
        })
    }
    $state.overall = $overall
    $state.lastCheck = $now.ToString('o')
    if ($overall -eq 'UP') { $state.lastSuccess = $now.ToString('o') }

    # 如果只是“综评平台入口”单独返回 404，其他关键监测点都正常，
    # 按“平台登录入口异常”处理，图表标橙色，不把整个网站标成红色故障。
    $entry404 = $false
    if ($overall -eq 'DOWN') {
        $failingNow = @(Get-RelevantFailing -State $state)
        if ($failingNow.Count -eq 1 -and [string]$failingNow[0].id -eq 'zhszpj_entry') {
            $tsEntry = $state.targets['zhszpj_entry']
            if ($null -ne $tsEntry -and [int]$tsEntry.code -eq 404) { $entry404 = $true }
        }
    }
    $histMark = '?'
    if ($overall -eq 'UP') { $histMark = 'U' }
    elseif ($overall -eq 'DOWN' -and -not $entry404) { $histMark = 'D' }
    elseif ($overall -eq 'DOWN' -and $entry404) { $histMark = 'U' }
    $state.history = @($state.history) + @([pscustomobject]@{ t = $now.ToString('o'); o = $histMark })
    $historyHours = [int](Get-CfgValue $script:Config 'historyHours' 24)
    $cut = $now.AddHours(-$historyHours)
    $state.history = @($state.history | Where-Object {
        $dt = ConvertTo-DateTimeSafe $_.t
        if ($null -eq $dt) { return $false }
        return ($dt -ge $cut)
    })
    if ($state.history.Count -gt 4000) {
        $state.history = @($state.history | Select-Object -Last 4000)
    }

    # 通知决策
    $kind = $null
    $suppressed = $false
    if ($state.suppressUntil) {
        try { $suppressed = ($now -lt (ConvertTo-DateTimeSafe $state.suppressUntil)) } catch { }
    }
    if (-not [bool]$state.initialized) {
        $startupReport = [bool](Get-CfgValue $script:NotifyCfg 'startupReport' $true)
        if ($startupReport) { $kind = 'STARTUP' }
    } else {
        $kind = Get-NotifyDecision -State $state -Overall $overall -Now $now
    }

    if ($kind) {
        $title = Get-NotifyTitle -Kind $kind -Overall $overall -State $state
        $body = New-NotifyBody -Kind $kind -Overall $overall -State $state -Now $now
        $short = New-NotifyShort -Kind $kind -Overall $overall -State $state -Now $now
        $level = 'info'
        if ($overall -eq 'DOWN') { $level = 'down' }
        $state.lastNotifiedStatus = $overall
        $state.lastNotifyAt = $now.ToString('o')
        Save-MonitorState $state
        if ($NoNotify) {
            Write-MonitorLog 'INFO' ('NoNotify 模式：跳过通知 [' + $kind + '] ' + $title)
        } else {
            $remote = @(Send-RemoteNotifications -Title $title -Body $body)
            $sentAny = $false
            foreach ($r in $remote) { if ($r.Ok) { $sentAny = $true } }
            if (-not $sentAny) {
                Write-MonitorLog 'WARN' '没有任何通知通道发送成功（微信未配置或额度用完，且未启用邮件兜底）'
            }
            Add-MonitorEvent $state 'NOTIFY' ('发送通知：' + $kind + ' / ' + $title)
            Save-MonitorState $state
            Show-LocalToast -Title $title -Text $short -Level $level
        }
        Write-Host ('[' + (Format-DtShort $now) + '] 通知：' + $kind + ' / ' + $title) -ForegroundColor Cyan
    } elseif (-not $suppressed -and ($overall -eq 'UP' -or $overall -eq 'DOWN')) {
        # 没有需要发送的通知时，静默同步已确认状态，避免下次误发“恢复/异常”
        $state.lastNotifiedStatus = $overall
    }

    if (-not [bool]$state.initialized) {
        $state.initialized = $true
        if (-not $kind) { $state.lastNotifiedStatus = $overall }
    }

    # 先写一次看板：就算后面的登录态检查很慢/卡住，页面顶部和网站状态也能每轮更新
    Write-MonitorDashboard -State $state -Now $now -Overall $overall
    Write-MonitorStatusText -State $state -Now $now -Overall $overall

    # 登录态监测（每 5 分钟一次；在保存状态前跑，方便把事件写进看板）
    if (-not $NoSessionCheck) {
        Write-Host '正在检查登录态（约 1 分钟）…' -ForegroundColor Cyan
        Invoke-SessionMonitor -Now $now -State $state
    }

    # 追加本次历史记录（放在登录态检查之后，记录里的登录态才准确）
    $sessionMarkNow = 'O'
    $sessionDisplayNow = Get-SessionDisplay
    if ([bool]$sessionDisplayNow.platformBad) { $sessionMarkNow = 'P' }
    elseif ([bool]$sessionDisplayNow.localBad) { $sessionMarkNow = 'L' }
    if ($entry404) { $sessionMarkNow = 'P' }
    Add-MonitorHistoryRecord -Mark $histMark -SessionMark $sessionMarkNow

    # 每日统计（月度可用性用）
    Update-DailyStats -Now $now -HttpMark $histMark -SessionMark $sessionMarkNow

    # 平台连续状态起点 + 睡眠/关机空档累计（跨多次睡眠累计，状态变化时重置）
    Update-PlatformRunStats -Now (Get-Date) -State $state -Overall $overall -PrevCheck $prevCheckBefore

    # 磁盘占用检查（默认 6 小时一次，超过 1GB 自动清理缓存 / 旧日志 / 旧事件）
    Invoke-MonitorCleanup -Now $now -State $state

    # 完整历史数据文件（供看板“加载完整历史”按钮使用，15 分钟更新一次）
    Write-EventHistoryBundle -Now $now

    # 看板和状态文本放到登录态检查之后生成，保证“登录后异常”能反映到页面上
    Write-MonitorDashboard -State $state -Now $now -Overall $overall
    Write-MonitorStatusText -State $state -Now $now -Overall $overall
    Write-MonitorChangelog

    Save-MonitorState $state

    # 控制台简报
    $jitter = Test-AnyJitter -State $state
    $sessionInfo = Get-SessionDisplay
    $overallLabel = Get-StatusLabel $overall
    if ($overall -eq 'UP' -and $jitter) { $overallLabel = '正常（抖动中）' }
    if ($overall -eq 'UP' -and [bool]$sessionInfo.bad) { $overallLabel = '网站正常，登录后异常' }
    Write-Host ''
    Write-Host ('==== ' + (Format-Dt $now) + ' · 整体：' + $overallLabel + ' ====') -ForegroundColor White
    foreach ($t in $targets) {
        $ts = $state.targets[[string]$t.id]
        if ($null -eq $ts) { continue }
        $s = [string]$ts.state
        $color = 'Gray'
        $label = '检测中'
        if ($s -eq 'UP') { $color = 'Green'; $label = '正常' }
        elseif ($s -eq 'DOWN') { $color = 'Red'; $label = '异常' }
        $detail = ''
        if ($s -eq 'DOWN') {
            $detail = $ts.reason + '（连续 ' + $ts.fails + ' 次失败）'
        } elseif ($s -eq 'UP' -and [int]$ts.fails -gt 0) {
            $label = '正常（抖动中）'
            $color = 'Yellow'
            $detail = '最近一次失败：' + $ts.reason
        } elseif ($s -eq 'UP') {
            $detail = 'HTTP ' + $ts.code + '  ' + $ts.ms + 'ms'
        }
        Write-Host ('  [' + $label + '] ' + $t.name + '  ' + $detail) -ForegroundColor $color
    }
    $sessionColor = 'Green'
    if ([bool]$sessionInfo.bad) { $sessionColor = 'Red' }
    elseif ([string]$sessionInfo.status -ne 'OK') { $sessionColor = 'Yellow' }
    $sessionLine = '  登录后访问综评：' + $sessionInfo.label
    if (-not [string]::IsNullOrEmpty([string]$sessionInfo.detail)) { $sessionLine = $sessionLine + '（' + $sessionInfo.detail + '）' }
    Write-Host $sessionLine -ForegroundColor $sessionColor
    Write-Host ('  看板：' + $script:P.Dashboard) -ForegroundColor DarkGray
}

# ------------------------------------------------------------------
# 加锁执行
# ------------------------------------------------------------------
function Invoke-SafeCycle {
    $lock = $null
    try {
        $lock = [System.IO.File]::Open($script:P.Lock, [System.IO.FileMode]::OpenOrCreate, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
    } catch {
        Write-MonitorLog 'INFO' '另一个监测实例正在运行，本轮跳过'
        Write-Host '另一个检测正在进行（后台任务占用），请过几秒再试。' -ForegroundColor Yellow
        return
    }
    try {
        Invoke-CheckCycle
    } catch {
        $detail = '监测出错：' + $_.Exception.ToString()
        Write-MonitorLog 'ERROR' ($detail + ' | ' + $_.ScriptStackTrace)
        Write-Host $detail -ForegroundColor Red
    } finally {
        if ($null -ne $lock) { $lock.Dispose() }
    }
}

# ------------------------------------------------------------------
# 入口
# ------------------------------------------------------------------
if ($TestEmail) {
    $title = '【邮件测试】综评平台监测'
    $body = '这是一封来自综评平台监测程序的测试邮件。' + "`n" + '如果你看到这封邮件，说明邮件兜底通道正常。'
    $r = Send-Email -Title $title -Body $body
    Write-Host ('邮件 -> ' + $r.Ok + ' (' + $r.Message + ')')
    exit 0
}

if ($TestNotify) {
    $now = Get-Date
    $title = '【监测测试】通知通道正常'
    $lines = New-Object System.Collections.Generic.List[string]
    $lines.Add('**测试时间**：' + (Format-Dt $now))
    $lines.Add('')
    $lines.Add('这是大肥鱼搭建的综评平台监测程序发来的测试消息。')
    $lines.Add('收到这条消息，说明微信推送通道已经打通；平台出故障或恢复时，你会收到正式通知。')
    $lines.Add('')
    $lines.Add('**当前各监测点**')
    $state = Read-MonitorState
    foreach ($t in @($script:Config.targets)) {
        $ts = $state.targets[[string]$t.id]
        if ($null -ne $ts) {
            $lines.Add('- ' + $t.name + '：' + (Get-StatusLabel ([string]$ts.state)) + '（HTTP ' + $ts.code + '）')
        }
    }
    $body = $lines -join "`n"
    $remote = @(Send-RemoteNotifications -Title $title -Body $body -ForceEmail)
    foreach ($r in $remote) {
        Write-Host ('  ' + $r.Channel + ' -> ' + $r.Ok + ' (' + $r.Message + ')')
    }
    $sc = Get-CfgValue $script:NotifyCfg 'serverChan' $null
    $keyEmpty = [string]::IsNullOrWhiteSpace([string](Get-CfgValue $sc 'sendKey' ''))
    if ($remote.Count -eq 0 -or $keyEmpty) {
        Write-Host 'Server酱 sendKey 为空，微信通道没发出去；其他通道结果见上。' -ForegroundColor Yellow
    } else {
        Write-Host '注意：Server酱 免费额度每天 5 条，这条测试消息会占用 1 条。' -ForegroundColor Yellow
    }
    Show-LocalToast -Title $title -Text '如果你看到这个弹窗，本机通知正常。' -Level 'info'

    # 配置好推送后跑一次本脚本：把“已通知状态”清空，
    # 这样下一轮定时检测会把平台当前状态重新推送一次（哪怕状态没变化）。
    try {
        if (Test-Path -LiteralPath $script:P.State) {
            $state.lastNotifiedStatus = ''
            Save-MonitorState $state
            Write-Host '已重置通知状态：下一轮检测会把当前平台状态重新推送一次。' -ForegroundColor Cyan
        }
    } catch { }
    exit 0
}

if ($Loop) {
    $sec = $LoopSeconds
    if ($sec -le 0) { $sec = [int](Get-CfgValue $script:Config 'intervalMinutes' 2) * 60 }
    while ($true) {
        Invoke-SafeCycle
        Start-Sleep -Seconds $sec
    }
} else {
    Invoke-SafeCycle
}
