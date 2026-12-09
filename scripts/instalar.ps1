param(
    [int]$PreferredPort = 0,
    [string]$EnvFile = ""
)

$ErrorActionPreference = "Stop"
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }

$isAdmin = ([Security.Principal.WindowsPrincipal] [Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) {
    Write-Host "ERRO: Execute este instalador como ADMINISTRADOR no servidor." -ForegroundColor Red
    exit 1
}

$ProjectRoot = Split-Path -Parent $PSScriptRoot
$ConfigLoaderPath = Join-Path $ProjectRoot "config\config-loader.ps1"
$ServerScript = Join-Path $ProjectRoot "server\local-server.ps1"
$AgentScript = Join-Path $ProjectRoot "agent\server-agent.ps1"
$ConfigPath = Join-Path $ProjectRoot "agent\config.json"
$ConfigExamplePath = Join-Path $ProjectRoot "agent\config.example.json"

if (-not (Test-Path -LiteralPath $ConfigLoaderPath) -or -not (Test-Path -LiteralPath $ServerScript) -or -not (Test-Path -LiteralPath $AgentScript)) {
    Write-Host "ERRO: Execute este arquivo dentro da pasta completa do projeto (com 'config', 'server', 'agent' e 'public')." -ForegroundColor Red
    exit 1
}

if (-not (Test-Path -LiteralPath $ConfigPath)) {
    if (Test-Path -LiteralPath $ConfigExamplePath) {
        Copy-Item -LiteralPath $ConfigExamplePath -Destination $ConfigPath -Force
        Write-Host "[OK] agent\config.json criado a partir de agent\config.example.json." -ForegroundColor Green
    } else {
        Write-Host "ERRO: Arquivo agent\config.json (ou agent\config.example.json) nao encontrado." -ForegroundColor Red
        exit 1
    }
}

. $ConfigLoaderPath

$appCfg = Get-ServerMonitorConfig -ProjectRoot $ProjectRoot -EnvFilePath $EnvFile -AgentConfigPath $ConfigPath -PortOverride $PreferredPort
foreach ($w in $appCfg.ValidationWarnings) {
    Write-Host "[AVISO CONFIG] $w" -ForegroundColor Yellow
}
if ($appCfg.ValidationErrors.Count -gt 0) {
    foreach ($errMsg in $appCfg.ValidationErrors) {
        Write-Host "[ERRO CONFIG] $errMsg" -ForegroundColor Red
    }
    exit 1
}

function New-RandomHexToken {
    param([int]$Bytes = 32)
    $buf = New-Object byte[] $Bytes
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try { $rng.GetBytes($buf) } finally { $rng.Dispose() }
    return ([System.BitConverter]::ToString($buf) -replace '-', '').ToLowerInvariant()
}

$targetPort = if ($PreferredPort -gt 0) { $PreferredPort } else { [int]$appCfg.ServerPort }
$fallbackPort = [int]$appCfg.ServerFallbackPort
$dashTaskName = $appCfg.DashboardTaskName
$agentTaskName = $appCfg.AgentTaskName

Write-Host ""
Write-Host "==================================================================" -ForegroundColor Cyan
Write-Host "  $($appCfg.AppName) - Instalador Completo no Servidor (Local)" -ForegroundColor White
Write-Host "==================================================================" -ForegroundColor Cyan
Write-Host ""

# 1. Localiza e para tarefas antigas (incluindo nomes legados vinculados a estes scripts)
$tasksToStop = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
[void]$tasksToStop.Add($dashTaskName)
[void]$tasksToStop.Add($agentTaskName)

$legacyTaskNames = @()
try {
    $allRootTasks = Get-ScheduledTask -TaskPath "\" -ErrorAction SilentlyContinue
    foreach ($t in $allRootTasks) {
        $actText = (($t.Actions | ForEach-Object { "$($_.Execute) $($_.Arguments)" }) -join " ")
        if ($actText -match '(?i)(local-server\.ps1|server-agent\.ps1)') {
            [void]$tasksToStop.Add($t.TaskName)
            if ($t.TaskName -ne $dashTaskName -and $t.TaskName -ne $agentTaskName) {
                $legacyTaskNames += $t.TaskName
            }
        }
    }
} catch { }

foreach ($tName in $tasksToStop) {
    try {
        $existing = Get-ScheduledTask -TaskName $tName -ErrorAction SilentlyContinue
        if ($existing) {
            Stop-ScheduledTask -TaskName $tName -ErrorAction SilentlyContinue
        }
    } catch { }
}
Start-Sleep -Milliseconds 600

# 2. Testa a porta configurada; faz fallback caso esteja ocupada
$chosenPort = $targetPort
try {
    $testListener = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Any, $targetPort)
    $testListener.Start()
    $testListener.Stop()
    Write-Host "[OK] Porta $targetPort livre!" -ForegroundColor Green
} catch {
    $chosenPort = $fallbackPort
    Write-Host "[AVISO] A porta $targetPort ja esta em uso por outro programa. Usando a porta $chosenPort." -ForegroundColor Yellow
}

# 3. Atualiza agent\config.json preservando chaves existentes validas
$cfgJson = Get-Content -LiteralPath $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
$cfgJson.endpointUrl = "http://127.0.0.1:$chosenPort/api/metrics"

