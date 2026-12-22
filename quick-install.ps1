#!/usr/bin/env pwsh
# Mole Quick Installer for Windows
# One-liner install: iwr -useb https://raw.githubusercontent.com/tw93/Mole/windows/quick-install.ps1 | iex

#Requires -Version 5.1

param(
    [string]$InstallDir
)

$ErrorActionPreference = "Stop"
Set-StrictMode -Version Latest

# Switch the console to UTF-8 before any localized output.
try {
    $moleUtf8 = New-Object System.Text.UTF8Encoding $false
    [Console]::OutputEncoding = $moleUtf8
    [Console]::InputEncoding = $moleUtf8
    $OutputEncoding = $moleUtf8
}
catch { }

# 1.30.0 installed into %LOCALAPPDATA%\Mole, which is also the Mole for Windows
# app's data folder. Keep updating such a source install in place; new
# installs go to their own folder.
if (-not $InstallDir) {
    $legacyDir = Join-Path $env:LOCALAPPDATA "Mole"
    if ((Test-Path (Join-Path $legacyDir ".git")) -and (Test-Path (Join-Path $legacyDir "mole.ps1"))) {
        $InstallDir = $legacyDir
    }
    else {
        $InstallDir = Join-Path $env:LOCALAPPDATA "Programs\mole-cli"
    }
}

# Colors
$ESC = [char]27
$Colors = @{
    Green  = "$ESC[32m"
    Yellow = "$ESC[33m"
    Cyan   = "$ESC[36m"
    Red    = "$ESC[31m"
    NC     = "$ESC[0m"
}

function Write-Step {
    param([string]$Message)
    Write-Host "  $($Colors.Cyan)$([char]0x2192)$($Colors.NC) $Message"
}

function Write-Success {
    param([string]$Message)
    Write-Host "  $($Colors.Green)$([char]0x2713)$($Colors.NC) $Message"
}

function Write-ErrorMsg {
    param([string]$Message)
    Write-Host "  $($Colors.Red)$([char]0x2717)$($Colors.NC) $Message"
}

function Test-SourceInstall {
    param([string]$Path)

    return (Test-Path (Join-Path $Path ".git"))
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

function Get-PowerShellCommand {
    # Reuse the host that is already running. Get-Command only proves the file
    # exists; policy can block powershell.exe while this pwsh host still runs.
    $exeName = if ($PSVersionTable.PSEdition -eq 'Core') { 'pwsh.exe' } else { 'powershell.exe' }
    $currentHost = Join-Path $PSHOME $exeName
    if (Test-Path -LiteralPath $currentHost) {
        return $currentHost
    }

    if (Get-Command pwsh.exe -ErrorAction SilentlyContinue) {
        return "pwsh.exe"
    }

    if (Get-Command powershell.exe -ErrorAction SilentlyContinue) {
        return "powershell.exe"
    }

    throw "未找到 PowerShell 可执行文件"
}

# Main installation
try {
    Write-Host ""
    Write-Host "  $($Colors.Cyan)Mole 快速安装程序$($Colors.NC)"
    Write-Host "  $($Colors.Yellow)正在从 windows 分支安装 Mole...$($Colors.NC)"
    Write-Host ""

    # Check prerequisites
    Write-Step "正在检查前置条件..."

    if (-not (Get-Command git -ErrorAction SilentlyContinue)) {
        Write-ErrorMsg "未安装 Git。请先安装 Git:"
        Write-Host "    https://git-scm.com/download/win"
        exit 1
    }

    Write-Success "已找到 Git"

    if (Test-Path $InstallDir) {
        if (Test-SourceInstall -Path $InstallDir) {
            Write-Step "发现现有源码安装，正在刷新..."

            $fetchResult = Invoke-GitCommand -WorkingDirectory $InstallDir -Arguments @("fetch", "--quiet", "--tags", "origin", "windows")
            if ($fetchResult.ExitCode -ne 0) {
                Write-ErrorMsg "拉取最新源码失败"
                if ($fetchResult.Text) {
                    Write-Host "    $($fetchResult.Text)"
                }
                exit 1
            }

            $pullResult = Invoke-GitCommand -WorkingDirectory $InstallDir -Arguments @("pull", "--ff-only", "origin", "windows")
            if ($pullResult.ExitCode -ne 0) {
                Write-ErrorMsg "快进更新源码安装失败"
                if ($pullResult.Text) {
                    Write-Host "    $($pullResult.Text)"
                }
                exit 1
            }
        }
        else {
            Write-ErrorMsg "安装目录已存在且不是源码安装: $InstallDir"
            Write-Host "    请先移除它，或使用最新的快速安装脚本重新安装。"
            exit 1
        }
    }
    else {
        Write-Step "正在克隆 Mole 源码..."

        $cloneResult = Invoke-GitCommand -Arguments @("clone", "--quiet", "--single-branch", "--branch", "windows", "https://github.com/tw93/Mole.git", $InstallDir)
        if ($cloneResult.ExitCode -ne 0) {
            Write-ErrorMsg "克隆源码安装失败"
            if ($cloneResult.Text) {
                Write-Host "    $($cloneResult.Text)"
            }
            exit 1
        }

        if (-not (Test-Path (Join-Path $InstallDir "install.ps1"))) {
            Write-ErrorMsg "克隆源码安装失败"
            exit 1
        }

        Write-Success "已将源码克隆到 $InstallDir"
    }

    # Run installer
    Write-Step "正在运行安装脚本..."
    Write-Host ""

    $powerShellCommand = Get-PowerShellCommand
    & $powerShellCommand -NoLogo -NoProfile -ExecutionPolicy Bypass -File (Join-Path $InstallDir "install.ps1") -InstallDir $InstallDir -AddToPath
    if ($LASTEXITCODE -ne 0) {
        throw "安装脚本退出码为 $LASTEXITCODE"
    }

    # install.ps1 already printed the result, location and next commands.

} catch {
    Write-ErrorMsg "安装失败: $_"
    exit 1
}
