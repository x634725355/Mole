# Mole - Remove Command
# Removes Mole from the current installation directory.

#Requires -Version 5.1
[CmdletBinding()]
param(
    [Alias('dry-run')]
    [switch]$DryRun,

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

$scriptDir = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Path }
$windowsDir = Split-Path -Parent $scriptDir
$installScript = Join-Path $windowsDir "install.ps1"

function Show-RemoveHelp {
    $esc = [char]27
    Write-Host ""
    Write-Host "$esc[1;35mmo remove$esc[0m - 从这台电脑上移除 Mole"
    Write-Host ""
    Write-Host "$esc[33m用法:$esc[0m mo remove [选项]"
    Write-Host ""
    Write-Host "$esc[33m选项:$esc[0m"
    Write-Host "  --dry-run    预览将要移除的内容，不做任何更改"
    Write-Host "  --help       显示此帮助信息"
    Write-Host ""
    Write-Host "$esc[33m行为:$esc[0m"
    Write-Host "  - 移除当前的 Mole 安装目录"
    Write-Host "  - 移除为此安装创建的 PATH 条目"
    Write-Host "  - 删除 Mole 配置文件前会先确认"
    Write-Host "  - 卸载成功后会移除 Mole 缓存文件夹"
    Write-Host ""
}

if ($ShowHelp) {
    Show-RemoveHelp
    return
}

# winget, Scoop and Chocolatey track their own files; removing them here leaves the
# package registered, so hand the user that manager's command instead.
function Get-PackageManagerRemoveCommand {
    param([string]$InstallDir)

    $path = $InstallDir.TrimEnd('\') + '\'
    if ($path -like "*\Microsoft\WinGet\Packages\tw93.MoleCLI_*") {
        return "winget uninstall tw93.MoleCLI"
    }
    if ($path -like "*\scoop\apps\mole\*") {
        return "scoop uninstall mole"
    }
    # Chocolatey installs under $env:ChocolateyInstall, which need not be named chocolatey.
    $chocoRoot = [string]$env:ChocolateyInstall
    $inChocoRoot = $chocoRoot -and $path.StartsWith($chocoRoot.TrimEnd('\') + '\lib\mole\', [StringComparison]::OrdinalIgnoreCase)
    if ($inChocoRoot -or $path -like "*\chocolatey\lib\mole\*") {
        return "choco uninstall mole"
    }
    return $null
}

$removeCommand = Get-PackageManagerRemoveCommand -InstallDir $windowsDir
if ($removeCommand) {
    Write-Host "此 Mole 副本由包管理器管理。" -ForegroundColor Yellow
    Write-Host "请使用以下命令移除: $removeCommand" -ForegroundColor Yellow
    exit 1
}

if (-not (Test-Path $installScript)) {
    Write-Host "未找到安装脚本: $installScript" -ForegroundColor Red
    exit 1
}

$isDryRun = $DryRun -or ($env:MOLE_DRY_RUN -eq '1')
if ($isDryRun) {
    # An installer without -DryRun would ignore the switch and uninstall for real.
    if (-not (Get-Command -Name $installScript -CommandType ExternalScript).Parameters.ContainsKey('DryRun')) {
        Write-Host "$installScript 无法预览移除操作；未做任何更改" -ForegroundColor Red
        exit 1
    }
}
else {
    # Removing Mole is not undoable, so it is never a side effect of a typo.
    $answer = "$(Read-Host "确认从 ${windowsDir} 移除 Mole？(y/N)")".Trim()
    if ($answer -ne "y" -and $answer -ne "Y") {
        Write-Host "已取消"
        exit 0
    }
}

# Reset the automatic status so a caller's earlier native command cannot make a
# successful uninstall look failed.
$global:LASTEXITCODE = 0
if ($isDryRun) { & $installScript -InstallDir $windowsDir -Uninstall -DryRun }
else { & $installScript -InstallDir $windowsDir -Uninstall }
