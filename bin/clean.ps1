# Mole - Clean Command
# Deep cleanup for Windows with dry-run support and whitelist

#Requires -Version 5.1
[CmdletBinding()]
param(
    [Alias('dry-run')]
    [switch]$DryRun,
    
    [Alias('s')]
    [switch]$System,
    
    [Alias('game-media')]
    [switch]$GameMedia,

    [Alias('gpu-shaders')]
    [switch]$GpuShaders,
    
    [Alias('d')]
    [switch]$DebugMode,
    
    [Alias('w')]
    [switch]$Whitelist,
    
    [Alias('h')]
    [switch]$ShowHelp
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

# Switch the console to UTF-8 before any localized output or TUI binary runs.
try {
    $moleUtf8 = New-Object System.Text.UTF8Encoding $false
    [Console]::OutputEncoding = $moleUtf8
    [Console]::InputEncoding = $moleUtf8
    $OutputEncoding = $moleUtf8
}
catch { }

# Script location
$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$libDir = Join-Path (Split-Path -Parent $scriptDir) "lib"

# Import core modules
. "$libDir\core\base.ps1"
. "$libDir\core\log.ps1"
. "$libDir\core\ui.ps1"
. "$libDir\core\file_ops.ps1"

# Import cleanup modules
. "$libDir\clean\user.ps1"
. "$libDir\clean\caches.ps1"
. "$libDir\clean\dev.ps1"
. "$libDir\clean\apps.ps1"
. "$libDir\clean\system.ps1"

# Clean refuses key, browser profile and transcript stores (lib/core/base.ps1).
$script:MoleCleanPathGuard = $true

# ============================================================================
# Configuration
# ============================================================================

$script:ExportListFile = "$env:USERPROFILE\.config\mole\clean-list.txt"
$script:ExportListWritten = $false

# ============================================================================
# Help
# ============================================================================

function Show-CleanHelp {
    $esc = [char]27
    Write-Host ""
    Write-Host "$esc[1;35mmo clean$esc[0m - Windows 深度清理"
    Write-Host ""
    Write-Host "$esc[33m用法:$esc[0m mo clean [选项]"
    Write-Host ""
    Write-Host "$esc[33m选项:$esc[0m"
    Write-Host "  --dry-run      预览更改，不实际删除（建议首次运行使用）"
    Write-Host "  --system       包含系统级清理（需要管理员权限）"
    Write-Host "  --game-media   清理超过 90 天的旧游戏回放、截图与录制"
    Write-Host "  --gpu-shaders  清理 GPU 着色器缓存（游戏下次启动时会重新编译）"
    Write-Host "  --whitelist    管理受保护路径"
    Write-Host "  --debug        启用调试日志"
    Write-Host "  --help         显示此帮助信息"
    Write-Host ""
    Write-Host "$esc[33m示例:$esc[0m"
    Write-Host "  mo clean --dry-run     # 预览将要清理的内容"
    Write-Host "  mo clean               # 运行标准清理"
    Write-Host "  mo clean --game-media  # 同时清理旧游戏媒体"
    Write-Host "  mo clean --system      # 同时进行系统清理（以管理员身份）"
    Write-Host ""
}

# ============================================================================
# Whitelist Management
# ============================================================================

function Edit-Whitelist {
    $whitelistPath = $script:Config.WhitelistFile
    $whitelistDir = Split-Path -Parent $whitelistPath

    # Ensure directory exists
    if (-not (Test-Path $whitelistDir)) {
        New-Item -ItemType Directory -Path $whitelistDir -Force | Out-Null
    }

    # Create default whitelist if doesn't exist
    if (-not (Test-Path $whitelistPath)) {
        $defaultContent = @"
# Mole 白名单 - 此处列出的路径永远不会被清理
# 可使用完整路径或带通配符 (*) 的模式
#
# 示例:
# C:\Users\YourName\Documents\ImportantProject
# C:\Users\*\AppData\Local\MyApp
# $env:LOCALAPPDATA\CriticalApp
#
# 在下方添加你要保护的路径:

"@
        Set-Content -Path $whitelistPath -Value $defaultContent
    }

    # Open in default editor
    Write-Info "正在打开白名单文件: $whitelistPath"
    Start-Process notepad.exe -ArgumentList $whitelistPath -Wait

    Write-Success "白名单已保存"
}

# ============================================================================
# Cleanup Summary
# ============================================================================

function Show-CleanupSummary {
    param(
        [hashtable]$Stats,
        [bool]$IsDryRun
    )

    $green = Get-MoleColor -Name Green
    $nc = Get-MoleColor -Name NC
    $heading = if ($IsDryRun) { '预览完成 - 未做任何更改' } else { '清理完成' }
    $details = @()
    if ($Stats.TotalSizeKB -gt 0) {
        $size = Format-ByteSize -Bytes ($Stats.TotalSizeKB * 1024)
        if ($IsDryRun) {
            $details += "可释放空间: ${green}${size}${nc} | 项目数: $($Stats.FilesCleaned)"
        }
        else {
            $details += "已释放空间: ${green}${size}${nc} | 项目数: $($Stats.FilesCleaned)"
        }
    }
    elseif ($Stats.ContainsKey('OwnerCleanups') -and $Stats.OwnerCleanups -gt 0) {
        $details += $(if ($IsDryRun) { '已列出可检查的工具缓存。' } else { '工具缓存清理完成。' })
    }
    else {
        $details += $(if ($IsDryRun) { '未检测到明显可回收的空间。' } else { '系统已经很干净，没有可额外释放的空间。' })
    }
    $details += "可用空间: $(Get-FreeSpace)"
    if ($IsDryRun -and $script:ExportListWritten -and ($Stats.TotalSizeKB -gt 0 -or ($Stats.ContainsKey('OwnerCleanups') -and $Stats.OwnerCleanups -gt 0))) {
        $details += "详细文件列表: $($script:ExportListFile)"
    }
    Show-SummaryBlock -Heading $heading -Details $details
}

# ============================================================================
# Main Cleanup Flow
# ============================================================================

# Prints the refusal behind a failed folder write, or nothing for any other
# failure. A full disk is what people run this for, so only an explicit refusal
# counts.
function Get-CleanWriteRefusal {
    param([System.Exception]$Exception)
    while ($Exception) {
        if ($Exception -is [System.UnauthorizedAccessException]) { return '拒绝访问' }
        # ERROR_WRITE_PROTECT
        if ($Exception.HResult -eq -2147024877) { return '介质受写保护' }
        $Exception = $Exception.InnerException
    }
    return ''
}

# Creates and removes one empty folder. Prints the reason only when the system
# refused the write.
function Test-CleanWriteRefused {
    param([string]$Folder)
    try {
        $probe = [System.IO.Path]::Combine($Folder, '.mole-write-check.' + [guid]::NewGuid().ToString('N'))
        [System.IO.Directory]::CreateDirectory($probe) | Out-Null
        [System.IO.Directory]::Delete($probe)
        return ''
    }
    catch {
        return Get-CleanWriteRefusal -Exception $_.Exception
    }
}

# A shell that may not write here, such as an agent's sandbox, has every delete
# denied, and a denied delete only reaches the debug log: the run used to end on
# "System was already clean" and exit 0 with nothing removed. A run stops only
# when every folder it checks refuses, so one odd folder never costs the rest.
# %TEMP% is not asked: a sandbox commonly leaves it open and denies the rest.
function Test-CleanCanWrite {
    param([string[]]$Folders)
    $refusedFolder = ''
    $refusedReason = ''
    foreach ($folder in $Folders) {
        if (-not $folder -or -not [System.IO.Directory]::Exists($folder)) { continue }
        $reason = Test-CleanWriteRefused -Folder $folder
        if (-not $reason) { return $true }
        if (-not $refusedFolder) {
            $refusedFolder = $folder
            $refusedReason = $reason
        }
    }
    if (-not $refusedFolder) { return $true }
    [Console]::Error.WriteLine("mo clean 无法在此 shell 中移除文件：写入 $refusedFolder 被拒绝（$refusedReason）。")
    $advice = if ($refusedReason -eq '拒绝访问') { ' 如果此 shell 运行在沙箱中，请在普通终端里运行 mo clean。' } else { '' }
    [Console]::Error.WriteLine("未移除任何文件。$advice")
    return $false
}

function Start-Cleanup {
    param(
        [bool]$IsDryRun,
        [bool]$IncludeSystem,
        [bool]$IncludeGameMedia,
        [bool]$IncludeGpuShaders
    )

    $esc = [char]27

    # Clear screen
    Clear-MoleScreen
    Write-Host ""
    Write-Host "$esc[1;35m清理你的 Windows$esc[0m"
    Write-Host ""

    # Show mode
    if ($IsDryRun) {
        Write-Host "$esc[33m预览模式$esc[0m - 仅预览，不删除任何文件"
        Write-Host ""

        # Prepare export file
        $header = @"
# Mole 清理预览 - $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
#
# 如何保护文件:
# 1. 将下方任意路径复制到 $($script:Config.WhitelistFile)
# 2. 运行: mo clean --whitelist
#

"@
        # The list is a convenience: a preview still runs where it cannot be saved.
        try {
            $exportDir = Split-Path -Parent $script:ExportListFile
            if (-not (Test-Path $exportDir)) {
                New-Item -ItemType Directory -Path $exportDir -Force | Out-Null
            }
            Set-Content -Path $script:ExportListFile -Value $header
            $script:ExportListWritten = $true
        }
        catch {
            Write-Debug "Preview list not written: $($_.Exception.Message)"
        }
    }
    else {
        Write-Host "$esc[90m$($script:Icons.Solid) 使用 --dry-run 预览，使用 --whitelist 管理受保护路径$esc[0m"
        Write-Host ""
    }

    # System cleanup confirmation
    if ($IncludeSystem -and -not $IsDryRun) {
        if (-not (Test-IsAdmin)) {
            Write-MoleWarning "系统清理需要管理员权限"
            Write-Host "  请以管理员身份运行 PowerShell 以进行完整清理"
            Write-Host ""
            $IncludeSystem = $false
        }
        else {
            Write-Host "$esc[32m$($script:Icons.Success)$esc[0m 正在以管理员权限运行"
            Write-Host ""
        }
    }

    # Show system info
    $winVer = Get-WindowsVersion
    Write-Host "$esc[34m$($script:Icons.Admin)$esc[0m $($winVer.Name) | 可用空间: $(Get-FreeSpace)"

    # Reset stats
    Reset-CleanupStats
    Set-DryRunMode -Enabled $IsDryRun

    # Run cleanup modules
    try {
        # User essentials (temp, logs, etc.)
        Invoke-UserCleanup -TempDaysOld 7 -LogDaysOld 7

        # Browser caches
        Clear-BrowserCaches

        # GPU shader caches (NVIDIA, AMD, Intel, DirectX) only on request: every game
        # compiles its shaders again on its next launch, which can take minutes
        if ($IncludeGpuShaders) {
            Clear-GPUShaderCaches
        }

        # Application caches
        Clear-AppCaches

        # Developer tools
        Invoke-DevToolsCleanup

        # Applications cleanup (with optional game media)
        if ($IncludeGameMedia) {
            Invoke-AppCleanup -IncludeGameMedia -GameMediaDaysOld 90
        }
        else {
            Invoke-AppCleanup
        }

        # System cleanup (if requested and admin)
        if ($IncludeSystem -and (Test-IsAdmin)) {
            Invoke-SystemCleanup
        }
    }
    catch {
        Write-MoleError "清理出错: $_"
    }
    finally {
        $script:CurrentSection.Active = $false
        Stop-Spinner
    }

    # Get final stats
    $stats = Get-CleanupStats

    # Show summary
    Show-CleanupSummary -Stats $stats -IsDryRun $IsDryRun
}

# ============================================================================
# Main Entry Point
# ============================================================================

function Main {
    # Enable debug if requested
    if ($DebugMode) {
        Enable-DebugMode
        $DebugPreference = "Continue"
    }

    # Show help
    if ($ShowHelp) {
        Show-CleanHelp
        return
    }

    # Manage whitelist
    if ($Whitelist) {
        Edit-Whitelist
        return
    }

    # Set dry-run mode
    $effectiveDryRun = $DryRun -or ($env:MOLE_DRY_RUN -eq '1')
    if ($effectiveDryRun) {
        $env:MOLE_DRY_RUN = "1"
    }
    else {
        $env:MOLE_DRY_RUN = "0"
    }

    # Run cleanup
    if (-not $effectiveDryRun -and -not (Test-CleanCanWrite -Folders @($env:LOCALAPPDATA, $env:APPDATA))) {
        exit 1
    }

    Start-Cleanup -IsDryRun $effectiveDryRun -IncludeSystem $System -IncludeGameMedia $GameMedia -IncludeGpuShaders $GpuShaders
}

# Run main
Main
# A tool's own exit status stays its own; the router returns this one.
exit 0
