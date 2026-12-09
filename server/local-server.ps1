param(
    [int]$Port = 0,
    [string]$ApiKey = "",
    [string]$BackupToken = "",
    [string]$CorsOrigin = "",
    [int]$OfflineThresholdSeconds = 0,
    [string]$BindHost = "",
    [string]$ReadToken = "",
    [string]$EnvFile = "",
    [string]$ConfigPath = "",
    [string]$DataDir = ""
)

$ErrorActionPreference = "Stop"
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }

$ProjectRoot = Split-Path -Parent $PSScriptRoot
$ConfigLoaderPath = Join-Path $ProjectRoot "config\config-loader.ps1"
if (-not (Test-Path -LiteralPath $ConfigLoaderPath)) {
    Write-Error "Modulo de configuracao nao encontrado em: $ConfigLoaderPath"
    exit 1
}
. $ConfigLoaderPath

$cfg = Get-ServerMonitorConfig `
    -ProjectRoot $ProjectRoot `
    -EnvFilePath $EnvFile `
    -AgentConfigPath $ConfigPath `
    -PortOverride $Port `
    -HostOverride $BindHost `
    -ApiKeyOverride $ApiKey `
    -BackupTokenOverride $BackupToken `
    -ReadTokenOverride $ReadToken `
    -CorsOriginOverride $CorsOrigin `
    -OfflineThresholdOverride $OfflineThresholdSeconds

$PublicDir = Join-Path $ProjectRoot "public"
if ([string]::IsNullOrWhiteSpace($DataDir)) {
    $DataDir = Join-Path $ProjectRoot "data"
}
$BackupDataFile = Join-Path $DataDir "backup-history.json"
$ErrorLogFile = Join-Path $DataDir "server-error.log"
$BootLogFile = Join-Path $DataDir "server-boot.log"

function Write-ServerBootLog {
    param([string]$Message)
    try {
        if (-not (Test-Path -LiteralPath $DataDir)) { New-Item -ItemType Directory -Path $DataDir -Force | Out-Null }
        $stamp = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
        Add-Content -LiteralPath $BootLogFile -Value "[$stamp] $Message" -Encoding UTF8
    } catch { }
}

function Write-ServerErrorLog {
    param([string]$Message)
    try {
        if (-not (Test-Path -LiteralPath $DataDir)) { New-Item -ItemType Directory -Path $DataDir -Force | Out-Null }
        $stamp = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
        Add-Content -LiteralPath $ErrorLogFile -Value "[$stamp] $Message" -Encoding UTF8
    } catch { }
}

foreach ($w in $cfg.ValidationWarnings) {
    Write-Host "[AVISO CONFIG] $w" -ForegroundColor Yellow
}

if ($cfg.ValidationErrors.Count -gt 0) {
    foreach ($errMsg in $cfg.ValidationErrors) {
        Write-ServerErrorLog "Erro de configuracao: $errMsg"
        Write-Host "[ERRO CONFIG] $errMsg" -ForegroundColor Red
    }
    exit 1
}

$activePort = [int]$cfg.ServerPort
$activeBindHost = [string]$cfg.ServerHost
$activeApiKey = [string]$cfg.ApiKey
$activeBackupToken = [string]$cfg.BackupApiToken
$activeReadToken = [string]$cfg.DashboardReadToken
$activeCorsOrigin = [string]$cfg.CorsOrigin
$activeOfflineThreshold = [int]$cfg.OfflineThresholdSeconds
$activeWarnHours = [int]$cfg.BackupWarnHours
$activeCritHours = [int]$cfg.BackupCriticalHours
$activeDebug = [bool]$cfg.AppDebug
$activeLogLevel = [string]$cfg.LogLevel

try {
    if (-not (Test-Path -LiteralPath $DataDir)) { New-Item -ItemType Directory -Path $DataDir -Force | Out-Null }
    Set-Content -LiteralPath $BootLogFile -Value "[$( (Get-Date).ToString('yyyy-MM-dd HH:mm:ss') )] 1-init Host=$activeBindHost Port=$activePort PID=$PID" -Encoding UTF8
} catch { }

if (-not (Test-Path -LiteralPath $PublicDir)) {
    Write-ServerErrorLog "Pasta 'public' nao encontrada em: $PublicDir"
    Write-Error "Pasta 'public' nao encontrada em: $PublicDir"
    exit 1
}

$publicConfigObj = Get-ServerMonitorPublicConfig -Config $cfg -ActivePort $activePort
$publicConfigJson = $publicConfigObj | ConvertTo-Json -Depth 6 -Compress

$unlockedPublicConfigObj = [ordered]@{
    ok                      = $true
    appName                 = $cfg.AppName
    language                = $cfg.Language
    timezone                = $cfg.Timezone
    pollIntervalMs          = [int]$cfg.FrontendPollIntervalMs
    offlineThresholdSeconds = [int]$cfg.OfflineThresholdSeconds
    backupWarnHours         = [int]$cfg.BackupWarnHours
    backupCriticalHours     = [int]$cfg.BackupCriticalHours
    authRequired            = (-not [string]::IsNullOrWhiteSpace($activeReadToken))
    connection              = [ordered]@{
        port       = $activePort
        vpnEnabled = [bool]$cfg.VpnEnabled
    }
}
if (-not [string]::IsNullOrWhiteSpace($cfg.ServerName)) { $unlockedPublicConfigObj.connection["serverName"] = $cfg.ServerName }
if (-not [string]::IsNullOrWhiteSpace($cfg.ServerLocalIp)) { $unlockedPublicConfigObj.connection["localIp"] = $cfg.ServerLocalIp }
if (-not [string]::IsNullOrWhiteSpace($cfg.ServerPublicUrl)) { $unlockedPublicConfigObj.connection["publicUrl"] = $cfg.ServerPublicUrl }
if (-not [string]::IsNullOrWhiteSpace($cfg.NetworkDomain)) { $unlockedPublicConfigObj.connection["customDomain"] = $cfg.NetworkDomain }
if ($cfg.VpnEnabled -and -not [string]::IsNullOrWhiteSpace($cfg.VpnHost)) {
    $unlockedPublicConfigObj.connection["vpnHost"] = $cfg.VpnHost
    if (-not [string]::IsNullOrWhiteSpace($cfg.VpnProvider)) {
        $unlockedPublicConfigObj.connection["vpnProvider"] = $cfg.VpnProvider
    }
}
$unlockedPublicConfigJson = $unlockedPublicConfigObj | ConvertTo-Json -Depth 6 -Compress

