#Requires -Version 5.1
<#
    安装 Windows 计划任务：每 N 分钟运行一次 monitor.ps1（隐藏窗口）
    用法：右键“使用 PowerShell 运行”，或在终端执行：
        pwsh -NoProfile -ExecutionPolicy Bypass -File .\install-task.ps1
    可选参数：-IntervalMinutes 2
#>
[CmdletBinding()]
param(
    [int]$IntervalMinutes = 0
)

$ErrorActionPreference = 'Stop'
$root = $PSScriptRoot
$taskName = 'SXJY-Monitor-Beta'

# 读取配置里的检测间隔
$configPath = Join-Path $root 'config.json'
if (Test-Path -LiteralPath $configPath) {
    try {
        $cfg = Get-Content -LiteralPath $configPath -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($IntervalMinutes -le 0) { $IntervalMinutes = [int]$cfg.intervalMinutes }
    } catch { }
}
if ($IntervalMinutes -le 0) { $IntervalMinutes = 2 }
if ($IntervalMinutes -lt 1) { $IntervalMinutes = 1 }

# 找 PowerShell 可执行文件
$pwshPath = $null
$cmd = Get-Command pwsh.exe -ErrorAction SilentlyContinue
if ($cmd) { $pwshPath = $cmd.Source }
if (-not $pwshPath -or -not (Test-Path -LiteralPath $pwshPath)) {
    $pwshPath = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
}

# 生成隐藏启动脚本
$vbsPath = Join-Path $root 'run-hidden.vbs'
$vbs = @"
Set sh = CreateObject("WScript.Shell")
sh.Run """$pwshPath"" -NoProfile -Sta -ExecutionPolicy Bypass -WindowStyle Hidden -File ""$root\monitor.ps1""", 0, False
"@
[System.IO.File]::WriteAllText($vbsPath, $vbs, [System.Text.Encoding]::ASCII)

Write-Host '=============================================' -ForegroundColor Cyan
Write-Host ' 综评平台监测 · 安装 Windows 计划任务' -ForegroundColor Cyan
Write-Host '=============================================' -ForegroundColor Cyan
Write-Host (' PowerShell : ' + $pwshPath)
Write-Host (' 监测程序   : ' + (Join-Path $root 'monitor.ps1'))
Write-Host (' 检测间隔   : 每 ' + $IntervalMinutes + ' 分钟')
Write-Host ''

$trigger = New-ScheduledTaskTrigger -Once -At ((Get-Date).AddMinutes(1)) `
    -RepetitionInterval (New-TimeSpan -Minutes $IntervalMinutes) `
    -RepetitionDuration (New-TimeSpan -Days 3650)
$action = New-ScheduledTaskAction -Execute 'wscript.exe' -Argument ('"' + $vbsPath + '"')
$settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
    -StartWhenAvailable -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Minutes 10)

$registered = $false
try {
    Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $trigger -Settings $settings `
        -Description '山西省教育公共服务平台可用性监测（大肥鱼）' -Force | Out-Null
    $registered = $true
} catch {
    Write-Host ('Register-ScheduledTask 失败：' + $_.Exception.Message) -ForegroundColor Yellow
    Write-Host '尝试用 schtasks.exe 方式注册…' -ForegroundColor Yellow
    $tr = 'wscript.exe "' + $vbsPath + '"'
    $out = & schtasks.exe /Create /TN $taskName /TR $tr /SC MINUTE /MO $IntervalMinutes /F 2>&1
    if ($LASTEXITCODE -eq 0) { $registered = $true } else { Write-Host ($out -join "`n") -ForegroundColor Red }
}

if (-not $registered) {
    Write-Host ''
    Write-Host '计划任务注册失败。可以改用“启动文件夹”方式：' -ForegroundColor Yellow
    Write-Host '  1) 按 Win+R，输入 shell:startup 回车' -ForegroundColor Yellow
    Write-Host ('  2) 把下面这个快捷方式放进启动文件夹：' + $vbsPath) -ForegroundColor Yellow
    exit 1
}

Write-Host '计划任务已注册：' -ForegroundColor Green
try {
    $info = Get-ScheduledTask -TaskName $taskName | Get-ScheduledTaskInfo
    Write-Host ('  下次运行：' + $info.NextRunTime)
    Write-Host ('  上次运行：' + $info.LastRunTime)
} catch { }

# 立即跑一次，验证状态
Start-ScheduledTask -TaskName $taskName
Write-Host ''
Write-Host '已触发一次检测，等待 15 秒后查看状态…' -ForegroundColor Cyan
Start-Sleep -Seconds 15

$statePath = Join-Path $root 'state\state.json'
if (Test-Path -LiteralPath $statePath) {
    Write-Host (' 状态文件已生成：' + $statePath) -ForegroundColor Green
} else {
    Write-Host ' 还没看到状态文件，可能第一次检测还在跑，稍等 1~2 分钟再打开看板。' -ForegroundColor Yellow
}

Write-Host ''
Write-Host (' 看板文件：' + (Join-Path $root 'dashboard.html')) -ForegroundColor Green
Write-Host (' 状态文本：' + (Join-Path $root 'status.txt')) -ForegroundColor Green
Write-Host ' 完成。' -ForegroundColor Green
