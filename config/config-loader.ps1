# ==============================================================================
# Server Monitor - Centralized Configuration Loader & Validator
# Compatible with Windows PowerShell 5.1+ and PowerShell 7+
# ==============================================================================

function Import-ServerMonitorDotEnv {
    param(
        [string]$EnvFilePath
    )

    $values = New-Object 'System.Collections.Generic.Dictionary[string, string]' ([System.StringComparer]::OrdinalIgnoreCase)
    if ([string]::IsNullOrWhiteSpace($EnvFilePath) -or -not (Test-Path -LiteralPath $EnvFilePath)) {
        return $values
    }

    $lines = Get-Content -LiteralPath $EnvFilePath -Encoding UTF8 -ErrorAction SilentlyContinue
    if (-not $lines) {
        return $values
    }

    foreach ($rawLine in $lines) {
        if ($null -eq $rawLine) { continue }
        $line = $rawLine.Trim()
        if (-not $line -or $line.StartsWith("#")) { continue }

        if ($line -match '^export\s+(.+)$') {
            $line = $Matches[1].Trim()
        }

        $eqIdx = $line.IndexOf('=')
        if ($eqIdx -lt 1) { continue }

        $key = $line.Substring(0, $eqIdx).Trim()
        if (-not ($key -match '^[A-Za-z_][A-Za-z0-9_]*$')) { continue }

        $val = $line.Substring($eqIdx + 1).Trim()
        if ($val.Length -ge 2) {
            $firstChar = $val[0]
            $lastChar = $val[$val.Length - 1]
            if (($firstChar -eq '"' -and $lastChar -eq '"') -or ($firstChar -eq "'" -and $lastChar -eq "'")) {
                $val = $val.Substring(1, $val.Length - 2)
                if ($firstChar -eq '"') {
                    $val = $val -replace '\\n', "`n" -replace '\\r', "`r" -replace '\\"', '"' -replace '\\\\', '\'
                }
                $values[$key] = $val
                continue
            }
        }

        # Strip inline # comment on unquoted values (preceded by whitespace)
        $commentIdx = $val.IndexOf(" #")
        if ($commentIdx -ge 0) {
            $val = $val.Substring(0, $commentIdx).Trim()
        }
        $values[$key] = $val
    }

    return $values
}

function Resolve-ConfigValue {
    param(
        [string]$Name,
        [string]$CliOverride = "",
        $DotEnvMap = $null,
        [string]$JsonFallback = "",
        [string]$DefaultValue = ""
    )

    if (-not [string]::IsNullOrWhiteSpace($CliOverride)) {
        return @{ Value = $CliOverride.Trim(); Source = "cli" }
    }

    $envVal = [Environment]::GetEnvironmentVariable($Name)
    if (-not [string]::IsNullOrWhiteSpace($envVal)) {
        return @{ Value = $envVal.Trim(); Source = "env" }
    }

    if ($null -ne $DotEnvMap -and $DotEnvMap.ContainsKey($Name) -and -not [string]::IsNullOrWhiteSpace($DotEnvMap[$Name])) {
        return @{ Value = $DotEnvMap[$Name].Trim(); Source = "dotenv" }
    }

    if (-not [string]::IsNullOrWhiteSpace($JsonFallback)) {
        return @{ Value = $JsonFallback.Trim(); Source = "json" }
    }

    return @{ Value = $DefaultValue; Source = "default" }
}

function ConvertTo-ConfigBool {
    param(
        [string]$RawValue,
        [bool]$DefaultValue = $false,
        [string]$VarName = "",
        [System.Collections.ArrayList]$Warnings = $null
    )

    if ([string]::IsNullOrWhiteSpace($RawValue)) {
        return $DefaultValue
    }

    switch ($RawValue.Trim().ToLowerInvariant()) {
        { $_ -in @("1", "true", "yes", "sim", "on") } { return $true }
        { $_ -in @("0", "false", "no", "nao", "não", "off") } { return $false }
        default {
            if ($null -ne $Warnings -and $VarName) {
                [void]$Warnings.Add("Valor booleano invalido para $VarName ('$RawValue'). Usando padrao '$DefaultValue'.")
            }
            return $DefaultValue
        }
    }
}

