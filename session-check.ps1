#Requires -Version 5.1
<#
    登录态检查：用已登录的独立 Chrome 配置，模拟“点高中综评专用入口”，
    看最终是进入应用、被扔到“未授权”页、还是掉登录。
    用法：pwsh -NoProfile -ExecutionPolicy Bypass -File .\session-check.ps1 [-Json]
    结果 JSON: { status: OK|NOAUTH|EXPIRED|ERROR, href, detail, checkedAt }
#>
[CmdletBinding()]
param([switch]$Json)

$ErrorActionPreference = 'Stop'
$root = $PSScriptRoot
$stateDir = Join-Path $root 'state'
if (-not (Test-Path -LiteralPath $stateDir)) { New-Item -ItemType Directory -Path $stateDir -Force | Out-Null }
$profileDir = Join-Path $root 'browser-profile'
$port = 9239

function Clear-StaleCheckChrome {
    param([string]$ProfileDir, [int]$Port)
    for ($i = 0; $i -lt 3; $i++) {
        $found = $false
        try {
            Get-CimInstance Win32_Process -Filter "Name='chrome.exe'" -ErrorAction SilentlyContinue |
                Where-Object {
                    $_.CommandLine -and
                    $_.CommandLine.Contains($ProfileDir) -and
                    ($_.CommandLine.Contains('--headless=new') -or $_.CommandLine.Contains("--remote-debugging-port=$Port"))
                } |
                ForEach-Object {
                    $found = $true
                    try { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue } catch { }
                }
        } catch { }
        try {
            $conn = Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue
            if ($null -ne $conn) {
                $found = $true
                $conn | ForEach-Object { try { Stop-Process -Id $_.OwningProcess -Force -ErrorAction SilentlyContinue } catch { } }
            }
        } catch { }
        if (-not $found) { break }
        Start-Sleep -Seconds 1
    }
}

function Write-Out {
    param([string]$Status, [string]$Detail, [string]$Href, [int]$ExitCode)
    $result = [pscustomobject]@{
        status    = $Status
        detail    = $Detail
        href      = $Href
        checkedAt = (Get-Date).ToString('o')
    }
    if ($Json) {
        $result | ConvertTo-Json -Compress
    } else {
        Write-Host ''
        $color = 'Yellow'
        if ($Status -eq 'OK') { $color = 'Green' }
        elseif ($Status -eq 'NOAUTH') { $color = 'Red' }
        Write-Host ('结果：' + $Status + '  ' + $Detail) -ForegroundColor $color
        if ($Href) { Write-Host ('最终页面：' + $Href) }
    }
    if ($Status -eq 'OK' -and -not $Json) {
        # 手动测试登录态成功后，顺手把状态写回并刷新看板
        try {
            $ssPath = Join-Path $stateDir 'session-state.json'
            $ss = $null
            if (Test-Path -LiteralPath $ssPath) {
                try { $ss = Get-Content -LiteralPath $ssPath -Raw -Encoding UTF8 | ConvertFrom-Json } catch { $ss = $null }
            }
            if ($null -eq $ss) {
                $ss = [pscustomobject]@{ lastCheck = ''; status = ''; cat = ''; count = 0; lastNotifiedCat = ''; lastNotifyAt = ''; detail = ''; href = '' }
            }
            foreach ($n in @('lastCheck', 'status', 'cat', 'count', 'lastNotifiedCat', 'lastNotifyAt', 'detail', 'href')) {
                if ($null -eq $ss.PSObject.Properties[$n]) { $ss | Add-Member -NotePropertyName $n -NotePropertyValue '' }
            }
            $ss.lastCheck = (Get-Date).ToString('o')
            $ss.status = 'OK'
            $ss.cat = 'OK'
            $ss.count = 1
            $ss.detail = '登录后被正常放行进入综评应用。'
            $ss.href = $Href
            $ss | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $ssPath -Encoding UTF8
        } catch { }
        try {
            & pwsh -NoProfile -ExecutionPolicy Bypass -File (Join-Path $root 'monitor.ps1') -NoSessionCheck -NoNotify 2>$null | Out-Null
        } catch { }
    }
    exit $ExitCode
}