$serverCode = @"
using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Net;
using System.Net.Sockets;
using System.Security.Cryptography;
using System.Text;
using System.Threading;
using System.Web.Script.Serialization;

public class ServerMonitorHttpServer
{
    private readonly int _port;
    private readonly string _bindHost;
    private readonly string _publicDir;
    private readonly string _publicDirPrefix;
    private readonly string _apiKey;
    private readonly string _backupToken;
    private readonly string _readToken;
    private readonly string _backupDataFile;
    private readonly string _corsOrigin;
    private readonly string _publicConfigJson;
    private readonly string _unlockedConfigJson;
    private readonly int _offlineThresholdSeconds;
    private readonly int _warnAfterHours;
    private readonly int _criticalAfterHours;
    private readonly bool _debugMode;
    private readonly string _logLevel;
    private readonly object _sync = new object();
    private readonly object _backupSync = new object();
    private readonly JavaScriptSerializer _json = new JavaScriptSerializer();

    private TcpListener _listener;
    private volatile bool _running;

    private DateTime? _lastSeenUtc = null;
    private string _currentRawJson = null;
    private readonly List<Dictionary<string, object>> _history = new List<Dictionary<string, object>>();
    private const int MaxHistory = 60;

    private readonly List<Dictionary<string, object>> _backupHistory = new List<Dictionary<string, object>>();
    private const int MaxBackupHistory = 200;

    public ServerMonitorHttpServer(
        int port,
        string bindHost,
        string publicDir,
        string apiKey,
        int offlineThresholdSeconds,
        string backupToken,
        string backupDataFile,
        string corsOrigin,
        string readToken,
        string publicConfigJson,
        string unlockedConfigJson,
        int warnAfterHours,
        int criticalAfterHours,
        bool debugMode,
        string logLevel)
    {
        _port = port;
        _bindHost = (bindHost ?? "0.0.0.0").Trim();
        _publicDir = Path.GetFullPath(publicDir).TrimEnd(Path.DirectorySeparatorChar);
        _publicDirPrefix = _publicDir + Path.DirectorySeparatorChar;
        _apiKey = apiKey ?? "";
        _backupToken = string.IsNullOrEmpty(backupToken) ? _apiKey : backupToken;
        _readToken = readToken ?? "";
        _backupDataFile = backupDataFile ?? "";
        _corsOrigin = corsOrigin ?? "";
        _publicConfigJson = string.IsNullOrEmpty(publicConfigJson) ? "{\"ok\":true}" : publicConfigJson;
        _unlockedConfigJson = string.IsNullOrEmpty(unlockedConfigJson) ? _publicConfigJson : unlockedConfigJson;
        _offlineThresholdSeconds = offlineThresholdSeconds > 0 ? offlineThresholdSeconds : 20;
        _warnAfterHours = warnAfterHours > 0 ? warnAfterHours : 24;
        _criticalAfterHours = criticalAfterHours >= _warnAfterHours ? criticalAfterHours : Math.Max(_warnAfterHours, 48);
        _debugMode = debugMode;
        _logLevel = (logLevel ?? "INFO").ToUpperInvariant();
        _json.MaxJsonLength = 10 * 1024 * 1024;
        LoadBackupHistory();
    }

    public void Start()
    {
        if (string.IsNullOrEmpty(_bindHost) || _bindHost == "0.0.0.0" || _bindHost == "*" || _bindHost == "::")
        {
            try
            {
                _listener = TcpListener.Create(_port);
                _listener.Start();
            }
            catch
            {
                _listener = new TcpListener(IPAddress.Any, _port);
                _listener.Start();
            }
        }
        else if (string.Equals(_bindHost, "localhost", StringComparison.OrdinalIgnoreCase))
        {
            _listener = new TcpListener(IPAddress.Loopback, _port);
            _listener.Start();
        }
        else
        {
            var addr = IPAddress.Parse(_bindHost);
            _listener = new TcpListener(addr, _port);
            _listener.Start();
        }

        _running = true;

        var acceptThread = new Thread(AcceptLoop);
        acceptThread.IsBackground = true;
        acceptThread.Start();
    }

    public void Stop()
    {
        _running = false;
        try { if (_listener != null) _listener.Stop(); } catch { }
    }

    private void AcceptLoop()
    {
        while (_running)
        {
            try
            {
                var client = _listener.AcceptTcpClient();
                ThreadPool.QueueUserWorkItem(_ => HandleClient(client));
            }
            catch (SocketException)
            {
                if (!_running) break;
            }
            catch (ObjectDisposedException)
            {
                break;
            }
            catch
            {
                // Ignora erros transitorios de conexao
            }
        }
    }

