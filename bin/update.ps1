# Mole - Update Command
# Updates a source-channel installation from the windows branch.

#Requires -Version 5.1
param(
    [Alias('debug', 'd')]
    [switch]$DebugMode,

    [Alias('h')]
    [switch]$ShowHelp
)

$ErrorActionPreference = "Stop"

# Switch the console to UTF-8 before any localized output or TUI binary runs.
try {
    $moleUtf8 = New-Object System.Text.UTF8Encoding $false
    [Console]::OutputEncoding = $moleUtf8
    [Console]::InputEncoding = $moleUtf8
    $OutputEncoding = $moleUtf8
}
catch { }

$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$windowsDir = Split-Path -Parent $scriptDir
$installScript = Join-Path $windowsDir "install.ps1"
$gitDir = Join-Path $windowsDir ".git"

function Show-UpdateHelp {
    $esc = [char]27
    Write-Host ""
    Write-Host "$esc[1;35mmo update$esc[0m - 更新 Windows 源码安装"
    Write-Host ""
    Write-Host "$esc[33m用法:$esc[0m mo update"
    Write-Host ""
    Write-Host "$esc[33m行为:$esc[0m"
    Write-Host "  - 从 origin/windows 拉取最新提交"
    Write-Host "  - 源码有变化或上次刷新未完成时，就地重新运行本地安装脚本"
    Write-Host "  - 若安装了 Go，则重新构建 analyze/status 工具"
    Write-Host ""
    Write-Host "$esc[33m说明:$esc[0m"
    Write-Host "  - 仅适用于基于 git 的源码安装"
    Write-Host "  - 旧的复制安装请使用 quick-install 重新安装"
    Write-Host "  - 使用 --debug 可在失败时查看完整 git 输出"
    Write-Host ""
}

$script:MoleGitProxyArguments = $null

# Git ignores the Windows system proxy that PowerShell downloads use, so on a
# machine that reaches GitHub only through that proxy, clone and pull fail
# while every other download works. Pass the system proxy to git for this
# run, unless the user already gave git a proxy of their own.
function Get-MoleSystemProxy {
    param([Uri]$Target)

    try {
        $proxy = [System.Net.WebRequest]::GetSystemWebProxy().GetProxy($Target)
    }
    catch {
        return $null
    }
    if (-not $proxy -or $proxy.AbsoluteUri -eq $Target.AbsoluteUri) {
        return $null
    }
    return $proxy.AbsoluteUri.TrimEnd('/')
}

function Get-GitProxyArguments {
    if ($null -ne $script:MoleGitProxyArguments) {
        return $script:MoleGitProxyArguments
    }
    $script:MoleGitProxyArguments = @()

    foreach ($name in @("HTTPS_PROXY", "HTTP_PROXY", "ALL_PROXY")) {
        if ([Environment]::GetEnvironmentVariable($name) -or [Environment]::GetEnvironmentVariable($name.ToLowerInvariant())) {
            return $script:MoleGitProxyArguments
        }
    }
    foreach ($key in @("http.proxy", "https.proxy")) {
        try {
            $configured = & git config --get $key 2>$null
        }
        catch {
            $configured = $null
        }
        if ($configured) {
            return $script:MoleGitProxyArguments
        }
    }

    $proxy = Get-MoleSystemProxy -Target ([Uri]"https://github.com/")
    if ($proxy) {
        $script:MoleGitProxyArguments = @("-c", "http.proxy=$proxy")
    }
    return $script:MoleGitProxyArguments
}

function Invoke-GitCommand {
    param(
        [string]$WorkingDirectory,
        [Parameter(Mandatory)]
        [string[]]$Arguments
    )

    $previousErrorActionPreference = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    $previousNativeErrorPreference = $null
    $hasNativeErrorPreference = $false

    if (Get-Variable -Name PSNativeCommandUseErrorActionPreference -ErrorAction SilentlyContinue) {
        $previousNativeErrorPreference = $PSNativeCommandUseErrorActionPreference
        $PSNativeCommandUseErrorActionPreference = $false
        $hasNativeErrorPreference = $true
    }

    try {
        $gitArguments = @()
        if ($WorkingDirectory) {
            $gitArguments += @("-C", $WorkingDirectory)
        }
        $gitArguments += @(Get-GitProxyArguments)
        $gitArguments += $Arguments

        $output = & git @gitArguments 2>&1
        $exitCode = $LASTEXITCODE

        return [pscustomobject]@{
            ExitCode = $exitCode
            Text = ((@($output) | ForEach-Object { "$_" }) -join [Environment]::NewLine).Trim()
        }
    }
    finally {
        $ErrorActionPreference = $previousErrorActionPreference
        if ($hasNativeErrorPreference) {
            $PSNativeCommandUseErrorActionPreference = $previousNativeErrorPreference
        }
    }
}

