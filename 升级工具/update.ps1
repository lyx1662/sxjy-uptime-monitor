#Requires -Version 7.0
<#
    普通用户一键更新工具
    - 默认从 GitHub 最新正式版（Latest）检查并更新
    - 更新时保留 config.json / state / logs / browser-profile 等数据
    - 更新前自动备份程序文件，更新后自检，失败自动回滚
    - 网络不通时支持“手动选择已下载的 ZIP”
#>
[CmdletBinding()]
param(
    [switch]$CheckOnly,
    [switch]$AllowDowngrade,
    [string]$ZipPath = '',
    [string]$Mirror = '',
    [switch]$NoTaskRestart,
    [switch]$NoTaskControl,
    [switch]$NoSelfTest,
    [switch]$Force
)

$ErrorActionPreference = 'Stop'
$scriptDir = $PSScriptRoot
$root = Split-Path -Parent $scriptDir
$repo = 'lyx1662/sxjy-uptime-monitor'
$apiUrl = "https://api.github.com/repos/$repo/releases/latest"
$versionFile = Join-Path $root 'version.json'
$configFile = Join-Path $root 'config.json'
$backupRoot = Join-Path $root 'backup'
$logDir = Join-Path $root 'logs'
$dataExclude = @('config.json', 'state', 'logs', 'browser-profile', 'backup', 'dashboard.html', 'changelog.html', 'events-history.js', 'status.txt', '.monitor.lock', '升级工具')