    private void HandleClient(TcpClient client)
    {
        using (client)
        {
            client.ReceiveTimeout = 10000;
            client.SendTimeout = 10000;

            try
            {
                using (var stream = client.GetStream())
                {
                    var request = ReadHttpRequest(stream);
                    if (request == null) return;

                    var path = request.Path;
                    var qIndex = path.IndexOf('?');
                    if (qIndex >= 0) path = path.Substring(0, qIndex);

                    if (request.Method == "OPTIONS")
                    {
                        SendResponse(stream, 204, "No Content", "text/plain", new byte[0], true);
                        return;
                    }

                    if (path == "/api/health")
                    {
                        var health = "{\"ok\":true,\"mode\":\"local-powershell\",\"serverTime\":\"" + DateTime.UtcNow.ToString("o") + "\"}";
                        SendJson(stream, 200, "OK", health);
                        return;
                    }

                    if (path == "/api/config")
                    {
                        if (request.Method != "GET")
                        {
                            SendJson(stream, 405, "Method Not Allowed", "{\"ok\":false,\"error\":\"Metodo nao permitido.\"}");
                            return;
                        }
                        if (!string.IsNullOrEmpty(_readToken) && ValidateReadToken(request))
                        {
                            SendJson(stream, 200, "OK", _unlockedConfigJson);
                            return;
                        }
                        SendJson(stream, 200, "OK", _publicConfigJson);
                        return;
                    }

                    if (path == "/api/metrics")
                    {
                        HandleMetricsApi(stream, request);
                        return;
                    }

                    if (path == "/api/backup")
                    {
                        HandleBackupApi(stream, request);
                        return;
                    }

                    if (request.Method == "GET" || request.Method == "HEAD")
                    {
                        ServeStaticFile(stream, path, request.Method == "HEAD");
                        return;
                    }

                    SendJson(stream, 405, "Method Not Allowed", "{\"ok\":false,\"error\":\"Metodo nao permitido.\"}");
                }
            }
            catch
            {
                // Conexao encerrada pelo cliente
            }
        }
    }

    private bool ValidateReadToken(HttpReq req)
    {
        if (string.IsNullOrEmpty(_readToken)) return true;

        string authHeader;
        if (req.Headers.TryGetValue("authorization", out authHeader) && !string.IsNullOrEmpty(authHeader))
        {
            var trimmed = authHeader.Trim();
            if (trimmed.StartsWith("Bearer ", StringComparison.OrdinalIgnoreCase))
            {
                var token = trimmed.Substring(7).Trim();
                if (FixedTimeEquals(token, _readToken)) return true;
            }
        }

        string readHeader;
        if (req.Headers.TryGetValue("x-read-token", out readHeader) && !string.IsNullOrEmpty(readHeader))
        {
            if (FixedTimeEquals(readHeader.Trim(), _readToken)) return true;
        }

        return false;
    }

