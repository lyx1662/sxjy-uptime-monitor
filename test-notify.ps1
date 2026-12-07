#Requires -Version 5.1
<#
    测试通知通道：用 config.json 里配置的 Server酱 / PushPlus 发一条测试消息，
    同时弹一个本机通知。配置好 sendKey 之后先跑这个验证。
    用法：pwsh -NoProfile -ExecutionPolicy Bypass -File .\test-notify.ps1
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
& (Join-Path $PSScriptRoot 'monitor.ps1') -TestNotify