if ([string]::IsNullOrWhiteSpace($cfgJson.apiKey) -or (Test-IsPlaceholderSecret ([string]$cfgJson.apiKey))) {
    $cfgJson.apiKey = if (-not [string]::IsNullOrWhiteSpace($appCfg.ApiKey)) { $appCfg.ApiKey } else { New-RandomHexToken -Bytes 32 }
    Write-Host "[OK] Nova chave apiKey configurada em agent\config.json." -ForegroundColor Green
}
if ($cfgJson.backup -and ([string]::IsNullOrWhiteSpace($cfgJson.backup.apiToken) -or (Test-IsPlaceholderSecret ([string]$cfgJson.backup.apiToken)))) {
    $cfgJson.backup.apiToken = if (-not [string]::IsNullOrWhiteSpace($appCfg.BackupApiToken)) { $appCfg.BackupApiToken } else { New-RandomHexToken -Bytes 32 }
    Write-Host "[OK] Novo token de backup configurado em agent\config.json." -ForegroundColor Green
}

$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
[System.IO.File]::WriteAllText($ConfigPath, ($cfgJson | ConvertTo-Json -Depth 6), $utf8NoBom)
Write-Host "[OK] agent\config.json atualizado para: $($cfgJson.endpointUrl)" -ForegroundColor Green

# 4. Cria regra de Firewall configuravel (sem sub-redes VPN hardcoded)
$RuleName = "$($appCfg.AppName) - Dashboard Local (Porta $chosenPort)"
try {
    Remove-NetFirewallRule -Group "ServerMonitor" -ErrorAction SilentlyContinue
} catch { }
Remove-NetFirewallRule -DisplayName "$($appCfg.AppName) - Dashboard Local*" -ErrorAction SilentlyContinue

New-NetFirewallRule `
    -DisplayName $RuleName `
    -Group "ServerMonitor" `
    -Direction Inbound `
    -Protocol TCP `
    -LocalPort $chosenPort `
    -RemoteAddress $appCfg.FirewallAllowedSubnets `
    -Action Allow `
    -Profile $appCfg.FirewallProfiles `
    -ErrorAction Stop | Out-Null
Write-Host "[OK] Regra de Firewall liberada na porta $chosenPort (Perfis: $($appCfg.FirewallProfiles -join ', '))." -ForegroundColor Green

# 5. Remove tarefas antigas duplicadas (caso migradas) e registra as tarefas atuais
foreach ($oldTask in $legacyTaskNames) {
    try {
        Unregister-ScheduledTask -TaskName $oldTask -Confirm:$false -ErrorAction SilentlyContinue
        Write-Host "[OK] Tarefa legada '$oldTask' migrada para o novo prefixo." -ForegroundColor Gray
    } catch { }
}

$principal = New-ScheduledTaskPrincipal -UserId "SYSTEM" -LogonType ServiceAccount -RunLevel Highest
$trigger = New-ScheduledTaskTrigger -AtStartup
$settings = New-ScheduledTaskSettingsSet `
    -AllowStartIfOnBatteries `
    -DontStopIfGoingOnBatteries `
    -RestartCount 999 `
    -RestartInterval (New-TimeSpan -Minutes 1) `
    -ExecutionTimeLimit (New-TimeSpan -Days 0)

$dashArgs = "-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$ServerScript`" -Port $chosenPort"
if (-not [string]::IsNullOrWhiteSpace($EnvFile)) {
    $dashArgs += " -EnvFile `"$EnvFile`""
}
$dashAction = New-ScheduledTaskAction -Execute "powershell.exe" -Argument $dashArgs
Register-ScheduledTask -TaskName $dashTaskName -Action $dashAction -Trigger $trigger -Principal $principal -Settings $settings -Force | Out-Null

$agentArgs = "-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$AgentScript`""
if (-not [string]::IsNullOrWhiteSpace($EnvFile)) {
    $agentArgs += " -EnvFile `"$EnvFile`""
}
$agentAction = New-ScheduledTaskAction -Execute "powershell.exe" -Argument $agentArgs
Register-ScheduledTask -TaskName $agentTaskName -Action $agentAction -Trigger $trigger -Principal $principal -Settings $settings -Force | Out-Null

Write-Host "[OK] Servicos automaticos '$dashTaskName' e '$agentTaskName' registrados." -ForegroundColor Green

# 6. Inicia os dois servicos
Start-ScheduledTask -TaskName $dashTaskName
Start-Sleep -Seconds 3
Start-ScheduledTask -TaskName $agentTaskName

$hostLower = ($appCfg.EffectiveHostname).ToLowerInvariant()
$portSuffix = if ($chosenPort -eq 80) { "" } else { ":$chosenPort" }

$ips = @()
try {
    $ips = @(Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
        Where-Object { $_.IPAddress -notlike "127.*" -and $_.IPAddress -notlike "169.254.*" } |
        Select-Object -ExpandProperty IPAddress)
} catch { }

Write-Host ""
Write-Host "==================================================================" -ForegroundColor Green
Write-Host "  INSTALACAO CONCLUIDA COM SUCESSO!" -ForegroundColor Green
Write-Host "==================================================================" -ForegroundColor Green
Write-Host "  A Dashboard e o Agente agora rodam em segundo plano" -ForegroundColor White
Write-Host "  e iniciam automaticamente sempre que o servidor ligar." -ForegroundColor White
Write-Host ""
Write-Host "  Acesse de qualquer dispositivo autorizado na rede por:" -ForegroundColor Cyan
Write-Host "    -> http://${hostLower}${portSuffix}" -ForegroundColor Yellow
foreach ($ip in $ips) {
    Write-Host "    -> http://${ip}${portSuffix}" -ForegroundColor Yellow
}
if ($appCfg.NetworkDomain) {
    Write-Host "    -> http://$($appCfg.NetworkDomain)${portSuffix}" -ForegroundColor Yellow
}
if ($appCfg.VpnEnabled -and $appCfg.VpnHost) {
    Write-Host "    -> http://$($appCfg.VpnHost)${portSuffix} (VPN)" -ForegroundColor Yellow
}
Write-Host ""