    private void HandleMetricsApi(NetworkStream stream, HttpReq req)
    {
        if (req.Method == "POST")
        {
            string providedKey;
            req.Headers.TryGetValue("x-api-key", out providedKey);
            if (string.IsNullOrEmpty(_apiKey) || !FixedTimeEquals(providedKey ?? "", _apiKey))
            {
                SendJson(stream, 401, "Unauthorized", "{\"ok\":false,\"error\":\"Chave de API invalida ou nao configurada (x-api-key).\"}");
                return;
            }

            var bodyText = DecodeRequestBody(req.Body).Trim().TrimStart('\uFEFF');
            if (string.IsNullOrEmpty(bodyText))
            {
                SendJson(stream, 400, "Bad Request", "{\"ok\":false,\"error\":\"Corpo JSON vazio.\"}");
                return;
            }

            try
            {
                var parsed = _json.Deserialize<Dictionary<string, object>>(bodyText);
                if (parsed == null)
                {
                    SendJson(stream, 400, "Bad Request", "{\"ok\":false,\"error\":\"Payload JSON invalido.\"}");
                    return;
                }

                var nowUtc = DateTime.UtcNow;
                var cpuVal = ExtractNestedDouble(parsed, "cpu", "usagePercent");
                var ramVal = ExtractNestedDouble(parsed, "memory", "usagePercent");
                var rxVal = ExtractNestedDouble(parsed, "network", "downloadBps");
                var txVal = ExtractNestedDouble(parsed, "network", "uploadBps");

                var point = new Dictionary<string, object>
                {
                    { "t", nowUtc.ToString("o") },
                    { "cpu", Math.Round(cpuVal, 2) },
                    { "ram", Math.Round(ramVal, 2) },
                    { "rxBps", Math.Round(rxVal, 2) },
                    { "txBps", Math.Round(txVal, 2) }
                };

                lock (_sync)
                {
                    _lastSeenUtc = nowUtc;
                    _currentRawJson = bodyText;
                    _history.Add(point);
                    if (_history.Count > MaxHistory)
                    {
                        _history.RemoveRange(0, _history.Count - MaxHistory);
                    }
                }

                if (_logLevel == "INFO" || _logLevel == "DEBUG")
                {
                    string host = parsed.ContainsKey("hostname") && parsed["hostname"] != null ? parsed["hostname"].ToString() : "desconhecido";
                    string ip = parsed.ContainsKey("ip") && parsed["ip"] != null ? parsed["ip"].ToString() : "?";
                    Console.WriteLine(string.Format("[{0}] Heartbeat recebido de {1} ({2}) | CPU: {3:0.0}% | RAM: {4:0.0}%",
                        DateTime.Now.ToString("HH:mm:ss"), host, ip, cpuVal, ramVal));
                }

                var resp = "{\"ok\":true,\"receivedAt\":\"" + nowUtc.ToString("o") + "\",\"storage\":\"local-memory\"}";
                SendJson(stream, 200, "OK", resp);
                return;
            }
            catch (Exception ex)
            {
                string errJson = _debugMode
                    ? _json.Serialize(new { ok = false, error = "JSON invalido.", details = ex.Message })
                    : "{\"ok\":false,\"error\":\"JSON invalido.\"}";
                SendJson(stream, 400, "Bad Request", errJson);
                return;
            }
        }

        if (req.Method == "DELETE")
        {
            string providedKey;
            req.Headers.TryGetValue("x-api-key", out providedKey);
            if (string.IsNullOrEmpty(_apiKey) || !FixedTimeEquals(providedKey ?? "", _apiKey))
            {
                SendJson(stream, 401, "Unauthorized", "{\"ok\":false,\"error\":\"Nao autorizado.\"}");
                return;
            }

            lock (_sync)
            {
                _lastSeenUtc = null;
                _currentRawJson = null;
                _history.Clear();
            }

            SendJson(stream, 200, "OK", "{\"ok\":true}");
            return;
        }

        if (req.Method == "GET")
        {
            if (!ValidateReadToken(req))
            {
                SendJson(stream, 401, "Unauthorized", "{\"ok\":false,\"authRequired\":true,\"error\":\"Autenticacao necessaria para leitura.\"}");
                return;
            }

            DateTime? lastSeen;
            string currentJson;
            string historyJson;

            lock (_sync)
            {
                lastSeen = _lastSeenUtc;
                currentJson = _currentRawJson;
                historyJson = _json.Serialize(_history);
            }

            var nowUtc = DateTime.UtcNow;
            string status = "waiting";
            string secondsStr = "null";
            string lastSeenStr = "null";

            if (lastSeen.HasValue && !string.IsNullOrEmpty(currentJson))
            {
                var diffSec = Math.Max(0, (int)Math.Floor((nowUtc - lastSeen.Value).TotalSeconds));
                secondsStr = diffSec.ToString(CultureInfo.InvariantCulture);
                lastSeenStr = "\"" + lastSeen.Value.ToString("o") + "\"";
                status = diffSec <= _offlineThresholdSeconds ? "online" : "offline";
            }

            var sb = new StringBuilder();
            sb.Append("{");
            sb.Append("\"status\":\"").Append(status).Append("\",");
            sb.Append("\"serverTime\":\"").Append(nowUtc.ToString("o")).Append("\",");
            sb.Append("\"lastSeenAt\":").Append(lastSeenStr).Append(",");
            sb.Append("\"secondsSinceLastSeen\":").Append(secondsStr).Append(",");
            sb.Append("\"offlineThresholdSeconds\":").Append(_offlineThresholdSeconds).Append(",");
            sb.Append("\"storage\":\"local-memory\",");
            sb.Append("\"current\":").Append(string.IsNullOrEmpty(currentJson) ? "null" : currentJson).Append(",");
            sb.Append("\"history\":").Append(historyJson);
            sb.Append("}");

            SendJson(stream, 200, "OK", sb.ToString());
            return;
        }

        SendJson(stream, 405, "Method Not Allowed", "{\"ok\":false,\"error\":\"Metodo nao permitido.\"}");
    }

    private double ExtractNestedDouble(Dictionary<string, object> root, string section, string field)
    {
        if (!root.ContainsKey(section) || root[section] == null) return 0;
        var dict = root[section] as Dictionary<string, object>;
        if (dict == null || !dict.ContainsKey(field) || dict[field] == null) return 0;
        try { return Convert.ToDouble(dict[field], CultureInfo.InvariantCulture); } catch { return 0; }
    }

    private static bool TryParseUtcTimestamp(object val, out DateTime utcDt)
    {
        utcDt = DateTime.MinValue;
        if (val == null) return false;

        if (val is DateTime)
        {
            var dt = (DateTime)val;
            utcDt = dt.Kind == DateTimeKind.Unspecified
                ? DateTime.SpecifyKind(dt, DateTimeKind.Utc)
                : dt.ToUniversalTime();
            return true;
        }

        var s = val.ToString().Trim();
        if (string.IsNullOrEmpty(s)) return false;

        if (s.StartsWith("/Date(", StringComparison.Ordinal) && s.EndsWith(")/", StringComparison.Ordinal))
        {
            var inner = s.Substring(6, s.Length - 8);
            var tzIdx = inner.IndexOfAny(new[] { '+', '-' }, 1);
            var msPart = tzIdx > 0 ? inner.Substring(0, tzIdx) : inner;
            long ms;
            if (long.TryParse(msPart, NumberStyles.Integer, CultureInfo.InvariantCulture, out ms))
            {
                utcDt = new DateTime(1970, 1, 1, 0, 0, 0, DateTimeKind.Utc).AddMilliseconds(ms);
                return true;
            }
        }

        DateTime parsed;
        if (DateTime.TryParse(s, CultureInfo.InvariantCulture, DateTimeStyles.RoundtripKind, out parsed))
        {
            utcDt = parsed.Kind == DateTimeKind.Unspecified
                ? DateTime.SpecifyKind(parsed, DateTimeKind.Utc)
                : parsed.ToUniversalTime();
            return true;
        }

        return false;
    }