function ConvertTo-ConfigInt {
    param(
        [string]$RawValue,
        [int]$DefaultValue,
        [int]$MinValue = [int]::MinValue,
        [int]$MaxValue = [int]::MaxValue,
        [string]$VarName = "",
        [bool]$RequiredRangeError = $false,
        [System.Collections.ArrayList]$Errors = $null,
        [System.Collections.ArrayList]$Warnings = $null
    )

    if ([string]::IsNullOrWhiteSpace($RawValue)) {
        return $DefaultValue
    }

    $parsed = 0
    if (-not [int]::TryParse($RawValue.Trim(), [ref]$parsed)) {
        $msg = "Valor inteiro invalido para $VarName ('$RawValue')."
        if ($RequiredRangeError -and $null -ne $Errors) {
            [void]$Errors.Add($msg)
        } elseif ($null -ne $Warnings) {
            [void]$Warnings.Add("$msg Usando padrao '$DefaultValue'.")
        }
        return $DefaultValue
    }

    if ($parsed -lt $MinValue -or $parsed -gt $MaxValue) {
        $msg = "Valor de $VarName ($parsed) fora do intervalo permitido ($MinValue..$MaxValue)."
        if ($RequiredRangeError -and $null -ne $Errors) {
            [void]$Errors.Add($msg)
        } elseif ($null -ne $Warnings) {
            [void]$Warnings.Add("$msg Ajustado para o limite permitido.")
            if ($parsed -lt $MinValue) { return $MinValue }
            return $MaxValue
        }
        return $DefaultValue
    }

    return $parsed
}

function Test-IsPlaceholderSecret {
    param([string]$SecretValue)
    if ([string]::IsNullOrWhiteSpace($SecretValue)) { return $true }
    $normalized = $SecretValue.Trim().ToLowerInvariant()
    $placeholders = @(
        "change_me_on_install",
        "your-api-key-here",
        "your-token-here",
        "replace-me",
        "changeme",
        "example-key",
        "secret-here"
    )
    return ($placeholders -contains $normalized)
}

function Get-DetectedNetworkDefaults {
    $detectedHost = if ($env:COMPUTERNAME) { $env:COMPUTERNAME.Trim() } else { [System.Net.Dns]::GetHostName() }
    if ([string]::IsNullOrWhiteSpace($detectedHost)) { $detectedHost = "SERVER-01" }

    $primaryIp = ""
    $primaryGateway = ""
    $bestScore = -1

    try {
        $netConfigs = Get-CimInstance -ClassName Win32_NetworkAdapterConfiguration -Filter "IPEnabled=True" -ErrorAction Stop
        $netAdapters = @{}
        Get-CimInstance -ClassName Win32_NetworkAdapter -ErrorAction SilentlyContinue | ForEach-Object {
            $netAdapters[$_.Index] = $_
        }

        foreach ($cfg in $netConfigs) {
            $ipv4 = ($cfg.IPAddress | Where-Object { $_ -match '^\d{1,3}(\.\d{1,3}){3}$' -and $_ -notlike '127.*' -and $_ -notlike '169.254.*' } | Select-Object -First 1)
            if (-not $ipv4) { continue }

            $gw = if ($cfg.DefaultIPGateway) {
                ($cfg.DefaultIPGateway | Where-Object { $_ -match '^\d{1,3}(\.\d{1,3}){3}$' } | Select-Object -First 1)
            } else { "" }

            $adapterObj = $netAdapters[$cfg.Index]
            $name = if ($adapterObj -and $adapterObj.NetConnectionID) { $adapterObj.NetConnectionID } else { $cfg.Description }

            $score = 0
            if ($gw) { $score += 100 }
            if ($ipv4 -match '^(192\.168\.|10\.|172\.(1[6-9]|2[0-9]|3[0-1])\.)') { $score += 50 }
            if ("$name $($cfg.Description)" -notmatch 'VPN|Virtual|Hyper-V|VMware|VirtualBox|Loopback|TAP-|TUN|WireGuard|Tailscale|ZeroTier|Hamachi') { $score += 30 }

            if ($score -gt $bestScore) {
                $bestScore = $score
                $primaryIp = $ipv4
                $primaryGateway = $gw
            }
        }
    } catch { }

    return [PSCustomObject]@{
        Hostname  = $detectedHost
        LocalIp   = $primaryIp
        Gateway   = $primaryGateway
    }
}

