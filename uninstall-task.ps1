#Requires -Version 5.1
<#
    卸载 Windows 计划任务：停止自动监测
    用法：pwsh -NoProfile -ExecutionPolicy Bypass -File .\uninstall-task.ps1
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$taskName = 'SXJY-Monitor-Beta'

if (Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue) {
    Unregister-ScheduledTask -TaskName $taskName -Confirm:$false
    Write-Host ('已删除计划任务：' + $taskName) -ForegroundColor Green
} else {
    Write-Host ('没有找到计划任务：' + $taskName) -ForegroundColor Yellow
}

$vbsPath = Join-Path $PSScriptRoot 'run-hidden.vbs'
if (Test-Path -LiteralPath $vbsPath) {
    Remove-Item -LiteralPath $vbsPath -Force -ErrorAction SilentlyContinue
    Write-Host '已删除 run-hidden.vbs' -ForegroundColor Green
}

Write-Host '自动监测已停止（历史日志和看板文件保留）喵。' -ForegroundColor Green