    private static void NormalizeBackupRecord(Dictionary<string, object> item)
    {
        if (item == null) return;
        var keys = new List<string>(item.Keys);
        foreach (var k in keys)
        {
            var v = item[k];
            if (v is DateTime)
            {
                DateTime utcDt;
                if (TryParseUtcTimestamp(v, out utcDt))
                {
                    item[k] = utcDt.ToString("o");
                }
            }
            else if (string.Equals(k, "recordedAt", StringComparison.OrdinalIgnoreCase) && v is string)
            {
                var sv = ((string)v).Trim();
                if (sv.StartsWith("/Date(", StringComparison.Ordinal))
                {
                    DateTime utcDt;
                    if (TryParseUtcTimestamp(sv, out utcDt))
                    {
                        item[k] = utcDt.ToString("o");
                    }
                }
            }
        }
    }

    private void LoadBackupHistory()
    {
        if (string.IsNullOrEmpty(_backupDataFile) || !File.Exists(_backupDataFile)) return;
        try
        {
            var raw = File.ReadAllText(_backupDataFile, Encoding.UTF8);
            if (string.IsNullOrWhiteSpace(raw)) return;
            var list = _json.Deserialize<List<Dictionary<string, object>>>(raw);
            if (list == null) return;
            lock (_backupSync)
            {
                _backupHistory.Clear();
                foreach (var item in list)
                {
                    if (item != null)
                    {
                        NormalizeBackupRecord(item);
                        _backupHistory.Add(item);
                    }
                }
                if (_backupHistory.Count > MaxBackupHistory)
                {
                    _backupHistory.RemoveRange(MaxBackupHistory, _backupHistory.Count - MaxBackupHistory);
                }
            }
        }
        catch
        {
            // Ignora arquivo corrompido na inicializacao
        }
    }

    private void SaveBackupHistoryUnsafe()
    {
        if (string.IsNullOrEmpty(_backupDataFile)) return;
        try
        {
            var dir = Path.GetDirectoryName(_backupDataFile);
            if (!string.IsNullOrEmpty(dir) && !Directory.Exists(dir))
            {
                Directory.CreateDirectory(dir);
            }
            var jsonText = _json.Serialize(_backupHistory);
            var tempFile = _backupDataFile + ".tmp";
            File.WriteAllText(tempFile, jsonText, new UTF8Encoding(false));
            if (File.Exists(_backupDataFile))
            {
                File.Delete(_backupDataFile);
            }
            File.Move(tempFile, _backupDataFile);
        }
        catch
        {
            // Mantem em memoria mesmo se falhar gravacao em disco
        }
    }

    private bool ValidateBearerToken(HttpReq req)
    {
        if (string.IsNullOrEmpty(_backupToken)) return false;
        string authHeader;
        if (!req.Headers.TryGetValue("authorization", out authHeader) || string.IsNullOrEmpty(authHeader))
        {
            return false;
        }
        authHeader = authHeader.Trim();
        if (!authHeader.StartsWith("Bearer ", StringComparison.OrdinalIgnoreCase))
        {
            return false;
        }
        var token = authHeader.Substring(7).Trim();
        return FixedTimeEquals(token, _backupToken);
    }

    private static bool FixedTimeEquals(string a, string b)
    {
        if (a == null || b == null) return false;
        using (var sha = SHA256.Create())
        {
            var hashA = sha.ComputeHash(Encoding.UTF8.GetBytes(a));
            var hashB = sha.ComputeHash(Encoding.UTF8.GetBytes(b));
            int diff = 0;
            for (int i = 0; i < hashA.Length; i++)
            {
                diff |= hashA[i] ^ hashB[i];
            }
            return diff == 0;
        }
    }

    private static object GetCaseInsensitive(Dictionary<string, object> dict, string key)
    {
        if (dict == null) return null;
        foreach (var kv in dict)
        {
            if (string.Equals(kv.Key, key, StringComparison.OrdinalIgnoreCase))
            {
                return kv.Value;
            }
        }
        return null;
    }

    private static string DecodeRequestBody(byte[] data)
    {
        if (data == null || data.Length == 0) return "";
        try
        {
            var strictUtf8 = new UTF8Encoding(false, true);
            return strictUtf8.GetString(data);
        }
        catch
        {
            try
            {
                return Encoding.GetEncoding(1252).GetString(data);
            }
            catch
            {
                return Encoding.UTF8.GetString(data);
            }
        }
    }

    private static string GetStringField(Dictionary<string, object> dict, string key, int maxLen = 200)
    {
        var val = GetCaseInsensitive(dict, key);
        if (val == null) return "";
        var s = val.ToString().Trim();
        if (maxLen > 0 && s.Length > maxLen) s = s.Substring(0, maxLen);
        return s;
    }