function Mask-GitText {
    param([string]$Text)

    if (-not $Text) {
        return ""
    }

    return ($Text -replace '(https?://)([^/@\s]+)@', '$1***@')
}

function Write-IndentedText {
    param([string]$Text)

    if (-not $Text) {
        return
    }

    foreach ($line in ($Text -split "`r?`n")) {
        Write-Host "    $line"
    }
}

function Write-GitFailure {
    param(
        [string]$Message,
        [Parameter(Mandatory)]
        $Result
    )

    Write-Host "$Message（git 退出码 $($Result.ExitCode)）。" -ForegroundColor Red
    $text = Mask-GitText -Text $Result.Text
    if (-not $text) {
        return
    }

    if ($DebugMode) {
        Write-Host "Git 输出:" -ForegroundColor Yellow
        Write-IndentedText -Text $text
    }
    else {
        $firstLine = ($text -split "`r?`n" | Select-Object -First 1)
        Write-Host "    $firstLine"
        Write-Host "    重新运行 'mo update --debug' 可查看完整 git 输出。" -ForegroundColor Yellow
    }
}

function Test-InstallDirOnUserPath {
    param([string]$Path)

    $currentPath = [Environment]::GetEnvironmentVariable("PATH", "User")
    if (-not $currentPath) {
        return $false
    }

    return $currentPath -split ";" | Where-Object { $_ -eq $Path }
}

if ($ShowHelp) {
    Show-UpdateHelp
    return
}

