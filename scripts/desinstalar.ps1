param(
    [string]$EnvFile = ""
)

try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }
$isAdmin = ([Security.Principal.WindowsPrincipal] [Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) {
    Write-Host "ERRO: Execute como ADMINISTRADOR." -ForegroundColor Red
    exit 1
}

$ProjectRoot = Split-Path -Parent $PSScriptRoot
$ConfigLoaderPath = Join-Path $ProjectRoot "config\config-loader.ps1"
$taskNames = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
$appName = "Server Monitor"

if (Test-Path -LiteralPath $ConfigLoaderPath) {
    . $ConfigLoaderPath
    $appCfg = Get-ServerMonitorConfig -ProjectRoot $ProjectRoot -EnvFilePath $EnvFile -SkipNetworkDetection
    $appName = $appCfg.AppName
    [void]$taskNames.Add($appCfg.DashboardTaskName)
    [void]$taskNames.Add($appCfg.AgentTaskName)
} else {
    [void]$taskNames.Add("ServerMonitorDashboard")
    [void]$taskNames.Add("ServerMonitorAgente")
}

try {
    Get-ScheduledTask -TaskPath "\" -ErrorAction SilentlyContinue | ForEach-Object {
        $actText = (($_.Actions | ForEach-Object { "$($_.Execute) $($_.Arguments)" }) -join " ")
        if ($actText -match '(?i)(local-server\.ps1|server-agent\.ps1)') {
            [void]$taskNames.Add($_.TaskName)
        }
    }
} catch { }

foreach ($tName in $taskNames) {
    try {
        $existing = Get-ScheduledTask -TaskName $tName -ErrorAction SilentlyContinue
        if ($existing) {
            Stop-ScheduledTask -TaskName $tName -ErrorAction SilentlyContinue
            Unregister-ScheduledTask -TaskName $tName -Confirm:$false -ErrorAction SilentlyContinue
            Write-Host "[OK] Tarefa '$tName' removida." -ForegroundColor Green
        }
    } catch { }
}

try {
    Remove-NetFirewallRule -Group "ServerMonitor" -ErrorAction SilentlyContinue
} catch { }
Remove-NetFirewallRule -DisplayName "$appName - Dashboard Local*" -ErrorAction SilentlyContinue
Remove-NetFirewallRule -DisplayName "Server Monitor - Dashboard Local*" -ErrorAction SilentlyContinue

Write-Host "[OK] Regra(s) de firewall removida(s)." -ForegroundColor Green
Write-Host "Desinstalacao concluida." -ForegroundColor Cyan