    private void HandleBackupApi(NetworkStream stream, HttpReq req)
    {
        if (req.Method == "POST")
        {
            if (!ValidateBearerToken(req))
            {
                SendJson(stream, 401, "Unauthorized", "{\"ok\":false,\"error\":\"Autenticacao Bearer invalida ou ausente (Authorization: Bearer <token>).\"}");
                return;
            }

            var bodyText = DecodeRequestBody(req.Body).Trim().TrimStart('\uFEFF');
            if (string.IsNullOrEmpty(bodyText))
            {
                SendJson(stream, 400, "Bad Request", "{\"ok\":false,\"error\":\"Corpo JSON vazio.\"}");
                return;
            }

            try
            {
                var parsed = _json.Deserialize<Dictionary<string, object>>(bodyText);
                if (parsed == null)
                {
                    SendJson(stream, 400, "Bad Request", "{\"ok\":false,\"error\":\"Payload JSON invalido.\"}");
                    return;
                }

                var tarefa = GetStringField(parsed, "tarefa", 200);
                var agendamento = GetStringField(parsed, "agendamento", 200);
                var statusRaw = GetStringField(parsed, "status", 32).ToLowerInvariant();
                var maquina = GetStringField(parsed, "maquina", 200);
                var codigoObj = GetCaseInsensitive(parsed, "codigo");

                if (string.IsNullOrEmpty(tarefa))
                {
                    SendJson(stream, 400, "Bad Request", "{\"ok\":false,\"error\":\"Campo 'tarefa' e obrigatorio.\"}");
                    return;
                }

                if (statusRaw != "sucesso" && statusRaw != "aviso" && statusRaw != "erro" && statusRaw != "cancelado")
                {
                    SendJson(stream, 400, "Bad Request", "{\"ok\":false,\"error\":\"Campo 'status' invalido. Valores aceitos: sucesso, aviso, erro, cancelado.\"}");
                    return;
                }

                object codigoNorm = null;
                if (codigoObj != null)
                {
                    int intVal;
                    var rawCode = codigoObj.ToString().Trim();
                    if (rawCode.Length > 64) rawCode = rawCode.Substring(0, 64);
                    if (int.TryParse(rawCode, NumberStyles.Integer, CultureInfo.InvariantCulture, out intVal))
                    {
                        codigoNorm = intVal;
                    }
                    else
                    {
                        codigoNorm = rawCode;
                    }
                }

                var nowUtc = DateTime.UtcNow;
                var nowLocal = DateTime.Now;
                var record = new Dictionary<string, object>
                {
                    { "id", nowUtc.Ticks.ToString(CultureInfo.InvariantCulture) },
                    { "recordedAt", nowUtc.ToString("o") },
                    { "serverTimeLocal", nowLocal.ToString("yyyy-MM-dd HH:mm:ss") },
                    { "tarefa", tarefa },
                    { "agendamento", agendamento },
                    { "status", statusRaw },
                    { "codigo", codigoNorm },
                    { "maquina", maquina }
                };

                int totalRecords;
                lock (_backupSync)
                {
                    _backupHistory.Insert(0, record);
                    if (_backupHistory.Count > MaxBackupHistory)
                    {
                        _backupHistory.RemoveRange(MaxBackupHistory, _backupHistory.Count - MaxBackupHistory);
                    }
                    totalRecords = _backupHistory.Count;
                    SaveBackupHistoryUnsafe();
                }

                if (_logLevel == "INFO" || _logLevel == "DEBUG")
                {
                    Console.WriteLine(string.Format("[{0}] Backup registrado | Tarefa: {1} | Status: {2} | Codigo: {3} | Maquina: {4}",
                        nowLocal.ToString("HH:mm:ss"),
                        tarefa,
                        statusRaw,
                        codigoNorm == null ? "-" : codigoNorm.ToString(),
                        string.IsNullOrEmpty(maquina) ? "-" : maquina));
                }

                var respObj = new Dictionary<string, object>
                {
                    { "ok", true },
                    { "record", record },
                    { "totalRecords", totalRecords }
                };
                SendJson(stream, 201, "Created", _json.Serialize(respObj));
                return;
            }
            catch (Exception ex)
            {
                string errJson = _debugMode
                    ? _json.Serialize(new { ok = false, error = "JSON invalido.", details = ex.Message })
                    : "{\"ok\":false,\"error\":\"JSON invalido.\"}";
                SendJson(stream, 400, "Bad Request", errJson);
                return;
            }
        }

        if (req.Method == "DELETE")
        {
            if (!ValidateBearerToken(req))
            {
                SendJson(stream, 401, "Unauthorized", "{\"ok\":false,\"error\":\"Autenticacao Bearer invalida ou ausente.\"}");
                return;
            }

            lock (_backupSync)
            {
                _backupHistory.Clear();
                SaveBackupHistoryUnsafe();
            }

            SendJson(stream, 200, "OK", "{\"ok\":true}");
            return;
        }

        if (req.Method == "GET")
        {
            if (!ValidateReadToken(req))
            {
                SendJson(stream, 401, "Unauthorized", "{\"ok\":false,\"authRequired\":true,\"error\":\"Autenticacao necessaria para leitura.\"}");
                return;
            }

            List<Dictionary<string, object>> snapshot;
            lock (_backupSync)
            {
                snapshot = new List<Dictionary<string, object>>(_backupHistory);
            }

            var nowUtc = DateTime.UtcNow;
            Dictionary<string, object> lastBackup = snapshot.Count > 0 ? snapshot[0] : null;
            object secondsSinceObj = null;
            bool overdue24h = false;
            bool overdue48h = false;

            if (lastBackup != null && lastBackup.ContainsKey("recordedAt") && lastBackup["recordedAt"] != null)
            {
                DateTime parsedDt;
                if (TryParseUtcTimestamp(lastBackup["recordedAt"], out parsedDt))
                {
                    var diffSec = Math.Max(0, (long)Math.Floor((nowUtc - parsedDt).TotalSeconds));
                    secondsSinceObj = diffSec;
                    overdue24h = diffSec >= ((long)_warnAfterHours * 3600L);
                    overdue48h = diffSec >= ((long)_criticalAfterHours * 3600L);
                }
            }

            var resp = new Dictionary<string, object>
            {
                { "ok", true },
                { "serverTime", nowUtc.ToString("o") },
                { "warnAfterHours", _warnAfterHours },
                { "criticalAfterHours", _criticalAfterHours },
                { "hasRecords", snapshot.Count > 0 },
                { "overdue24h", overdue24h },
                { "overdue48h", overdue48h },
                { "secondsSinceLastBackup", secondsSinceObj },
                { "totalRecords", snapshot.Count },
                { "lastBackup", lastBackup },
                { "history", snapshot }
            };

            SendJson(stream, 200, "OK", _json.Serialize(resp));
            return;
        }

        SendJson(stream, 405, "Method Not Allowed", "{\"ok\":false,\"error\":\"Metodo nao permitido.\"}");
    }