if (-not (Test-Path -LiteralPath $logDir)) { New-Item -ItemType Directory -Path $logDir -Force | Out-Null }
$logFile = Join-Path $logDir ('update-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '.log')

function Write-Log {
    param([string]$Text)
    try { [System.IO.File]::AppendAllText($script:logFile, '[' + (Get-Date -Format 'HH:mm:ss') + '] ' + $Text + "`r`n", [System.Text.UTF8Encoding]::new($false)) } catch { }
}
function Write-Info { param([string]$Text) Write-Host $Text -ForegroundColor Cyan; Write-Log $Text }
function Write-Ok { param([string]$Text) Write-Host $Text -ForegroundColor Green; Write-Log $Text }
function Write-Warn2 { param([string]$Text) Write-Host $Text -ForegroundColor Yellow; Write-Log ('WARN ' + $Text) }
function Write-Err2 { param([string]$Text) Write-Host $Text -ForegroundColor Red; Write-Log ('ERROR ' + $Text) }

function Get-VersionInfo {
    param([string]$Path = $versionFile)
    if (-not (Test-Path -LiteralPath $Path)) { throw '找不到 version.json，请在项目根目录运行升级工具。' }
    $v = Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json
    $b = ''
    if ($null -ne $v.PSObject.Properties['build']) { $b = [string]$v.build }
    return [pscustomobject]@{ Version = [string]$v.version; Build = $b.Trim() }
}
function Get-LocalVersion {
    return (Get-VersionInfo).Version
}
function Format-BuildLabel {
    param([string]$Build)
    if ([string]::IsNullOrWhiteSpace($Build)) { return '' }
    return ('（配置号 ' + $Build + '）')
}
function Test-IsNewerPackage {
    param([string]$LocalVersion, [string]$LocalBuild, [string]$PkgVersion, [string]$PkgBuild)
    $ls = Convert-SemVer $LocalVersion
    $ps = Convert-SemVer $PkgVersion
    if ($ps -gt $ls) { return $true }
    if ($ps -lt $ls) { return $false }
    # 版本号相同：按配置号（日期时间）判断同版本热更新
    if ([string]::IsNullOrWhiteSpace($PkgBuild)) { return $false }
    if ([string]::IsNullOrWhiteSpace($LocalBuild)) { return $true }
    $lb = [long]0
    $pb = [long]0
    if ([long]::TryParse($LocalBuild, [ref]$lb) -and [long]::TryParse($PkgBuild, [ref]$pb)) {
        return ($pb -gt $lb)
    }
    return ([string]$PkgBuild -gt [string]$LocalBuild)
}
function Convert-SemVer {
    param([string]$Text)
    $s = $Text.Trim()
    $s = $s -replace '^v', ''
    $s = $s -replace '-.*$', ''
    $parts = @($s.Split('.') | Where-Object { $_ -ne '' })
    while ($parts.Count -lt 3) { $parts += '0' }
    return [version]($parts -join '.')
}
function Get-LatestRelease {
    $headers = @{ 'User-Agent' = 'sxjy-monitor-updater'; 'Accept' = 'application/vnd.github+json' }
    return Invoke-RestMethod -Uri $apiUrl -Headers $headers -TimeoutSec 25
}
function Resolve-ZipUrl {
    param([string]$Url)
    $prefix = $Mirror
    if ([string]::IsNullOrWhiteSpace($prefix) -and (Test-Path -LiteralPath $configFile)) {
        try {
            $cfg = Get-Content -LiteralPath $configFile -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($null -ne $cfg.update) { $prefix = [string]$cfg.update.mirror }
        } catch { }
    }
    if (-not [string]::IsNullOrWhiteSpace($prefix)) {
        return ($prefix.TrimEnd('/') + '/' + $Url)
    }
    return $Url
}
function Download-File {
    param([string]$Url, [string]$Dest)
    Write-Info ('正在下载：' + $Url)
    Invoke-WebRequest -Uri $Url -OutFile $Dest -Headers @{ 'User-Agent' = 'sxjy-monitor-updater' } -TimeoutSec 180
}
function Select-ManualZip {
    try {
        Add-Type -AssemblyName System.Windows.Forms -ErrorAction Stop
        $dlg = New-Object System.Windows.Forms.OpenFileDialog
        $dlg.Title = '请选择已经下载好的新版 ZIP 文件'
        $dlg.Filter = 'ZIP 压缩包 (*.zip)|*.zip|所有文件 (*.*)|*.*'
        if ($dlg.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) { return $dlg.FileName }
    } catch { }
    $p = Read-Host '请输入新版 ZIP 的完整路径（直接回车取消）'
    if (-not [string]::IsNullOrWhiteSpace($p) -and (Test-Path -LiteralPath $p)) { return $p }
    return $null
}
function Expand-Package {
    param([string]$Zip, [string]$TempDir)
    if (Test-Path -LiteralPath $TempDir) { Remove-Item -LiteralPath $TempDir -Recurse -Force }
    New-Item -ItemType Directory -Path $TempDir -Force | Out-Null
    Expand-Archive -LiteralPath $Zip -DestinationPath $TempDir -Force
    $cand = @(Get-ChildItem -LiteralPath $TempDir -Recurse -File -Filter 'version.json' -ErrorAction SilentlyContinue |
        Where-Object { Test-Path -LiteralPath (Join-Path $_.DirectoryName 'monitor.ps1') })
    if ($cand.Count -eq 0) { throw '压缩包里找不到项目文件（version.json + monitor.ps1）。' }
    return $cand[0].DirectoryName
}
function Copy-ProgramTree {
    param([string]$Source, [string]$Dest)
    if (-not (Test-Path -LiteralPath $Dest)) { New-Item -ItemType Directory -Path $Dest -Force | Out-Null }
    foreach ($item in @(Get-ChildItem -LiteralPath $Source -Force)) {
        if ($dataExclude -contains $item.Name) { continue }
        Copy-Item -LiteralPath $item.FullName -Destination (Join-Path $Dest $item.Name) -Recurse -Force
    }
}
function Get-TaskName {
    param([string]$Version)
    if ($Version -match 'beta') { return 'SXJY-Monitor-Beta' }
    return 'SXJY-Monitor'
}
function Stop-MonitorTask {
    param([string]$TaskName)
    try {
        $t = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
        if ($null -eq $t) { return $false }
        if ([string]$t.State -ne 'Disabled') { try { Stop-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue } catch { } }
        return $true
    } catch { return $false }
}
function Start-MonitorTask {
    param([string]$TaskName)
    try { Start-ScheduledTask -TaskName $TaskName -ErrorAction Stop; return $true } catch { return $false }
}
function Invoke-SelfTest {
    $monitor = Join-Path $root 'monitor.ps1'
    if (-not (Test-Path -LiteralPath $monitor)) { throw '更新后缺少 monitor.ps1。' }
    $pwsh = (Get-Command pwsh.exe -ErrorAction SilentlyContinue).Source
    if (-not $pwsh) { throw '找不到 pwsh.exe。' }
    Write-Info '正在做更新后自检（不通知、不检查登录态）…'
    $p = Start-Process -FilePath $pwsh -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $monitor, '-NoSessionCheck', '-NoNotify') -Wait -PassThru -NoNewWindow
    if ($p.ExitCode -ne 0) { throw ('自检失败，monitor.ps1 退出码 ' + $p.ExitCode) }
    if (-not (Test-Path -LiteralPath (Join-Path $root 'dashboard.html'))) { throw '自检失败：没有生成 dashboard.html。' }
}