function Get-ServerMonitorConfig {
    param(
        [string]$ProjectRoot,
        [string]$EnvFilePath = "",
        [string]$AgentConfigPath = "",
        [int]$PortOverride = 0,
        [string]$HostOverride = "",
        [string]$ApiKeyOverride = "",
        [string]$BackupTokenOverride = "",
        [string]$ReadTokenOverride = "",
        [string]$CorsOriginOverride = "",
        [int]$OfflineThresholdOverride = 0,
        [string]$EndpointUrlOverride = "",
        [switch]$SkipNetworkDetection
    )

    if ([string]::IsNullOrWhiteSpace($ProjectRoot)) {
        $ProjectRoot = Split-Path -Parent $PSScriptRoot
    }
    if ([string]::IsNullOrWhiteSpace($EnvFilePath)) {
        $EnvFilePath = Join-Path $ProjectRoot ".env"
    }
    if ([string]::IsNullOrWhiteSpace($AgentConfigPath)) {
        $AgentConfigPath = Join-Path $ProjectRoot "agent\config.json"
    }

    $errors = New-Object System.Collections.ArrayList
    $warnings = New-Object System.Collections.ArrayList

    $dotEnv = Import-ServerMonitorDotEnv -EnvFilePath $EnvFilePath

    $jsonCfg = $null
    if (Test-Path -LiteralPath $AgentConfigPath) {
        try {
            $jsonCfg = Get-Content -LiteralPath $AgentConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
        } catch {
            [void]$warnings.Add("Nao foi possivel ler JSON de configuracao '$AgentConfigPath': $($_.Exception.Message)")
        }
    }

    $detected = if ($SkipNetworkDetection) {
        $h = if ($env:COMPUTERNAME) { $env:COMPUTERNAME.Trim() } else { "SERVER-01" }
        [PSCustomObject]@{ Hostname = $h; LocalIp = ""; Gateway = "" }
    } else {
        Get-DetectedNetworkDefaults
    }

    # Application settings
    $appNameRes = Resolve-ConfigValue -Name "APP_NAME" -DotEnvMap $dotEnv -DefaultValue "Server Monitor"
    $appEnvRes = Resolve-ConfigValue -Name "APP_ENV" -DotEnvMap $dotEnv -DefaultValue "production"
    $appEnv = $appEnvRes.Value.ToLowerInvariant()
    if ($appEnv -notin @("production", "development", "test")) {
        [void]$warnings.Add("APP_ENV invalido ('$appEnv'). Usando 'production'.")
        $appEnv = "production"
    }

    $appDebugRes = Resolve-ConfigValue -Name "APP_DEBUG" -DotEnvMap $dotEnv -DefaultValue "false"
    $appDebug = ConvertTo-ConfigBool -RawValue $appDebugRes.Value -DefaultValue $false -VarName "APP_DEBUG" -Warnings $warnings

    $logLevelRes = Resolve-ConfigValue -Name "LOG_LEVEL" -DotEnvMap $dotEnv -DefaultValue "INFO"
    $logLevel = $logLevelRes.Value.ToUpperInvariant()
    if ($logLevel -notin @("ERROR", "WARN", "INFO", "DEBUG")) {
        [void]$warnings.Add("LOG_LEVEL invalido ('$logLevel'). Usando 'INFO'.")
        $logLevel = "INFO"
    }

    # Server & Identity
    $jsonServerName = if ($jsonCfg -and $jsonCfg.serverId) { [string]$jsonCfg.serverId } else { "" }
    $serverNameRes = Resolve-ConfigValue -Name "SERVER_NAME" -DotEnvMap $dotEnv -DefaultValue ""
    $effectiveHostname = if (-not [string]::IsNullOrWhiteSpace($serverNameRes.Value)) { $serverNameRes.Value } else { $detected.Hostname }

    $serverIdRes = Resolve-ConfigValue -Name "SERVER_ID" -DotEnvMap $dotEnv -JsonFallback $jsonServerName -DefaultValue $effectiveHostname.ToLowerInvariant()
    $jsonLabel = if ($jsonCfg -and $jsonCfg.serverLabel) { [string]$jsonCfg.serverLabel } else { "" }
    $serverLabelRes = Resolve-ConfigValue -Name "SERVER_LABEL" -DotEnvMap $dotEnv -JsonFallback $jsonLabel -DefaultValue "Servidor $effectiveHostname"

    $serverHostRes = Resolve-ConfigValue -Name "SERVER_HOST" -CliOverride $HostOverride -DotEnvMap $dotEnv -DefaultValue "0.0.0.0"
    $serverHost = $serverHostRes.Value
    $parsedIp = $null
    if ($serverHost -notin @("0.0.0.0", "::", "*", "localhost") -and -not [System.Net.IPAddress]::TryParse($serverHost, [ref]$parsedIp)) {
        [void]$errors.Add("SERVER_HOST invalido ('$serverHost'). Informe '0.0.0.0', 'localhost' ou um endereco IP valido.")
    }

    # Infer port from agent/config.json endpointUrl if SERVER_PORT is not explicitly configured
    $inferredJsonPort = ""
    if ($jsonCfg -and $jsonCfg.endpointUrl) {
        try {
            $tmpUri = [System.Uri]([string]$jsonCfg.endpointUrl)
            if ($tmpUri.Port -gt 0 -and $tmpUri.Port -le 65535) {
                $inferredJsonPort = [string]$tmpUri.Port
            }
        } catch { }
    }

    $cliPortStr = if ($PortOverride -gt 0) { [string]$PortOverride } else { "" }
    $serverPortRes = Resolve-ConfigValue -Name "SERVER_PORT" -CliOverride $cliPortStr -DotEnvMap $dotEnv -JsonFallback $inferredJsonPort -DefaultValue "8080"
    $serverPort = ConvertTo-ConfigInt -RawValue $serverPortRes.Value -DefaultValue 8080 -MinValue 1 -MaxValue 65535 -VarName "SERVER_PORT" -RequiredRangeError $true -Errors $errors -Warnings $warnings

    $fallbackPortRes = Resolve-ConfigValue -Name "SERVER_FALLBACK_PORT" -DotEnvMap $dotEnv -DefaultValue "3000"
    $fallbackPort = ConvertTo-ConfigInt -RawValue $fallbackPortRes.Value -DefaultValue 3000 -MinValue 1 -MaxValue 65535 -VarName "SERVER_FALLBACK_PORT" -RequiredRangeError $true -Errors $errors -Warnings $warnings

    $localIpRes = Resolve-ConfigValue -Name "SERVER_LOCAL_IP" -DotEnvMap $dotEnv -DefaultValue ""
    $publicUrlRes = Resolve-ConfigValue -Name "SERVER_PUBLIC_URL" -DotEnvMap $dotEnv -DefaultValue ""
    if (-not [string]::IsNullOrWhiteSpace($publicUrlRes.Value)) {
        $pubUri = $null
        if (-not ([System.Uri]::TryCreate($publicUrlRes.Value, [System.UriKind]::Absolute, [ref]$pubUri)) -or ($pubUri.Scheme -notin @("http", "https"))) {
            [void]$errors.Add("SERVER_PUBLIC_URL invalida ('$($publicUrlRes.Value)'). Deve iniciar com http:// ou https://.")
        }
    }

    # Remote Access (VPN)
    $vpnEnabledRes = Resolve-ConfigValue -Name "VPN_ENABLED" -DotEnvMap $dotEnv -DefaultValue "false"
    $vpnEnabled = ConvertTo-ConfigBool -RawValue $vpnEnabledRes.Value -DefaultValue $false -VarName "VPN_ENABLED" -Warnings $warnings
    $vpnProviderRes = Resolve-ConfigValue -Name "VPN_PROVIDER" -DotEnvMap $dotEnv -DefaultValue ""
    $vpnHostRes = Resolve-ConfigValue -Name "VPN_HOST" -DotEnvMap $dotEnv -DefaultValue ""

    # Firewall & Network
    $subnetsRes = Resolve-ConfigValue -Name "FIREWALL_ALLOWED_SUBNETS" -DotEnvMap $dotEnv -DefaultValue "LocalSubnet,10.0.0.0/8,172.16.0.0/12,192.168.0.0/16"
    $firewallSubnets = @($subnetsRes.Value -split ',' | ForEach-Object { $_.Trim() } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    if ($firewallSubnets.Count -eq 0) { $firewallSubnets = @("LocalSubnet") }

    $profilesRes = Resolve-ConfigValue -Name "FIREWALL_PROFILES" -DotEnvMap $dotEnv -DefaultValue "Private,Domain"
    $firewallProfiles = @($profilesRes.Value -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ -in @("Private", "Domain", "Public") })
    if ($firewallProfiles.Count -eq 0) { $firewallProfiles = @("Private", "Domain") }

    $jsonGw = if ($jsonCfg -and $jsonCfg.gatewayToPing) { [string]$jsonCfg.gatewayToPing } else { "" }
    $gatewayRes = Resolve-ConfigValue -Name "NETWORK_GATEWAY" -DotEnvMap $dotEnv -JsonFallback $jsonGw -DefaultValue ""
    $domainRes = Resolve-ConfigValue -Name "NETWORK_DOMAIN" -DotEnvMap $dotEnv -DefaultValue ""

    # Security & Authentication
    $jsonApiKey = if ($jsonCfg -and $jsonCfg.apiKey) { [string]$jsonCfg.apiKey } else { "" }
    $apiKeyRes = Resolve-ConfigValue -Name "API_KEY" -CliOverride $ApiKeyOverride -DotEnvMap $dotEnv -JsonFallback $jsonApiKey -DefaultValue ""
    $apiKey = if (Test-IsPlaceholderSecret $apiKeyRes.Value) { "" } else { $apiKeyRes.Value }

    $jsonBackupToken = if ($jsonCfg -and $jsonCfg.backup -and $jsonCfg.backup.apiToken) { [string]$jsonCfg.backup.apiToken } else { "" }
    $backupTokenRes = Resolve-ConfigValue -Name "BACKUP_API_TOKEN" -CliOverride $BackupTokenOverride -DotEnvMap $dotEnv -JsonFallback $jsonBackupToken -DefaultValue ""
    $backupToken = if (Test-IsPlaceholderSecret $backupTokenRes.Value) { "" } else { $backupTokenRes.Value }
    if ([string]::IsNullOrWhiteSpace($backupToken) -and -not [string]::IsNullOrWhiteSpace($apiKey)) {
        $backupToken = $apiKey
    }

    $readTokenRes = Resolve-ConfigValue -Name "DASHBOARD_READ_TOKEN" -CliOverride $ReadTokenOverride -DotEnvMap $dotEnv -DefaultValue ""
    $readToken = if (Test-IsPlaceholderSecret $readTokenRes.Value) { "" } else { $readTokenRes.Value }

    $corsOriginRes = Resolve-ConfigValue -Name "CORS_ORIGIN" -CliOverride $CorsOriginOverride -DotEnvMap $dotEnv -DefaultValue ""
    $redactRes = Resolve-ConfigValue -Name "REDACT_SENSITIVE_METRICS" -DotEnvMap $dotEnv -DefaultValue "false"
    $redactSensitive = ConvertTo-ConfigBool -RawValue $redactRes.Value -DefaultValue $false -VarName "REDACT_SENSITIVE_METRICS" -Warnings $warnings

    # Monitoring & Backup
    $jsonIntervalMs = if ($jsonCfg -and $jsonCfg.intervalSeconds) { [string]([int]$jsonCfg.intervalSeconds * 1000) } else { "" }
    $monIntervalRes = Resolve-ConfigValue -Name "MONITORING_INTERVAL" -DotEnvMap $dotEnv -JsonFallback $jsonIntervalMs -DefaultValue "5000"
    $monIntervalMs = ConvertTo-ConfigInt -RawValue $monIntervalRes.Value -DefaultValue 5000 -MinValue 2000 -MaxValue 3600000 -VarName "MONITORING_INTERVAL" -Warnings $warnings
    $intervalSeconds = [Math]::Max(2, [int][Math]::Round($monIntervalMs / 1000.0))

    $pollIntervalRes = Resolve-ConfigValue -Name "FRONTEND_POLL_INTERVAL" -DotEnvMap $dotEnv -DefaultValue "3000"
    $pollIntervalMs = ConvertTo-ConfigInt -RawValue $pollIntervalRes.Value -DefaultValue 3000 -MinValue 1000 -MaxValue 60000 -VarName "FRONTEND_POLL_INTERVAL" -Warnings $warnings

    $cliThreshStr = if ($OfflineThresholdOverride -gt 0) { [string]$OfflineThresholdOverride } else { "" }
    $offlineThreshRes = Resolve-ConfigValue -Name "OFFLINE_THRESHOLD_SECONDS" -CliOverride $cliThreshStr -DotEnvMap $dotEnv -DefaultValue "20"
    $offlineThreshSec = ConvertTo-ConfigInt -RawValue $offlineThreshRes.Value -DefaultValue 20 -MinValue 5 -MaxValue 3600 -VarName "OFFLINE_THRESHOLD_SECONDS" -Warnings $warnings

    $jsonEndpoint = if ($jsonCfg -and $jsonCfg.endpointUrl) { [string]$jsonCfg.endpointUrl } else { "" }
    $defaultEndpoint = "http://127.0.0.1:$serverPort/api/metrics"
    $endpointRes = Resolve-ConfigValue -Name "AGENT_ENDPOINT_URL" -CliOverride $EndpointUrlOverride -DotEnvMap $dotEnv -JsonFallback $jsonEndpoint -DefaultValue $defaultEndpoint
    $agentEndpointUrl = $endpointRes.Value
    $epUri = $null
    if (-not ([System.Uri]::TryCreate($agentEndpointUrl, [System.UriKind]::Absolute, [ref]$epUri)) -or ($epUri.Scheme -notin @("http", "https"))) {
        [void]$errors.Add("AGENT_ENDPOINT_URL invalida ('$agentEndpointUrl'). Deve ser uma URL http:// ou https:// valida.")
    }

    $jsonBackupLabel = if ($jsonCfg -and $jsonCfg.backup -and $jsonCfg.backup.label) { [string]$jsonCfg.backup.label } else { "" }
    $backupLabelRes = Resolve-ConfigValue -Name "BACKUP_LABEL" -DotEnvMap $dotEnv -JsonFallback $jsonBackupLabel -DefaultValue "Rotina de Backup"

    $jsonWarnH = if ($jsonCfg -and $jsonCfg.backup -and $jsonCfg.backup.warnAfterHours) { [string]$jsonCfg.backup.warnAfterHours } else { "" }
    $backupWarnRes = Resolve-ConfigValue -Name "BACKUP_WARN_HOURS" -DotEnvMap $dotEnv -JsonFallback $jsonWarnH -DefaultValue "24"
    $backupWarnH = ConvertTo-ConfigInt -RawValue $backupWarnRes.Value -DefaultValue 24 -MinValue 1 -MaxValue 8760 -VarName "BACKUP_WARN_HOURS" -Warnings $warnings

    $jsonCritH = if ($jsonCfg -and $jsonCfg.backup -and $jsonCfg.backup.criticalAfterHours) { [string]$jsonCfg.backup.criticalAfterHours } else { "" }
    $backupCritRes = Resolve-ConfigValue -Name "BACKUP_CRITICAL_HOURS" -DotEnvMap $dotEnv -JsonFallback $jsonCritH -DefaultValue "48"
    $backupCritH = ConvertTo-ConfigInt -RawValue $backupCritRes.Value -DefaultValue 48 -MinValue 1 -MaxValue 8760 -VarName "BACKUP_CRITICAL_HOURS" -Warnings $warnings

    if ($backupCritH -lt $backupWarnH) {
        [void]$warnings.Add("BACKUP_CRITICAL_HOURS ($backupCritH) menor que BACKUP_WARN_HOURS ($backupWarnH). Ajustado para $backupWarnH.")
        $backupCritH = $backupWarnH
    }

    # Watched services & backup paths from agent/config.json (or safe generic defaults)
    $watchedServices = @(
        @{ name = "LanmanServer"; label = "Compartilhamento (SMB)" },
        @{ name = "TermService";  label = "Area de Trabalho Remota" },
        @{ name = "Spooler";      label = "Spooler de Impressao" }
    )
    if ($jsonCfg -and $jsonCfg.watchedServices) {
        $watchedServices = @($jsonCfg.watchedServices)
    }

    $backupLogPaths = @()
    if ($jsonCfg -and $jsonCfg.backup -and $jsonCfg.backup.logPaths) {
        $backupLogPaths = @($jsonCfg.backup.logPaths)
    }

    $backupDestPaths = @()
    if ($jsonCfg -and $jsonCfg.backup -and $jsonCfg.backup.destinationPaths) {
        $backupDestPaths = @($jsonCfg.backup.destinationPaths)
    }

    $backupTaskKeywords = @("FreeFileSync", "FileSync", "RealTimeSync", "Backup")
    if ($jsonCfg -and $jsonCfg.backup -and $jsonCfg.backup.taskNameContains -and $jsonCfg.backup.taskNameContains.Count -gt 0) {
        $backupTaskKeywords = @($jsonCfg.backup.taskNameContains)
    }

    # Installation & Localization
    $installPathRes = Resolve-ConfigValue -Name "INSTALL_PATH" -DotEnvMap $dotEnv -DefaultValue "C:/ServerMonitor"
    $taskPrefixRes = Resolve-ConfigValue -Name "SERVICE_TASK_PREFIX" -DotEnvMap $dotEnv -DefaultValue "ServerMonitor"
    $taskPrefix = ($taskPrefixRes.Value -replace '[^A-Za-z0-9_-]', '')
    if ([string]::IsNullOrWhiteSpace($taskPrefix)) { $taskPrefix = "ServerMonitor" }

    $tzRes = Resolve-ConfigValue -Name "TIMEZONE" -DotEnvMap $dotEnv -DefaultValue "America/Sao_Paulo"
    $langRes = Resolve-ConfigValue -Name "LANGUAGE" -DotEnvMap $dotEnv -DefaultValue "pt-BR"

    return [PSCustomObject]@{
        ProjectRoot             = $ProjectRoot
        EnvFilePath             = $EnvFilePath
        AgentConfigPath         = $AgentConfigPath
        AppName                 = $appNameRes.Value
        AppEnv                  = $appEnv
        AppDebug                = $appDebug
        LogLevel                = $logLevel
        ServerId                = $serverIdRes.Value
        ServerName              = $serverNameRes.Value
        EffectiveHostname       = $effectiveHostname
        ServerLabel             = $serverLabelRes.Value
        AutoDetectedHost        = $detected.Hostname
        AutoDetectedIp          = $detected.LocalIp
        AutoDetectedGateway     = $detected.Gateway
        ServerHost              = $serverHost
        ServerPort              = $serverPort
        ServerFallbackPort      = $fallbackPort
        ServerLocalIp           = $localIpRes.Value
        ServerPublicUrl         = $publicUrlRes.Value
        VpnEnabled              = $vpnEnabled
        VpnProvider             = $vpnProviderRes.Value
        VpnHost                 = $vpnHostRes.Value
        FirewallAllowedSubnets  = $firewallSubnets
        FirewallProfiles        = $firewallProfiles
        NetworkGateway          = $gatewayRes.Value
        NetworkDomain           = $domainRes.Value
        ApiKey                  = $apiKey
        BackupApiToken          = $backupToken
        DashboardReadToken      = $readToken
        CorsOrigin              = $corsOriginRes.Value
        RedactSensitiveMetrics  = $redactSensitive
        MonitoringIntervalMs    = $monIntervalMs
        IntervalSeconds         = $intervalSeconds
        FrontendPollIntervalMs  = $pollIntervalMs
        OfflineThresholdSeconds = $offlineThreshSec
        AgentEndpointUrl        = $agentEndpointUrl
        BackupLabel             = $backupLabelRes.Value
        BackupWarnHours         = $backupWarnH
        BackupCriticalHours     = $backupCritH
        WatchedServices         = $watchedServices
        BackupLogPaths          = $backupLogPaths
        BackupDestinationPaths  = $backupDestPaths
        BackupTaskKeywords      = $backupTaskKeywords
        InstallPath             = $installPathRes.Value
        ServiceTaskPrefix       = $taskPrefix
        DashboardTaskName       = "${taskPrefix}Dashboard"
        AgentTaskName           = "${taskPrefix}Agente"
        Timezone                = $tzRes.Value
        Language                = $langRes.Value
        ValidationErrors        = @($errors.ToArray())
        ValidationWarnings      = @($warnings.ToArray())
    }
}

