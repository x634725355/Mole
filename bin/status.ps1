# Mole - Status Command
# System status monitor wrapper

#Requires -Version 5.1
[CmdletBinding()]
param(
    [Alias('h')]
    [switch]$ShowHelp,

    [switch]$Json,

    [switch]$Watch,

    [string]$Interval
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

# Script location
$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$windowsDir = Split-Path -Parent $scriptDir
$defaultBinPath = Join-Path $windowsDir "bin\status.exe"
. (Join-Path $windowsDir "lib\core\tui_binaries.ps1")

# Help
function Show-StatusHelp {
    $esc = [char]27
    Write-Host ""
    Write-Host "$esc[1;35mmo status$esc[0m - 实时系统健康监控"
    Write-Host ""
    Write-Host "$esc[33m用法:$esc[0m mo status [选项]"
    Write-Host ""
    Write-Host "$esc[33m选项:$esc[0m"
    Write-Host "  --json             以 JSON 输出一份指标快照"
    Write-Host "  --watch            以按行分隔的 JSON 持续输出快照"
    Write-Host "  --interval=2s      配合 --watch，设定采集间隔（默认 1s）"
    Write-Host "  --help             显示此帮助信息"
    Write-Host ""
    Write-Host "$esc[33m显示内容:$esc[0m"
    Write-Host "  - 系统健康评分（0-100）"
    Write-Host "  - CPU、内存、磁盘、电源、进程与网络卡片"
    Write-Host ""
    Write-Host "$esc[33m按键:$esc[0m"
    Write-Host "  c            切换显示的 CPU 核心数量"
    Write-Host "  k            显示或隐藏小鼹鼠"
    Write-Host "  q / Esc      退出"
    Write-Host ""
}

if ($ShowHelp) {
    Show-StatusHelp
    return
}

$binPath = Ensure-TuiBinary -Name "status" -WindowsDir $windowsDir -DestinationPath $defaultBinPath -SourcePath "./cmd/status/"
if (-not $binPath) {
    Write-TuiBinaryStatus "无法从 GitHub Releases 下载此版本已验证的 status 工具。" -Color Red
    Write-TuiBinaryStatus "请检查网络后重新运行 'mo status'。若已安装 Go，Mole 会在本地构建它。" -Color Yellow
    exit 1
}

# Run the binary
$binArgs = @()
if ($Json) { $binArgs += "--json" }
if ($Watch) { $binArgs += "--watch" }
if ($Interval) { $binArgs += "--interval=$Interval" }
& $binPath @binArgs

# Explicitly propagate native failures through powershell.exe -File as well
# as the executable launcher. Help returns before reaching this point.
exit $LASTEXITCODE