function Main {
    $localInfo = Get-VersionInfo
    $localVersion = $localInfo.Version
    $localBuild = $localInfo.Build
    Write-Info ('当前本地版本：' + $localVersion + (Format-BuildLabel $localBuild))

    # 优先使用放在升级工具目录/项目根目录的离线更新包，完全不需要联网
    if ([string]::IsNullOrWhiteSpace($ZipPath)) {
        $autoZipCandidates = @(
            (Join-Path $scriptDir '新版.zip'),
            (Join-Path $scriptDir '更新包.zip'),
            (Join-Path $scriptDir 'update.zip'),
            (Join-Path $root '新版.zip'),
            (Join-Path $root '更新包.zip'),
            (Join-Path $root 'update.zip')
        )
        foreach ($candidate in $autoZipCandidates) {
            if (Test-Path -LiteralPath $candidate) {
                $ZipPath = $candidate
                Write-Info ('发现离线更新包，将直接使用：' + $candidate)
                break
            }
        }
    }

    $targetVersion = ''
    $zipToUse = ''
    $release = $null

    if (-not [string]::IsNullOrWhiteSpace($ZipPath)) {
        $zipToUse = (Resolve-Path -LiteralPath $ZipPath -ErrorAction Stop).Path
        Write-Info ('使用手动指定的 ZIP：' + $zipToUse)
    } else {
        try {
            $release = Get-LatestRelease
            $targetVersion = [string]$release.tag_name
            Write-Ok ('GitHub 最新正式版：' + $targetVersion + '  ' + [string]$release.name)
        } catch {
            Write-Warn2 ('连接 GitHub 失败：' + $_.Exception.Message)
            Write-Warn2 '可能是网络或代理问题，可以手动下载新版 ZIP 后继续。'
            if ($CheckOnly) { return }
            $choice = Read-Host '是否手动选择已下载的 ZIP？(Y/n)'
            if ($choice -match '^[Nn]') { Write-Info '已取消更新。'; return }
            $manual = Select-ManualZip
            if ($null -eq $manual) { Write-Warn2 '没有选择 ZIP，已取消。'; return }
            $zipToUse = $manual
        }
    }

    $tempDir = Join-Path $env:TEMP ('sxjy-update-' + [guid]::NewGuid().ToString('N'))
    try {
        if ($zipToUse -eq '' -and $null -ne $release) {
            $targetVersion = [string]$release.tag_name
            Write-Host ''
            if (-not [string]::IsNullOrWhiteSpace([string]$release.body)) {
                Write-Host '更新说明（节选）：' -ForegroundColor Cyan
                $bodyLines = @(([string]$release.body) -split "`n" | Select-Object -First 18)
                foreach ($line in $bodyLines) { Write-Host ('  ' + $line) }
                Write-Host ''
            }
            $zipUrl = Resolve-ZipUrl -Url ([string]$release.zipball_url)
            $zipToUse = Join-Path $tempDir 'release.zip'
            New-Item -ItemType Directory -Path $tempDir -Force | Out-Null
            try {
                Download-File -Url $zipUrl -Dest $zipToUse
            } catch {
                Write-Warn2 ('下载失败：' + $_.Exception.Message)
                $choice = Read-Host '是否改为手动选择已下载的 ZIP？(Y/n)'
                if ($choice -match '^[Nn]') { throw '下载失败，已取消。' }
                $manual = Select-ManualZip
                if ($null -eq $manual) { throw '没有选择 ZIP，已取消。' }
                $zipToUse = $manual
            }
        }

        if (-not (Test-Path -LiteralPath $zipToUse)) { throw ('找不到 ZIP：' + $zipToUse) }
        $packageRoot = Expand-Package -Zip $zipToUse -TempDir (Join-Path $tempDir 'extract')

        $pkgVersionFile = Join-Path $packageRoot 'version.json'
        $pkgInfo = Get-VersionInfo -Path $pkgVersionFile
        $pkgVersion = [string]$pkgInfo.Version
        $pkgBuild = [string]$pkgInfo.Build
        if ([string]::IsNullOrWhiteSpace($targetVersion)) { $targetVersion = $pkgVersion }
        Write-Info ('压缩包版本：' + $pkgVersion + (Format-BuildLabel $pkgBuild))

        foreach ($required in @('monitor.ps1', 'session-check.ps1', 'template.html', 'version.json')) {
            if (-not (Test-Path -LiteralPath (Join-Path $packageRoot $required))) { throw ('新版压缩包缺少文件：' + $required) }
        }

        $hasUpdate = Test-IsNewerPackage -LocalVersion $localVersion -LocalBuild $localBuild -PkgVersion $pkgVersion -PkgBuild $pkgBuild
        if (-not $hasUpdate -and -not $AllowDowngrade) {
            Write-Ok ('当前已经是最新版本' + (Format-BuildLabel $localBuild) + '（或本地版本更高），不需要更新。')
            Write-Info '如果你确认要用这个 ZIP 覆盖，请加参数 -AllowDowngrade 再运行。'
            return
        }
        if ($localVersion -match 'beta' -and $pkgVersion -notmatch 'beta' -and -not $AllowDowngrade) {
            Write-Warn2 '当前本地是 Beta 测试版，默认不会自动降级到正式版。'
            Write-Warn2 '如需覆盖测试，请使用 -AllowDowngrade 参数。'
            return
        }

        if ($CheckOnly) {
            Write-Info ('可更新：本地 ' + $localVersion + (Format-BuildLabel $localBuild) + ' -> ' + $pkgVersion + (Format-BuildLabel $pkgBuild))
            return
        }

        Write-Host ''
        if (-not $Force) {
            $answer = Read-Host ('确认更新到 ' + $pkgVersion + (Format-BuildLabel $pkgBuild) + ' 吗？更新前会自动备份，数据文件不会动。(y/N)')
            if ($answer -notmatch '^[Yy]') { Write-Info '已取消更新。'; return }
        }

        $taskName = Get-TaskName -Version $localVersion
        $taskExists = $false
        if (-not $NoTaskControl) {
            $taskExists = Stop-MonitorTask -TaskName $taskName
            if ($taskExists) { Write-Info ('已暂停计划任务：' + $taskName) }
        }

        $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
        $backupDir = Join-Path $backupRoot ('update-' + $stamp + '-' + $localVersion + $(if ($localBuild) { '-' + $localBuild } else { '' }))
        New-Item -ItemType Directory -Path $backupDir -Force | Out-Null
        Write-Info ('正在备份旧程序到：' + $backupDir)
        Copy-ProgramTree -Source $root -Dest $backupDir

        try {
            Write-Info '正在替换程序文件（保留 config.json / state / logs / browser-profile）…'
            Copy-ProgramTree -Source $packageRoot -Dest $root
            if (-not $NoSelfTest) { Invoke-SelfTest }
            if ($taskExists -and -not $NoTaskRestart -and -not $NoTaskControl) {
                if (Start-MonitorTask -TaskName $taskName) { Write-Ok ('已重新启动计划任务：' + $taskName) }
                else { Write-Warn2 '计划任务启动失败，请手动运行“安装计划任务.cmd”或检查任务计划程序。' }
            }
            Write-Ok ('更新完成：' + $localVersion + (Format-BuildLabel $localBuild) + ' -> ' + $pkgVersion + (Format-BuildLabel $pkgBuild))
            Write-Ok ('旧程序备份在：' + $backupDir)
            Write-Info ('更新日志：' + $logFile)
        } catch {
            Write-Err2 ('更新失败：' + $_.Exception.Message)
            Write-Warn2 '正在回滚到旧程序…'
            try {
                Copy-ProgramTree -Source $backupDir -Dest $root
                if ($taskExists -and -not $NoTaskRestart -and -not $NoTaskControl) { Start-MonitorTask -TaskName $taskName | Out-Null }
                Write-Ok '已回滚到更新前的版本。'
            } catch {
                Write-Err2 ('回滚失败，请手动把 backup 目录里的文件复制回来：' + $backupDir)
            }
            throw
        }
    } finally {
        if (Test-Path -LiteralPath $tempDir) { Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

try {
    Main
} catch {
    Write-Err2 $_.Exception.Message
    exit 1
}
