# Mole - Analyze Command
# Disk space analyzer wrapper

#Requires -Version 5.1
[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [string]$Path,
    
    [Alias('h')]
    [switch]$ShowHelp,

    [switch]$Json,

    [Alias('d')]
    [switch]$DebugMode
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
$defaultBinPath = Join-Path $windowsDir "bin\analyze.exe"
. (Join-Path $windowsDir "lib\core\tui_binaries.ps1")

# Help
function Show-AnalyzeHelp {
    $esc = [char]27
    Write-Host ""
    Write-Host "$esc[1;35mmo analyze$esc[0m - 交互式磁盘空间分析工具"
    Write-Host ""
    Write-Host "$esc[33m用法:$esc[0m mo analyze [选项] [路径]"
    Write-Host ""
    Write-Host "$esc[33m选项:$esc[0m"
    Write-Host "  [路径]     要分析的路径（默认显示文件夹与磁盘概览）"
    Write-Host "  --json     以 JSON 输出分析结果，而不是打开交互界面"
    Write-Host "  --help     显示此帮助信息"
    Write-Host ""
    Write-Host "$esc[33m按键:$esc[0m"
    Write-Host "  Up/Down          上下移动条目"
    Write-Host "  Enter/Right      打开文件夹"
    Write-Host "  Left/Backspace   返回上一级"
    Write-Host "  Space            选择"
    Write-Host "  Delete           将所选项移到回收站"
    Write-Host "  T                查看最大文件"
    Write-Host "  /                筛选"
    Write-Host "  O / F / P        打开、在资源管理器中显示、预览"
    Write-Host "  R                刷新"
    Write-Host "  Esc              返回"
    Write-Host "  Q                退出"
    Write-Host ""
}

if ($ShowHelp) {
    Show-AnalyzeHelp
    return
}

$binPath = Ensure-TuiBinary -Name "analyze" -WindowsDir $windowsDir -DestinationPath $defaultBinPath -SourcePath "./cmd/analyze/"
if (-not $binPath) {
    Write-TuiBinaryStatus "无法从 GitHub Releases 下载此版本已验证的 analyze 工具。" -Color Red
    Write-TuiBinaryStatus "请检查网络后重新运行 'mo analyze'。若已安装 Go，Mole 会在本地构建它。" -Color Yellow
    exit 1
}

$previousDebug = $env:MOLE_DEBUG
if ($DebugMode) { $env:MOLE_DEBUG = "1" }

# Pass the path for this run only: without one the analyzer opens the overview,
# so a path left in the session by an earlier run must not leak into the next.
$previousPath = $env:MO_ANALYZE_PATH
$env:MO_ANALYZE_PATH = $Path
# --json makes the analyzer print one JSON object and exit without the TUI.
$binArgs = @()
if ($Json) { $binArgs += "--json" }
try {
    & $binPath @binArgs
}
finally {
    $env:MO_ANALYZE_PATH = $previousPath
    $env:MOLE_DEBUG = $previousDebug
}

# Explicitly propagate native failures through powershell.exe -File as well
# as the executable launcher. Help returns before reaching this point.
exit $LASTEXITCODE
