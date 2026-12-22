#!/usr/bin/env pwsh
# Mole - Windows System Maintenance Toolkit
# Main CLI entry point

#Requires -Version 5.1
param()

$ErrorActionPreference = "Stop"
Set-StrictMode -Version Latest

# Switch the console to UTF-8 before any localized output or TUI binary runs.
try {
    $moleUtf8 = New-Object System.Text.UTF8Encoding $false
    [Console]::OutputEncoding = $moleUtf8
    [Console]::InputEncoding = $moleUtf8
    $OutputEncoding = $moleUtf8
}
catch { }

function Set-MoleArguments {
    param(
        [Parameter(Position = 0)]
        [string]$Command,

        [Parameter(Position = 1, ValueFromRemainingArguments)]
        [string[]]$CommandArgs,

        [Alias('v')]
        [switch]$Version,

        [Alias('h')]
        [switch]$ShowHelp
    )

    # The installed .cmd launcher uses -File, which binds --debug as PowerShell's
    # common parameter instead of leaving it in CommandArgs for the child command.
    if ($PSBoundParameters.ContainsKey('Debug') -and $PSBoundParameters['Debug']) {
        if ($null -eq $CommandArgs) { $CommandArgs = @('--debug') }
        else { $CommandArgs += '--debug' }
        $DebugPreference = 'SilentlyContinue'
    }
}

# -File treats a bare -- as an ambiguous parameter before the script runs.
# Bind any arguments from -- onward as literal data so every command and
# unknown-command check sees -- intact. Dot-source the same binder for
# ordinary calls so named parameters and common switches still work.
$Command = $null
$CommandArgs = $null
$Version = $false
$ShowHelp = $false
$separatorIndex = [Array]::IndexOf($args, '--')
if ($separatorIndex -eq 0) {
    # Keep `mo -- --help` as command "--" so Main() rejects it with exit 2
    # instead of promoting a later token or printing help.
    $Command = '--'
    $CommandArgs = if ($args.Count -gt 1) { @($args[1..($args.Count - 1)]) } else { @() }
}
elseif ($separatorIndex -gt 0) {
    . Set-MoleArguments -Command $args[0] -CommandArgs $args[1..($args.Count - 1)]
}
else {
    . Set-MoleArguments @args
}

# Get script directory
$script:MOLE_ROOT = Split-Path -Parent $MyInvocation.MyCommand.Path
$script:MOLE_BIN = Join-Path $script:MOLE_ROOT "bin"
$script:MOLE_LIB = Join-Path $script:MOLE_ROOT "lib"
$script:MOLE_CORE = Join-Path $script:MOLE_LIB "core"

# Read the version before loading the rest of the runtime so every entrypoint
# resolves the same release tag.
. "$script:MOLE_CORE\version.ps1"
Repair-MoleModulePath
$script:MOLE_VER = Get-MoleVersionString -RootDir $script:MOLE_ROOT

# Import core
. "$script:MOLE_LIB\core\common.ps1"
. "$script:MOLE_LIB\core\update_check.ps1"

# ============================================================================
# Version Info
# ============================================================================

function Show-Version {
    $info = Get-MoleVersion
    $windows = Get-WindowsVersion
    Write-Host "Mole 版本 $($info.Version)"
    Write-Host "系统: $($windows.Name) $($windows.Version)"
    Write-Host "架构: $(Get-NativeArchitecture)"
    Write-Host "PowerShell: $($info.PowerShell)"
    Write-Host "可用磁盘: $(Get-FreeSpace)"
    Write-Host "安装方式: $(Get-MoleInstallDescription -RootDir $script:MOLE_ROOT)"
}

# The machine's own architecture. An x64 process on ARM64 Windows (mo.exe
# runs PowerShell under emulation) sees AMD64 in its environment, so read the
# system-wide value Windows keeps in the registry.
function Get-NativeArchitecture {
    $key = "HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Environment"
    $native = (Get-ItemProperty -Path $key -Name PROCESSOR_ARCHITECTURE -ErrorAction SilentlyContinue).PROCESSOR_ARCHITECTURE
    if ($native) {
        return $native
    }
    return $env:PROCESSOR_ARCHITECTURE
}