    private void ServeStaticFile(NetworkStream stream, string urlPath, bool headOnly)
    {
        var relative = urlPath == "/" ? "index.html" : urlPath.TrimStart('/').Replace('/', Path.DirectorySeparatorChar);
        var fullPath = Path.GetFullPath(Path.Combine(_publicDir, relative));

        if (!fullPath.StartsWith(_publicDirPrefix, StringComparison.OrdinalIgnoreCase) || !File.Exists(fullPath))
        {
            SendJson(stream, 404, "Not Found", "{\"ok\":false,\"error\":\"Arquivo nao encontrado.\"}");
            return;
        }

        var bytes = File.ReadAllBytes(fullPath);
        var contentType = GetMimeType(Path.GetExtension(fullPath));
        SendResponse(stream, 200, "OK", contentType, headOnly ? new byte[0] : bytes, false, bytes.Length);
    }

    private static string GetMimeType(string ext)
    {
        switch ((ext ?? "").ToLowerInvariant())
        {
            case ".html": return "text/html; charset=utf-8";
            case ".css": return "text/css; charset=utf-8";
            case ".js": return "application/javascript; charset=utf-8";
            case ".json": return "application/json; charset=utf-8";
            case ".svg": return "image/svg+xml";
            case ".png": return "image/png";
            case ".ico": return "image/x-icon";
            default: return "application/octet-stream";
        }
    }

    private void SendJson(NetworkStream stream, int code, string reason, string json)
    {
        var bytes = Encoding.UTF8.GetBytes(json);
        SendResponse(stream, code, reason, "application/json; charset=utf-8", bytes, true);
    }

    private void SendResponse(NetworkStream stream, int code, string reason, string contentType, byte[] body, bool isApi, int? contentLengthOverride = null)
    {
        var len = contentLengthOverride.HasValue ? contentLengthOverride.Value : body.Length;
        var sb = new StringBuilder();
        sb.AppendFormat("HTTP/1.1 {0} {1}\r\n", code, reason);
        sb.AppendFormat("Content-Type: {0}\r\n", contentType);
        sb.AppendFormat("Content-Length: {0}\r\n", len);
        sb.Append("Connection: close\r\n");
        sb.Append("Cache-Control: no-store, max-age=0\r\n");
        sb.Append("X-Content-Type-Options: nosniff\r\n");
        sb.Append("X-Frame-Options: DENY\r\n");
        sb.Append("Referrer-Policy: no-referrer\r\n");
        sb.Append("Content-Security-Policy: default-src 'self'; img-src 'self' data:; style-src 'self' 'unsafe-inline'; script-src 'self'; connect-src 'self'; frame-ancestors 'none'\r\n");
        if (isApi && !string.IsNullOrEmpty(_corsOrigin))
        {
            sb.AppendFormat("Access-Control-Allow-Origin: {0}\r\n", _corsOrigin);
            sb.Append("Access-Control-Allow-Methods: GET, POST, DELETE, OPTIONS\r\n");
            sb.Append("Access-Control-Allow-Headers: Content-Type, x-api-key, x-read-token, Authorization\r\n");
        }
        sb.Append("\r\n");

        var headerBytes = Encoding.ASCII.GetBytes(sb.ToString());
        stream.Write(headerBytes, 0, headerBytes.Length);
        if (body.Length > 0)
        {
            stream.Write(body, 0, body.Length);
        }
        stream.Flush();
    }

    private class HttpReq
    {
        public string Method;
        public string Path;
        public Dictionary<string, string> Headers = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        public byte[] Body = new byte[0];
    }

    private static HttpReq ReadHttpRequest(NetworkStream stream)
    {
        var buffer = new byte[8192];
        using (var ms = new MemoryStream())
        {
            int headerEnd = -1;
            while (headerEnd < 0)
            {
                int read = stream.Read(buffer, 0, buffer.Length);
                if (read <= 0) return null;
                ms.Write(buffer, 0, read);

                var arr = ms.ToArray();
                headerEnd = FindHeaderEnd(arr);
                if (ms.Length > 65536 && headerEnd < 0) return null;
            }

            var allBytes = ms.ToArray();
            var headerText = Encoding.ASCII.GetString(allBytes, 0, headerEnd);
            var lines = headerText.Split(new[] { "\r\n" }, StringSplitOptions.None);
            if (lines.Length == 0) return null;

            var firstParts = lines[0].Split(' ');
            if (firstParts.Length < 2) return null;

            var req = new HttpReq
            {
                Method = firstParts[0].ToUpperInvariant(),
                Path = firstParts[1]
            };

            for (int i = 1; i < lines.Length; i++)
            {
                var idx = lines[i].IndexOf(':');
                if (idx > 0)
                {
                    var key = lines[i].Substring(0, idx).Trim();
                    var val = lines[i].Substring(idx + 1).Trim();
                    req.Headers[key] = val;
                }
            }

            string expectVal;
            if (req.Headers.TryGetValue("Expect", out expectVal) && expectVal.IndexOf("100-continue", StringComparison.OrdinalIgnoreCase) >= 0)
            {
                var cont = Encoding.ASCII.GetBytes("HTTP/1.1 100 Continue\r\n\r\n");
                stream.Write(cont, 0, cont.Length);
                stream.Flush();
            }

            int contentLength = 0;
            string clVal;
            if (req.Headers.TryGetValue("Content-Length", out clVal))
            {
                int.TryParse(clVal, out contentLength);
            }

            if (contentLength > 0 && contentLength < 5 * 1024 * 1024)
            {
                var bodyStart = headerEnd + 4;
                var alreadyRead = allBytes.Length - bodyStart;
                var body = new byte[contentLength];
                if (alreadyRead > 0)
                {
                    Buffer.BlockCopy(allBytes, bodyStart, body, 0, Math.Min(alreadyRead, contentLength));
                }

                int totalRead = Math.Min(alreadyRead, contentLength);
                while (totalRead < contentLength)
                {
                    int r = stream.Read(body, totalRead, contentLength - totalRead);
                    if (r <= 0) break;
                    totalRead += r;
                }
                req.Body = body;
            }

            return req;
        }
    }