# The upgrade command for a copy installed by winget, Scoop or Chocolatey,
# recognized by the folder each one installs into; $null otherwise.
function Get-PackageManagerUpgradeCommand {
    param([string]$InstallDir)

    $path = $InstallDir.TrimEnd('\') + '\'
    if ($path -like "*\Microsoft\WinGet\Packages\tw93.MoleCLI_*") {
        return "winget upgrade tw93.MoleCLI"
    }
    if ($path -like "*\scoop\apps\mole\*") {
        return "scoop update mole"
    }
    # Chocolatey installs under $env:ChocolateyInstall, which need not be named chocolatey.
    $chocoRoot = [string]$env:ChocolateyInstall
    $inChocoRoot = $chocoRoot -and $path.StartsWith($chocoRoot.TrimEnd('\') + '\lib\mole\', [StringComparison]::OrdinalIgnoreCase)
    if ($inChocoRoot -or $path -like "*\chocolatey\lib\mole\*") {
        return "choco upgrade mole"
    }
    return $null
}

if ($DebugMode) {
    $env:MOLE_DEBUG = "1"
}

if (-not (Test-Path $installScript)) {
    Write-Host "未找到安装脚本: $installScript" -ForegroundColor Red
    exit 1
}

if (-not (Test-Path $gitDir)) {
    # Package-manager installs update through that manager, never through git.
    $upgradeCommand = Get-PackageManagerUpgradeCommand -InstallDir $windowsDir
    if ($upgradeCommand) {
        Write-Host "此 Mole 副本由包管理器管理。" -ForegroundColor Yellow
        Write-Host "请使用以下命令更新: $upgradeCommand" -ForegroundColor Yellow
        exit 1
    }
    Write-Host "此副本不是基于 git 的源码安装，'mo update' 无法就地更新它。" -ForegroundColor Red
    Write-Host "如需替换，请移除或重命名 $windowsDir，然后运行:" -ForegroundColor Yellow
    Write-Host "  irm https://raw.githubusercontent.com/tw93/Mole/windows/quick-install.ps1 | iex" -ForegroundColor Yellow
    Write-Host "也可以使用发布版 ZIP：用新的 -InstallDir 和 -AddToPath 运行其中的 install.ps1。" -ForegroundColor Yellow
    exit 1
}

if (-not (Get-Command git -ErrorAction SilentlyContinue)) {
    Write-Host "未安装 Git。请先安装 Git 再使用 'mo update'。" -ForegroundColor Red
    exit 1
}

$dirtyStatus = Invoke-GitCommand -WorkingDirectory $windowsDir -Arguments @("status", "--porcelain", "--untracked-files=no")
if ($dirtyStatus.ExitCode -ne 0) {
    Write-GitFailure -Message "检查 git 状态失败" -Result $dirtyStatus
    exit 1
}

if ($dirtyStatus.Text) {
    Write-Host "安装目录中检测到本地已跟踪文件的更改。" -ForegroundColor Red
    Write-Host "请先提交或撤销这些更改，再运行 'mo update'。" -ForegroundColor Yellow
    exit 1
}

$remoteResult = Invoke-GitCommand -WorkingDirectory $windowsDir -Arguments @("remote", "get-url", "origin")
$remote = $remoteResult.Text
if ($remoteResult.ExitCode -ne 0 -or -not $remote) {
    if ($remoteResult.ExitCode -ne 0) {
        Write-GitFailure -Message "检查 git 远端 'origin' 失败" -Result $remoteResult
    }
    else {
        Write-Host "此安装未配置 git 远端 'origin'。" -ForegroundColor Red
    }
    exit 1
}

$branchResult = Invoke-GitCommand -WorkingDirectory $windowsDir -Arguments @("branch", "--show-current")
$branch = $branchResult.Text
if ($branchResult.ExitCode -ne 0 -or -not $branch) {
    $branch = "windows"
}

$beforeResult = Invoke-GitCommand -WorkingDirectory $windowsDir -Arguments @("rev-parse", "--short", "HEAD")
$before = $beforeResult.Text
if ($beforeResult.ExitCode -ne 0 -or -not $before) {
    Write-Host "无法读取当前版本修订。" -ForegroundColor Red
    exit 1
}

# The version file before and after the pull decides whether to show what the new
# version changed; an unreadable file reads as empty and shows nothing.
function Get-InstalledVersionText {
    try { return (Get-Content -LiteralPath (Join-Path $windowsDir "VERSION") -Raw -ErrorAction Stop).Trim() }
    catch { return '' }
}
$beforeVersion = Get-InstalledVersionText

Write-Host "正在从 $(Mask-GitText -Text $remote) ($branch) 更新源码..." -ForegroundColor Cyan

$pullResult = Invoke-GitCommand -WorkingDirectory $windowsDir -Arguments @("pull", "--ff-only", "--tags", "origin", $branch)
if ($pullResult.ExitCode -ne 0) {
    Write-GitFailure -Message "更新源码失败" -Result $pullResult
    exit 1
}

$afterResult = Invoke-GitCommand -WorkingDirectory $windowsDir -Arguments @("rev-parse", "--short", "HEAD")
$after = $afterResult.Text
if ($afterResult.ExitCode -ne 0 -or -not $after) {
    Write-Host "源码已更新，但无法读取新的修订。" -ForegroundColor Red
    exit 1
}

# The revision the installer last finished at. An unchanged pull skips the
# refresh only when that refresh succeeded at this revision and both launchers
# exist; a refresh that failed (a tool kept at an older build) or a missing
# launcher runs the installer again. A marker that cannot be read or written
# falls back to refreshing every time.
$refreshMarker = Join-Path $gitDir "mole-refreshed-revision"
$markerResult = Invoke-GitCommand -WorkingDirectory $windowsDir -Arguments @("rev-parse", "--git-path", "mole-refreshed-revision")
if ($markerResult.ExitCode -eq 0 -and $markerResult.Text) {
    $refreshMarker = $markerResult.Text
    if (-not [System.IO.Path]::IsPathRooted($refreshMarker)) {
        $refreshMarker = Join-Path $windowsDir $refreshMarker
    }
}

if ($after -eq $before) {
    $refreshedAt = $null
    if (Test-Path -LiteralPath $refreshMarker -PathType Leaf) {
        try {
            $refreshedAt = (Get-Content -LiteralPath $refreshMarker -Raw -ErrorAction Stop).Trim()
        }
        catch {
            $refreshedAt = $null
        }
    }
    $launchersPresent = (Test-Path -LiteralPath (Join-Path $windowsDir "mole.cmd") -PathType Leaf) -and
        (Test-Path -LiteralPath (Join-Path $windowsDir "mo.cmd") -PathType Leaf)
    Write-Host "已是最新版本 $after。" -ForegroundColor Green
    if ($refreshedAt -eq $after -and $launchersPresent) {
        exit 0
    }
}
else {
    Write-Host "源码已更新: $before -> $after" -ForegroundColor Green
}

$installParams = @{
    InstallDir = $windowsDir
}

if (Test-InstallDirOnUserPath -Path $windowsDir) {
    $installParams.AddToPath = $true
}

Write-Host "正在刷新本地安装..." -ForegroundColor Cyan
# Drop the old marker first, so a refresh that dies midway is retried.
Remove-Item -LiteralPath $refreshMarker -Force -ErrorAction SilentlyContinue
$global:LASTEXITCODE = 0
& $installScript @installParams
$installExit = $LASTEXITCODE
if ($installExit -ne 0) {
    exit $installExit
}

try {
    Set-Content -LiteralPath $refreshMarker -Value $after -NoNewline -Encoding ASCII -ErrorAction Stop
}
catch {
    # Without the marker the next unchanged update refreshes again.
}

$afterVersion = Get-InstalledVersionText
if ($after -ne $before -and $afterVersion -and $afterVersion -ne $beforeVersion) {
    $highlights = Join-Path $windowsDir "lib\core\update_check.ps1"
    try {
        . $highlights
        Show-MoleReleaseHighlights -Version $afterVersion
    }
    catch { }
}