function Get-ServerMonitorPublicConfig {
    param(
        [Parameter(Mandatory = $true)]$Config,
        [int]$ActivePort = 0
    )

    $portToShow = if ($ActivePort -gt 0) { $ActivePort } else { [int]$Config.ServerPort }
    $authRequired = -not [string]::IsNullOrWhiteSpace($Config.DashboardReadToken)

    $publicObj = [ordered]@{
        ok                      = $true
        appName                 = $Config.AppName
        language                = $Config.Language
        timezone                = $Config.Timezone
        pollIntervalMs          = [int]$Config.FrontendPollIntervalMs
        offlineThresholdSeconds = [int]$Config.OfflineThresholdSeconds
        backupWarnHours         = [int]$Config.BackupWarnHours
        backupCriticalHours     = [int]$Config.BackupCriticalHours
        authRequired            = $authRequired
    }

    if (-not $authRequired) {
        $conn = [ordered]@{
            port       = $portToShow
            vpnEnabled = [bool]$Config.VpnEnabled
        }
        if (-not [string]::IsNullOrWhiteSpace($Config.ServerName)) {
            $conn["serverName"] = $Config.ServerName
        }
        if (-not [string]::IsNullOrWhiteSpace($Config.ServerLocalIp)) {
            $conn["localIp"] = $Config.ServerLocalIp
        }
        if (-not [string]::IsNullOrWhiteSpace($Config.ServerPublicUrl)) {
            $conn["publicUrl"] = $Config.ServerPublicUrl
        }
        if (-not [string]::IsNullOrWhiteSpace($Config.NetworkDomain)) {
            $conn["customDomain"] = $Config.NetworkDomain
        }
        if ($Config.VpnEnabled -and -not [string]::IsNullOrWhiteSpace($Config.VpnHost)) {
            $conn["vpnHost"] = $Config.VpnHost
            if (-not [string]::IsNullOrWhiteSpace($Config.VpnProvider)) {
                $conn["vpnProvider"] = $Config.VpnProvider
            }
        }
        $publicObj["connection"] = $conn
    }

    return $publicObj
}
