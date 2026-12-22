# Mole - History Command
# Review recent cleanup, purge, optimize and uninstall activity.

#Requires -Version 5.1
[CmdletBinding(PositionalBinding = $false)]
param(
    [Alias('h')]
    [switch]$ShowHelp,

    [switch]$Json,

    # `--limit=20` arrives as the value; `--limit 20` as a switch plus the next word.
    $Limit,

    [Parameter(ValueFromRemainingArguments)]
    [string[]]$Rest
)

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

$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$libDir = Join-Path (Split-Path -Parent $scriptDir) "lib"
. "$libDir\core\base.ps1"
. "$libDir\core\log.ps1"
. "$libDir\core\history.ps1"

function Show-HistoryHelp {
    Write-Host "用法: mo history [选项]"
    Write-Host ""
    Write-Host "查看最近的 Mole 清理与删除活动。"
    Write-Host ""
    Write-Host "选项:"
    Write-Host "  --json           以 JSON 输出历史记录"
    Write-Host "  --limit N        显示最近 N 条记录，范围 1-200"
    Write-Host "  -h, --help       显示此帮助信息"
}

if ($ShowHelp) {
    Show-HistoryHelp
    return
}

$extra = @($Rest | Where-Object { $null -ne $_ })
$limitValue = $script:MoleHistoryDefaultLimit
if ($null -ne $Limit) {
    $raw = if ($Limit -is [bool] -or $Limit -is [switch]) {
        if ($extra.Count -eq 0) {
            Write-Host "--limit 缺少参数值"
            exit 2
        }
        $first = $extra[0]
        $extra = @($extra | Select-Object -Skip 1)
        $first
    }
    else { [string]$Limit }
    $limitValue = ConvertTo-MoleHistoryLimit $raw
    if ($null -eq $limitValue) {
        Write-Host "无效的 --limit 取值: $raw"
        exit 2
    }
}
if ($extra.Count -gt 0) {
    Write-Host "mo history 收到意外参数: $($extra[0])"
    Write-Host "运行 'mo history --help' 查看用法。"
    exit 2
}

$logPath = $script:MoleOperationsLogFile
$history = Read-MoleHistory -Path $logPath
if ($Json) {
    ConvertTo-MoleHistoryJson -History $history -Limit $limitValue -LogPath $logPath
}
else {
    Show-MoleHistoryText -History $history -Limit $limitValue -LogPath $logPath
}