# The facts a --debug session log opens with. No user or machine name.
function Get-MoleDebugHeader {
    param([string]$CommandLine)

    $lines = @("Mole Debug Session, $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')", "Command: mo $CommandLine")
    try {
        $info = Get-MoleVersion
        $windows = Get-WindowsVersion
        $lines += "Mole version: $($info.Version)"
        $lines += "Windows: $($windows.Name) $($windows.Version)"
        $lines += "Architecture: $(Get-NativeArchitecture)"
        $lines += "PowerShell: $($info.PowerShell) $($PSVersionTable.PSEdition)"
        $lines += "Install: $(Get-MoleInstallDescription -RootDir $script:MOLE_ROOT)"
    }
    catch { $lines += "Environment: unavailable" }
    return $lines
}

# A source install checks out a release tag; naming its commit tells a report
# exactly which source ran. Read from .git without starting git.
function Get-MoleSourceCommit {
    param([string]$RootDir)

    $gitDir = Join-Path $RootDir ".git"
    try {
        $head = ([System.IO.File]::ReadAllText((Join-Path $gitDir "HEAD"))).Trim()
        if ($head -match '^ref: (refs/\S+)$') {
            $ref = $Matches[1]
            $loose = Join-Path $gitDir ($ref -replace '/', '\')
            $head = $null
            if (Test-Path -LiteralPath $loose -PathType Leaf) {
                $head = ([System.IO.File]::ReadAllText($loose)).Trim()
            }
            else {
                $packed = Join-Path $gitDir "packed-refs"
                if (Test-Path -LiteralPath $packed -PathType Leaf) {
                    foreach ($line in [System.IO.File]::ReadAllLines($packed)) {
                        if ($line -match "^([0-9a-f]{40}) $([regex]::Escape($ref))$") { $head = $Matches[1]; break }
                    }
                }
            }
        }
        if ($head -match '^[0-9a-f]{40}$') { return $head.Substring(0, 7) }
    }
    catch { } # A worktree link or unreadable metadata just leaves the commit out.
    return $null
}

function Get-MoleInstallDescription {
    param([string]$RootDir)

    $method = Get-MoleInstallMethod -RootDir $RootDir
    if ($method -eq "Source") {
        $commit = Get-MoleSourceCommit -RootDir $RootDir
        if ($commit) { return "Source ($commit)" }
    }
    return $method
}

# How this copy was installed, by the folder each channel installs into.
function Get-MoleInstallMethod {
    param([string]$RootDir)

    $path = $RootDir.TrimEnd('\') + '\'
    if ($path -like "*\Microsoft\WinGet\Packages\tw93.MoleCLI_*") { return "winget" }
    if ($path -like "*\scoop\apps\mole\*") { return "Scoop" }
    # Chocolatey installs under $env:ChocolateyInstall, which need not be named chocolatey.
    $chocoRoot = [string]$env:ChocolateyInstall
    $inChocoRoot = $chocoRoot -and $path.StartsWith($chocoRoot.TrimEnd('\') + '\lib\mole\', [StringComparison]::OrdinalIgnoreCase)
    if ($inChocoRoot -or $path -like "*\chocolatey\lib\mole\*") { return "Chocolatey" }
    if (Test-Path -LiteralPath (Join-Path $RootDir ".git")) { return "Source" }
    return "Portable"
}

# ============================================================================
# Help
# ============================================================================

function Show-MainHelp {
    $blue = $script:Colors.Blue
    $green = $script:Colors.Green
    $nc = $script:Colors.NC

    function Write-HelpRow([string]$Usage, [string]$Description) {
        Write-Host ("  {0}{1,-28}{2} {3}" -f $green, $Usage, $nc, $Description)
    }

    Show-Banner
    Write-Host "${blue}命令${nc}"
    Write-HelpRow "mo" "主菜单"
    Write-HelpRow "mo clean" "释放磁盘空间"
    Write-HelpRow "mo uninstall" "彻底移除应用"
    Write-HelpRow "mo optimize" "刷新缓存与服务"
    Write-HelpRow "mo analyze" "浏览磁盘占用"
    Write-HelpRow "mo status" "查看系统健康"
    Write-HelpRow "mo purge" "清理旧的项目构建产物"
    Write-HelpRow "mo installer" "查找并删除安装包文件"
    Write-HelpRow "mo history" "查看清理记录"
    Write-HelpRow "mo update" "更新到最新版本"
    Write-HelpRow "mo remove" "从系统中移除 Mole"
    Write-HelpRow "mo --help" "显示帮助"
    Write-HelpRow "mo --version" "显示版本"
    Write-Host ""
    Write-HelpRow "mo clean --dry-run" "预览清理"
    Write-HelpRow "mo clean --whitelist" "管理受保护路径"
    Write-HelpRow "mo clean --system" "包含系统清理（以管理员身份运行）"
    Write-HelpRow "mo optimize --dry-run" "预览优化"
    Write-HelpRow "mo uninstall --dry-run" "预览应用卸载"
    Write-HelpRow "mo purge --dry-run" "预览项目构建产物清理"
    Write-HelpRow "mo installer --dry-run" "预览安装包清理"
    Write-HelpRow "mo remove --dry-run" "预览 Mole 移除"
    Write-HelpRow "mo purge --paths" "配置扫描目录"
    Write-HelpRow "mo history --json" "导出清理记录"
    Write-HelpRow "mo analyze D:\" "分析其他磁盘"
    Write-Host ""
    Write-Host "${blue}选项${nc}"
    Write-HelpRow "--debug" "显示详细操作日志"
    Write-Host ""
}

# ============================================================================
# Interactive Menu
# ============================================================================

# The macOS CLI's main menu: five numbered commands, arrow keys or 1-5,
# M for the full help, V for the version, Q to quit. Returns a command name,
# "help", "version" or $null.
function Show-MainMenu {
    param($UpdateContext = $null)
    $items = @(
        @{ Command = "clean"; Label = "清理         释放磁盘空间" },
        @{ Command = "uninstall"; Label = "卸载         彻底移除应用" },
        @{ Command = "optimize"; Label = "优化         刷新缓存与服务" },
        @{ Command = "analyze"; Label = "分析         浏览磁盘占用" },
        @{ Command = "status"; Label = "状态         查看系统健康" }
    )
    $cyan = $script:Colors.Cyan
    $gray = $script:Colors.Gray
    $nc = $script:Colors.NC
    $esc = [char]27
    $controls = "${gray}$([char]0x2191)$([char]0x2193)  |  Enter  |  M 更多  |  V 版本  |  Q 退出${nc}"
    $selected = 0

    Write-Host -NoNewline "$esc[?25l"
    try {
        while ($true) {
            Clear-MoleScreen
            Write-Host ""
            Show-Banner
            for ($i = 0; $i -lt $items.Count; $i++) {
                if ($i -eq $selected) {
                    Write-Host "${cyan}$($script:Icons.Arrow) $($i + 1). $($items[$i].Label)${nc}"
                }
                else {
                    Write-Host "  $($i + 1). $($items[$i].Label)"
                }
            }
            Write-Host ""
            Write-Host $controls
            Show-MoleUpdateNotice -Context $UpdateContext

            $key = $Host.UI.RawUI.ReadKey("NoEcho,IncludeKeyDown")
            switch ($key.VirtualKeyCode) {
                38 { if ($selected -gt 0) { $selected-- } }
                40 { if ($selected -lt $items.Count - 1) { $selected++ } }
                13 { return $items[$selected].Command }
                27 { return $null }
            }
            $char = [string]$key.Character
            if ($char -match '^[1-5]$') {
                return $items[[int]$char - 1].Command
            }
            switch ($char.ToLowerInvariant()) {
                'k' { if ($selected -gt 0) { $selected-- } }
                'j' { if ($selected -lt $items.Count - 1) { $selected++ } }
                'm' { return "help" }
                'v' { return "version" }
                'q' { return $null }
            }
        }
    }
    finally {
        Write-Host -NoNewline "$esc[?25h"
    }
}

# ============================================================================
# Command Router
# ============================================================================

# Maps a command-line flag (dry-run, help, h) to the parameter its command
# script declares. A flag nothing declares is refused rather than passed on:
# scripts without [CmdletBinding()] ignore unknown parameters, so
# `mo remove --help` used to uninstall Mole.
function Resolve-CommandParameterName {
    param(
        $Parameters,
        [string]$Flag
    )

    $common = @([System.Management.Automation.PSCmdlet]::CommonParameters) +
        @([System.Management.Automation.PSCmdlet]::OptionalCommonParameters)
    foreach ($parameter in $Parameters.Values) {
        if ($common -contains $parameter.Name) {
            continue
        }
        if ($parameter.Name -eq $Flag -or $parameter.Aliases -contains $Flag) {
            return $parameter.Name
        }
    }

    # --help and --debug are spelled the same for every command.
    $synonyms = @{ "help" = "ShowHelp"; "debug" = "DebugMode" }
    if ($synonyms.ContainsKey($Flag)) {
        foreach ($parameter in $Parameters.Values) {
            if ($parameter.Name -eq $synonyms[$Flag]) {
                return $parameter.Name
            }
        }
    }
    return $null
}

function Invoke-MoleCommand {
    param(
        [string]$CommandName,
        [string[]]$Arguments
    )

    $scriptPath = Join-Path $script:MOLE_BIN "$CommandName.ps1"

    if (-not (Test-Path $scriptPath)) {
        $script:MoleExitCode = 2
        Write-MoleError "未知命令: $CommandName"
        Write-Host ""
        Write-Host "运行 'mo --help' 查看可用命令"
        return
    }

    # A previous native command must not make a help-only invocation fail.
    if ($CommandName -in @("analyze", "status", "history", "uninstall", "purge", "installer", "clean", "remove")) { $global:LASTEXITCODE = 0 }

    # Execute the command script with arguments using splatting
    # This properly handles switch parameters passed as strings
    $argCount = if ($null -eq $Arguments) { 0 } else { @($Arguments).Count }
    $splatParams = @{}
    $positionalArgs = @()
    if ($argCount -gt 0) {
        $declared = (Get-Command -Name $scriptPath -CommandType ExternalScript).Parameters

        $argList = @($Arguments)
        for ($index = 0; $index -lt $argList.Count; $index++) {
            # Shell parsing already removed syntactic quotes. Literal quote
            # characters belong to the argument and must be preserved.
            $cleanArg = $argList[$index]

            if ($cleanArg -eq '--') {
                for ($index++; $index -lt $argList.Count; $index++) {
                    $positionalArgs += $argList[$index]
                }
                break
            }

            if ($cleanArg -match '^-{1,2}([\w-]+)$') {
                # A switch (--dry-run), or a flag that takes the next word as
                # its value (--interval 1s), as the command declares it.
                $paramName = Resolve-CommandParameterName -Parameters $declared -Flag $Matches[1]
                if (-not $paramName) {
                    Write-MoleError "mo ${CommandName} 的未知选项: $cleanArg"
                    Write-Host "运行 'mo $CommandName --help' 查看其选项"
                    $script:MoleExitCode = 2
                    return
                }
                $takesValue = $declared[$paramName].ParameterType -ne [System.Management.Automation.SwitchParameter]
                $next = $index + 1
                if ($takesValue -and $next -lt $argList.Count -and $argList[$next] -eq '--') {
                    Write-MoleError "mo $CommandName 选项缺少参数值: $cleanArg"
                    $script:MoleExitCode = 2
                    return
                }
                if ($takesValue -and $next -lt $argList.Count -and [string]$argList[$next] -notmatch '^-{1,2}[A-Za-z]') {
                    $splatParams[$paramName] = $argList[$next]
                    $index = $next
                }
                else {
                    $splatParams[$paramName] = $true
                }
            }
            elseif ($cleanArg -match '^-{1,2}([\w-]+)[=:](.+)$') {
                # It's a named parameter with value (e.g., --name=value)
                $paramName = Resolve-CommandParameterName -Parameters $declared -Flag $Matches[1]
                if (-not $paramName) {
                    Write-MoleError "mo ${CommandName} 的未知选项: $cleanArg"
                    Write-Host "运行 'mo $CommandName --help' 查看其选项"
                    $script:MoleExitCode = 2
                    return
                }
                $paramValue = $Matches[2]
                $splatParams[$paramName] = $paramValue
            }
            else {
                # Positional argument
                $positionalArgs += $cleanArg
            }
        }
    }

    # The operation log reads the run from the environment in the command's own scope.
    $env:_MOLE_OPLOG_RUN_COMMAND = $CommandName
    $env:_MOLE_OPLOG_RUN_ID = "{0}-{1}-{2}" -f (Get-Date -Format "yyyyMMddHHmmss"), $PID, (Get-Random -Maximum 100000)

    # The command script loads the log module afresh, so the session has to
    # exist before it starts for its own debug lines to reach the file.
    $debugSession = $splatParams.ContainsKey("DebugMode")
    if ($debugSession) {
        Start-MoleDebugSession -Header (Get-MoleDebugHeader -CommandLine ((@($CommandName) + @($Arguments)) -join " "))
    }
    try {
        if ($positionalArgs.Count -gt 0) {
            & $scriptPath @splatParams @positionalArgs
        }
        else {
            & $scriptPath @splatParams
        }
    }
    finally {
        if ($debugSession) { Complete-MoleDebugSession }
    }
    if ($CommandName -in @("analyze", "status", "history", "uninstall", "purge", "installer", "clean", "remove")) {
        $script:MoleExitCode = $LASTEXITCODE
    }
}

# ============================================================================
# Main
# ============================================================================

function Main {
    # Initialize
    Initialize-Mole

    # Native -File and the executable launcher bind switches differently.
    # Normalize both forms before routing, keeping command options on the child.
    $effectiveShowHelp = $ShowHelp
    $effectiveVersion = $Version
    $effectiveCommand = $Command
    $effectiveArguments = @()
    if ($null -ne $CommandArgs) { $effectiveArguments = @($CommandArgs) }
    if (-not $effectiveCommand -and -not $effectiveShowHelp -and -not $effectiveVersion -and $effectiveArguments.Count -gt 0) {
        $effectiveCommand = $effectiveArguments[0]
        if ($effectiveArguments.Count -gt 1) {
            $effectiveArguments = @($effectiveArguments[1..($effectiveArguments.Count - 1)])
        }
        else {
            $effectiveArguments = @()
        }
    }
    if ($effectiveCommand) {
        if ($effectiveShowHelp) {
            $effectiveArguments += "--help"
            $effectiveShowHelp = $false
        }
        if ($effectiveVersion) {
            $effectiveArguments += "--version"
            $effectiveVersion = $false
        }
    }

    if ($effectiveCommand -match '^-{1,2}(.+)$') {
        $switchName = $Matches[1].ToLower()
        switch ($switchName) {
            'showhelp' { $effectiveShowHelp = $true; $effectiveCommand = $null }
            'help' { $effectiveShowHelp = $true; $effectiveCommand = $null }
            'h' { $effectiveShowHelp = $true; $effectiveCommand = $null }
            'version' { $effectiveVersion = $true; $effectiveCommand = $null }
            'v' { $effectiveVersion = $true; $effectiveCommand = $null }
        }
    }

    # The British spelling, as Mole CLI (macOS) accepts it.
    if ($effectiveCommand -eq 'analyse') { $effectiveCommand = 'analyze' }

    # Handle version flag
    if ($effectiveVersion) {
        Show-Version
        return
    }

    # Handle help flag
    if ($effectiveShowHelp -and -not $effectiveCommand) {
        Show-MainHelp
        return
    }

    # If command specified, route to it
    $updateContext = $null
    if (Test-MoleUpdateNoticeAllowed -CommandName $effectiveCommand -Arguments $effectiveArguments) {
        $updateContext = Start-MoleUpdateCheck -RootDir $script:MOLE_ROOT -Version $script:MOLE_VER -Method (Get-MoleInstallMethod -RootDir $script:MOLE_ROOT)
    }
    if ($effectiveCommand) {
        $validCommands = @("clean", "uninstall", "analyze", "status", "optimize", "purge", "installer", "history", "update", "remove")

        if ($effectiveCommand -in $validCommands) {
            Invoke-MoleCommand -CommandName $effectiveCommand -Arguments $effectiveArguments
            if ($script:MoleExitCode -eq 0) { Show-MoleUpdateNotice -Context $updateContext }
        }
        else {
            $script:MoleExitCode = 2
            Write-MoleError "未知命令: $effectiveCommand"
            Write-Host ""
            Write-Host "可用命令: $($validCommands -join ', ')"
            Write-Host "运行 'mo --help' 查看更多信息"
        }
        return
    }

    # Interactive mode, as on macOS: pick once, run it, return to the shell.
    $choice = Show-MainMenu -UpdateContext $updateContext
    Clear-MoleScreen
    if ($null -eq $choice) {
        return
    }
    if ($choice -eq "help") {
        Show-MainHelp
    }
    elseif ($choice -eq "version") {
        Show-Version
    }
    else {
        Invoke-MoleCommand -CommandName $choice -Arguments @()
        if ($script:MoleExitCode -eq 0) { Show-MoleUpdateNotice -Context $updateContext }
    }
}

# Run
$script:MoleExitCode = 0
try {
    Main
}
catch {
    Write-Host ""
    Write-MoleError "发生错误: $_"
    Write-Host ""
    exit 1
}
if ($script:MoleExitCode -ne 0) {
    exit $script:MoleExitCode
}