# 防止两个登录态检查同时跑（Chrome 同一配置不能双开）
$lockPath = Join-Path $stateDir 'session-check.lock'
$lock = $null
try {
    $lock = [System.IO.File]::Open($lockPath, [System.IO.FileMode]::OpenOrCreate, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
} catch {
    $deadline = (Get-Date).AddSeconds(100)
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Seconds 2
        try {
            $lock = [System.IO.File]::Open($lockPath, [System.IO.FileMode]::OpenOrCreate, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
            break
        } catch { }
    }
    if ($null -eq $lock) {
        Write-Out -Status 'ERROR' -Detail '另一个登录态检查正在进行，请稍后几秒再试。' -Href '' -ExitCode 4
    }
}
if (-not (Test-Path -LiteralPath $profileDir)) {
    Write-Out -Status 'EXPIRED' -Detail '还没有登录会话：请先双击“更新登录会话.cmd”登录一次。' -Href '' -ExitCode 2
}

$chrome = $null
foreach ($c in @(
    "$env:ProgramFiles\Google\Chrome\Application\chrome.exe",
    "${env:ProgramFiles(x86)}\Google\Chrome\Application\chrome.exe",
    "$env:LOCALAPPDATA\Google\Chrome\Application\chrome.exe",
    "$env:ProgramFiles\Microsoft\Edge\Application\msedge.exe",
    "${env:ProgramFiles(x86)}\Microsoft\Edge\Application\msedge.exe"
)) { if (Test-Path -LiteralPath $c) { $chrome = $c; break } }
if (-not $chrome) { Write-Out -Status 'ERROR' -Detail '找不到 Chrome/Edge' -Href '' -ExitCode 4 }

$node = Get-Command node -ErrorAction SilentlyContinue
if (-not $node) { Write-Out -Status 'ERROR' -Detail '找不到 node' -Href '' -ExitCode 4 }

$nodeScript = Join-Path $root 'browser-session-check.js'
$outFile = Join-Path $stateDir '_session-check.json'
if (Test-Path -LiteralPath $outFile) { Remove-Item -LiteralPath $outFile -Force }

# 登录态检查默认只检查“现有会话还能不能打开填报页”，不主动清空综评应用会话，
# 避免每 6 分钟重新走 SSO、反而自己触发官方的登录人数限制。
$env:SKIP_FRESH_HANDOFF = '1'

Clear-StaleCheckChrome -ProfileDir $profileDir -Port $port
if (-not $Json) { Write-Host '正在启动 Chrome 检查登录态（大约需要 1 分钟，请稍候）…' -ForegroundColor Cyan }
$proc = $null
try {
    $chromeOut = Join-Path $stateDir '_chrome-out.log'
    $chromeErr = Join-Path $stateDir '_chrome-err.log'
    $proc = Start-Process -FilePath $chrome -ArgumentList @(
        '--headless=new',
        "--remote-debugging-port=$port",
        "--user-data-dir=$profileDir",
        '--no-first-run',
        '--disable-gpu',
        '--disable-logging',
        'https://sxsjyggfw.cn/user/index'
    ) -PassThru -WindowStyle Hidden -RedirectStandardOutput $chromeOut -RedirectStandardError $chromeErr

    Start-Sleep -Seconds 2
    $page = $null
    $nodeOut = Join-Path $stateDir '_node-out.log'
    $nodeErr = Join-Path $stateDir '_node-err.log'
    for ($try = 1; $try -le 3; $try++) {
        if (Test-Path -LiteralPath $outFile) { Remove-Item -LiteralPath $outFile -Force -ErrorAction SilentlyContinue }
        $nodeProc = Start-Process -FilePath $node.Source -ArgumentList @($nodeScript, $port, $outFile) -PassThru -WindowStyle Hidden -RedirectStandardOutput $nodeOut -RedirectStandardError $nodeErr
        $exited = $nodeProc.WaitForExit(90000)
        if (-not $exited) {
            try { taskkill /PID $nodeProc.Id /T /F 2>$null | Out-Null } catch { }
            try { Stop-Process -Id $nodeProc.Id -Force -ErrorAction SilentlyContinue } catch { }
        }
        if (Test-Path -LiteralPath $outFile) {
            $candidate = Get-Content -LiteralPath $outFile -Raw -Encoding UTF8 | ConvertFrom-Json
            $page = $candidate
            if ([string]$candidate.status -eq 'OK') { break }
        }
        if ($try -lt 3) { Start-Sleep -Seconds 5 }
    }
    if ($null -eq $page) {
        Write-Out -Status 'ERROR' -Detail '登录态检查没有返回结果（Chrome 可能没起来）' -Href '' -ExitCode 4
    }
} finally {
    if ($null -ne $proc) { try { taskkill /PID $proc.Id /T /F 2>$null | Out-Null } catch { } }
    Clear-StaleCheckChrome -ProfileDir $profileDir -Port $port
    # 清理可能残留的、使用本监测配置的 Chrome 子进程
    try {
        Get-CimInstance Win32_Process -Filter "Name='chrome.exe'" -ErrorAction SilentlyContinue |
            Where-Object { $_.CommandLine -and $_.CommandLine.Contains($profileDir) } |
            ForEach-Object { try { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue } catch { } }
    } catch { }
    if (Test-Path -LiteralPath $outFile) { Remove-Item -LiteralPath $outFile -Force -ErrorAction SilentlyContinue }
    Remove-Item Env:\SKIP_FRESH_HANDOFF -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath (Join-Path $stateDir '_chrome-out.log'), (Join-Path $stateDir '_chrome-err.log') -Force -ErrorAction SilentlyContinue
    if ($null -ne $lock) { try { $lock.Dispose() } catch { } }
}

$href = [string]$page.href
$text = [string]$page.text

if ([string]::IsNullOrWhiteSpace($href) -or $href -eq 'about:blank' -or [string]::IsNullOrWhiteSpace($text)) {
    Write-Out -Status 'ERROR' -Detail 'Chrome 页面没有加载出来（工具问题，未计入平台状态）。' -Href $href -ExitCode 4
}

if ($text -match '当前登录人数较多|系统繁忙|暂时无法进入|错峰填报|请稍后再试|访问人数较多') {
    Write-Out -Status 'BUSY' -Detail '平台当前登录人数较多（系统繁忙 / 限流），暂时无法进入综评应用。' -Href $href -ExitCode 3
}
if ($href -match 'accountInfoNoAuth' -or $text -match '未被授权') {
    Write-Out -Status 'NOAUTH' -Detail '平台把登录后的请求扔到了“该账号未被授权访问本应用”页面。' -Href $href -ExitCode 3
}
if ($text -match '密码登录|短信登录' -or $href -match '/user/elogin') {
    Write-Out -Status 'EXPIRED' -Detail '登录会话已失效，需要重新双击“更新登录会话.cmd”。' -Href $href -ExitCode 2
}
if ($text -match '404|页面不存在|页面未找到|Not Found|访问的页面不存在') {
    Write-Out -Status 'ERROR' -Detail '返回了 404 页面（平台接口 / 页面异常）。' -Href $href -ExitCode 4
}
if ($text -match 'SORRY|对不起，出错|有错误发生|出错了|抱歉，您要访问的页面目前无法访问|nginx') {
    Write-Out -Status 'ERROR' -Detail '综评应用返回了官方错误页（页面提示出错），后端可能正在故障。' -Href $href -ExitCode 4
}
if ($href -match 'DoSamlSso' -or $href -match '/user/forward') {
    Write-Out -Status 'ERROR' -Detail '单点登录流程没有走完（停在跳转页）。' -Href $href -ExitCode 4
}
$hasAppContent = $text -match '填报进度|系统导航|通知公告|写实记录|学生照片上传|档案查看|待办事项|结果公示|选科情况|公示确认'
if ($href -match '^https?://zhszpj\.sxsjyggfw\.cn/zhszpj/' -and $hasAppContent) {
    Write-Out -Status 'OK' -Detail '登录后被正常放行进入综评应用。' -Href $href -ExitCode 0
}
if ($text -match '停机升级|系统升级|系统维护|停机维护|维护期间|暂停服务|系统停机|暂时无法访问') {
    Write-Out -Status 'MAINTENANCE' -Detail '官方平台正在停机/系统维护，暂时无法访问综评应用。' -Href $href -ExitCode 3
}
if ($href -match '^https?://zhszpj\.sxsjyggfw\.cn/zhszpj/' -or $text -match '综合素质评价') {
    Write-Out -Status 'OK' -Detail '登录后被正常放行进入综评应用。' -Href $href -ExitCode 0
}
Write-Out -Status 'ERROR' -Detail '返回了没见过的页面。' -Href $href -ExitCode 4
