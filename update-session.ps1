#Requires -Version 5.1
<#
    更新登录会话（简化版）：
    1) 用独立 Chrome 配置打开平台登录页
    2) 你在窗口里正常登录（身份证号+密码+验证码）
    3) 回到本窗口按回车，登录状态会自动保存在独立配置里
    不需要 F12，不需要复制任何东西，也不会保存你的密码。
    用法：双击 更新登录会话.cmd
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$root = $PSScriptRoot
$profileDir = Join-Path $root 'browser-profile'
if (-not (Test-Path -LiteralPath $profileDir)) { New-Item -ItemType Directory -Path $profileDir -Force | Out-Null }

$chrome = $null
foreach ($c in @(
    "$env:ProgramFiles\Google\Chrome\Application\chrome.exe",
    "${env:ProgramFiles(x86)}\Google\Chrome\Application\chrome.exe",
    "$env:LOCALAPPDATA\Google\Chrome\Application\chrome.exe",
    "$env:ProgramFiles\Microsoft\Edge\Application\msedge.exe",
    "${env:ProgramFiles(x86)}\Microsoft\Edge\Application\msedge.exe"
)) { if (Test-Path -LiteralPath $c) { $chrome = $c; break } }
if (-not $chrome) { Write-Host '没有找到 Chrome 或 Edge，请先安装 Chrome。' -ForegroundColor Red; exit 1 }

# 如果后台正在做登录态检查，等它结束再打开浏览器，避免 Chrome 配置被占用
$lockPath = Join-Path $root 'state\session-check.lock'
$sessionLock = $null
$loginOk = $false
$deadline = (Get-Date).AddSeconds(120)
while ((Get-Date) -lt $deadline) {
    try {
        $sessionLock = [System.IO.File]::Open($lockPath, [System.IO.FileMode]::OpenOrCreate, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
        break
    } catch {
        Write-Host '后台正在检查登录态，稍等一下…' -ForegroundColor Yellow
        Start-Sleep -Seconds 3
    }
}

Write-Host '==============================================' -ForegroundColor Cyan
Write-Host '  更新登录会话（只需登录一次）' -ForegroundColor Cyan
Write-Host '==============================================' -ForegroundColor Cyan
Write-Host (' Chrome : ' + $chrome)
Write-Host ''

$proc = Start-Process -FilePath $chrome -ArgumentList @(
    "--user-data-dir=$profileDir",
    '--no-first-run',
    '--no-default-browser-check',
    '--remote-debugging-port=9226',
    'https://sxsjyggfw.cn/wwwroot/sxedu/index.shtml'
) -PassThru

try {
    Write-Host '会弹出一个新的 Chrome 窗口（独立配置，不影响你平时的浏览器）。' -ForegroundColor Yellow
    Write-Host '请在弹出的窗口里正常登录：输入身份证号、密码、验证码。' -ForegroundColor Yellow
    Write-Host '登录成功、能看到右上角你的名字之后，回到这个窗口。' -ForegroundColor Yellow
    Write-Host ''
    Read-Host '登录好了以后，按回车保存登录状态'

    Start-Sleep -Seconds 3
    # 把登录 Cookie 额外保存一份，防止 Chrome 被关闭后“会话 Cookie”丢失
    try {
        $node = Get-Command node -ErrorAction SilentlyContinue
        if ($node) {
            $stateDir = Join-Path $root 'state'
            if (-not (Test-Path -LiteralPath $stateDir)) { New-Item -ItemType Directory -Path $stateDir -Force | Out-Null }
            $outFile = Join-Path $stateDir 'session-cookies.json'
            $capOut = & $node.Source (Join-Path $root 'capture-cookies.js') 9226 $outFile 2>$null | Out-String
            if (Test-Path -LiteralPath $outFile) {
                Write-Host '登录 Cookie 和本地令牌已额外保存，监测会更稳。' -ForegroundColor Green
                if ($capOut -match '"ok":true') { $loginOk = $true; Write-Host '登录态自检：正常 ✅' -ForegroundColor Green }
                elseif ($capOut -match '"ok":false') { Write-Host '登录态自检：异常 ⚠️（平台可能又在抽风，稍后监测会继续检查）' -ForegroundColor Yellow }
            }
        }
    } catch { }

    Write-Host ''
    Write-Host '登录状态已保存在独立 Chrome 配置里，后台监测会直接使用它。' -ForegroundColor Green
    Write-Host '如果以后收到“登录会话失效”的提醒，再运行一次本工具即可。' -ForegroundColor Green
} finally {
    try { taskkill /PID $proc.Id /T /F 2>$null | Out-Null } catch { }
    # 清理可能残留的、使用本监测配置的 Chrome 子进程
    try {
        Get-CimInstance Win32_Process -Filter "Name='chrome.exe'" -ErrorAction SilentlyContinue |
            Where-Object { $_.CommandLine -and $_.CommandLine.Contains($profileDir) } |
            ForEach-Object { try { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue } catch { } }
    } catch { }
    if ($null -ne $sessionLock) { try { $sessionLock.Dispose() } catch { } }
}

if ($loginOk) {
    # 登录成功后立刻把“登录态正常”写进 session-state，并刷新看板，
    # 不用等下一次 5 分钟登录态检查，避免看板一直显示旧的“登录会话失效”。
    try {
        $ssPath = Join-Path $root 'state\session-state.json'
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
        $ss.href = 'https://zhszpj.sxsjyggfw.cn/zhszpj/web/index/yhIndex.htm'
        $ss | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $ssPath -Encoding UTF8
    } catch { }

    try {
        $monitorScript = Join-Path $root 'monitor.ps1'
        $dashFile = Join-Path $root 'dashboard.html'
        $before = $null
        if (Test-Path -LiteralPath $dashFile) { $before = (Get-Item -LiteralPath $dashFile).LastWriteTime }
        & pwsh -NoProfile -ExecutionPolicy Bypass -File $monitorScript -NoSessionCheck -NoNotify 2>$null | Out-Null
        Start-Sleep -Seconds 3
        $after = $null
        if (Test-Path -LiteralPath $dashFile) { $after = (Get-Item -LiteralPath $dashFile).LastWriteTime }
        if ($null -eq $before -or $null -eq $after -or $after -le $before) {
            # 可能和后台计划任务撞锁了，等几秒再刷一次
            Start-Sleep -Seconds 5
            & pwsh -NoProfile -ExecutionPolicy Bypass -File $monitorScript -NoSessionCheck -NoNotify 2>$null | Out-Null
        }
        Write-Host '看板已同步刷新，打开或刷新看板即可看到正常状态。' -ForegroundColor Green
    } catch { }
}

Write-Host ''
Read-Host '按回车关闭本窗口'