    private static int FindHeaderEnd(byte[] data)
    {
        for (int i = 0; i <= data.Length - 4; i++)
        {
            if (data[i] == 13 && data[i + 1] == 10 && data[i + 2] == 13 && data[i + 3] == 10)
            {
                return i;
            }
        }
        return -1;
    }
}
"@

Write-ServerBootLog "2-compiling Add-Type"
try {
    Add-Type -TypeDefinition $serverCode -ReferencedAssemblies System.Web.Extensions
} catch {
    Write-ServerErrorLog "Erro ao compilar ServerMonitorHttpServer: $($_.Exception.Message)"
    throw
}

Write-ServerBootLog "3-starting TcpListener Host=$activeBindHost Port=$activePort"
try {
    $server = New-Object ServerMonitorHttpServer(
        $activePort,
        $activeBindHost,
        $PublicDir,
        $activeApiKey,
        $activeOfflineThreshold,
        $activeBackupToken,
        $BackupDataFile,
        $activeCorsOrigin,
        $activeReadToken,
        $publicConfigJson,
        $unlockedPublicConfigJson,
        $activeWarnHours,
        $activeCritHours,
        $activeDebug,
        $activeLogLevel
    )
    $server.Start()
} catch {
    Write-ServerErrorLog "Erro ao iniciar servidor na porta ${activePort}: $($_.Exception.Message)"
    throw
}

Write-ServerBootLog "4-listening OK on Host=$activeBindHost Port=$activePort"
try {
    if (Test-Path -LiteralPath $ErrorLogFile) { Remove-Item -LiteralPath $ErrorLogFile -Force -ErrorAction SilentlyContinue }
} catch { }

$localIps = @()
if ($activeBindHost -notin @("127.0.0.1", "::1", "localhost")) {
    try {
        $localIps = @(Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
            Where-Object { $_.IPAddress -notlike "127.*" -and $_.IPAddress -notlike "169.254.*" } |
            Select-Object -ExpandProperty IPAddress)
    } catch {
        $localIps = @()
    }
}

$primaryIp = if ($cfg.ServerLocalIp) { $cfg.ServerLocalIp } elseif ($localIps.Count -gt 0) { [string]$localIps[0] } else { "127.0.0.1" }
$apiKeyStatus = if ($activeApiKey) { "Configurada (oculta)" } else { "NAO CONFIGURADA (escrita bloqueada)" }
$backupTokenStatus = if ($activeBackupToken) { "Configurado (oculto)" } else { "NAO CONFIGURADO (escrita bloqueada)" }
$readTokenStatus = if ($activeReadToken) { "Ativado (leitura autenticada)" } else { "Desativado (rede local autorizada)" }

Write-Host ""
Write-Host "==============================================================" -ForegroundColor Cyan
Write-Host "  $($cfg.AppName) - Servidor Local da Dashboard" -ForegroundColor White
Write-Host "==============================================================" -ForegroundColor Cyan
Write-Host "  Bind / Porta    : ${activeBindHost}:$activePort" -ForegroundColor DarkGray
Write-Host "  Dashboard local : http://localhost:$activePort" -ForegroundColor Green
foreach ($ip in $localIps) {
    Write-Host "  Acesso na rede  : http://${ip}:$activePort" -ForegroundColor Green
}
Write-Host "  Endpoint agente : http://${primaryIp}:$activePort/api/metrics" -ForegroundColor Yellow
Write-Host "  Endpoint backup : http://${primaryIp}:$activePort/api/backup (Bearer)" -ForegroundColor Yellow
Write-Host "  Chave API       : $apiKeyStatus" -ForegroundColor DarkGray
Write-Host "  Token Backup    : $backupTokenStatus" -ForegroundColor DarkGray
Write-Host "  Token Leitura   : $readTokenStatus" -ForegroundColor DarkGray
Write-Host "  Arquivo Backup  : $BackupDataFile" -ForegroundColor DarkGray
Write-Host "  Limite Offline  : $activeOfflineThreshold segundos sem sinal" -ForegroundColor DarkGray
Write-Host "--------------------------------------------------------------" -ForegroundColor Cyan
Write-Host "  Pressione Ctrl+C para encerrar o servidor." -ForegroundColor Gray
Write-Host ""

try {
    while ($true) {
        Start-Sleep -Milliseconds 500
    }
} finally {
    Write-Host "`nEncerrando servidor..." -ForegroundColor Yellow
    $server.Stop()
}
