# Documentação Técnica — Server Monitor

Documentação técnica completa de arquitetura, configuração via variáveis de ambiente, instalação, API HTTP, coleta de telemetria, interface web, segurança e solução de problemas do **Server Monitor**.

---

## Índice

1. [Visão Geral](#1-visão-geral)
2. [Arquitetura do Sistema](#2-arquitetura-do-sistema)
3. [Estrutura de Arquivos](#3-estrutura-de-arquivos)
4. [Instalação, Operação, Migração e Desinstalação](#4-instalação-operação-migração-e-desinstalação)
5. [Configuração Centralizada (`.env` e `agent/config.json`)](#5-configuração-centralizada-env-e-agentconfigjson)
6. [Referência da API HTTP](#6-referência-da-api-http)
7. [Detalhamento Técnico do Agente Coletor](#7-detalhamento-técnico-do-agente-coletor)
8. [Monitoramento de Backup](#8-monitoramento-de-backup)
9. [Interface Web (Frontend)](#9-interface-web-frontend)
10. [Segurança e Boas Práticas](#10-segurança-e-boas-práticas)
11. [Solução de Problemas (Troubleshooting)](#11-solução-de-problemas-troubleshooting)

---

## 1. Visão Geral

O **Server Monitor** é uma solução autônoma e configurável de monitoramento de servidores Windows (Windows 10, Windows 11 e Windows Server), projetada para execução **100% local** na rede interna ou por meio de VPN privada autorizada.

### Principais características

- **Zero dependências externas**: dispensa Node.js, Python, Docker, IIS ou bancos de dados externos. Utiliza exclusivamente recursos nativos do Windows (PowerShell 5.1+, .NET Framework e APIs Win32).
- **Configuração centralizada e portátil**: utiliza variáveis de ambiente / arquivo `.env` validado por `config/config-loader.ps1`, com detecção automática de hostname, IP local e gateway.
- **Monitoramento em tempo real**: o agente coleta métricas a cada 5 segundos (configurável via `MONITORING_INTERVAL`) e a dashboard atualiza automaticamente a cada 3 segundos (`FRONTEND_POLL_INTERVAL`).
- **Detecção automática de queda (Offline)**: caso o servidor ultrapasse `OFFLINE_THRESHOLD_SECONDS` (padrão: 20s) sem enviar heartbeats, a interface muda para o estado `OFFLINE`, exibindo um banner de alerta e preservando a última leitura conhecida.
- **Monitoramento híbrido de Backups**: suporta registro ativo via webhook autenticado (`POST /api/backup` com persistência em disco) e autodescoberta de logs/tarefas do FreeFileSync / OneDrive, com alertas configuráveis (`BACKUP_WARN_HOURS` / `BACKUP_CRITICAL_HOURS`).
- **Design responsivo e tema claro/escuro**: adaptável a desktops e dispositivos móveis, com barra superior compacta ao rolar e navegação inferior com *scroll-spy*.

---

## 2. Arquitetura do Sistema

O projeto adota uma arquitetura desacoplada em **três camadas**, executadas localmente no servidor monitorado:

```mermaid
flowchart LR
    subgraph SERVIDOR["Servidor Windows Monitorado (ex.: SERVER-01)"]
        direction TB
        WIN["Windows OS / Win32 APIs / CIM-WMI<br/>Logs & Tarefas Agendadas"]
        CFG["config/config-loader.ps1<br/>.env + agent/config.json"]
        AGENT["Agente Coletor<br/>agent/server-agent.ps1<br/>(Tarefa: ServerMonitorAgente)"]
        HTTP["Servidor HTTP C# Embarcado<br/>server/local-server.ps1<br/>(Tarefa: ServerMonitorDashboard)"]
        MEM[("Memória RAM<br/>Telemetria atual +<br/>Histórico 60 pts")]
        DISK[("Disco Local<br/>data/backup-history.json<br/>(até 200 registros)")]
        PUB["Arquivos Estáticos<br/>public/ (HTML/CSS/JS)"]

        WIN --> AGENT
        CFG -.-> AGENT
        CFG -.-> HTTP
        AGENT -- "POST /api/metrics<br/>(x-api-key)" --> HTTP
        HTTP --- MEM
        HTTP --- DISK
        HTTP --- PUB
    end

    EXT["Scripts Externos /<br/>Agendador de Backup"] -- "POST /api/backup<br/>(Authorization: Bearer)" --> HTTP

    subgraph CLIENTES["Clientes na Rede Local ou VPN Autorizada"]
        BROWSER["Navegadores (Desktop / Mobile)<br/>GET / · GET /api/config · GET /api/metrics · GET /api/backup"]
    end

    HTTP <--> BROWSER
```

### Detalhes arquiteturais

1. **Carregador Centralizado (`config/config-loader.ps1`)**:
   - Lê `.env`, variáveis de ambiente do processo, parâmetros CLI e `agent/config.json` (se existir).
   - Valida portas, endereços IP/bind, URLs e intervalos numéricos antes de subir qualquer serviço.
   - Separa estritamente configurações internas/sensíveis das configurações públicas expostas em `GET /api/config`.
2. **Servidor HTTP Nativo (`ServerMonitorHttpServer`)**:
   - `server/local-server.ps1` compila em memória a classe C# `ServerMonitorHttpServer` utilizando `Add-Type` e `System.Net.Sockets.TcpListener`, evitando a necessidade de reservas `netsh http add urlacl` ou runtimes externos.
   - Suporta bind configurável via `SERVER_HOST` (`0.0.0.0`, `localhost` ou IP específico) e atende múltiplas conexões simultâneas via `ThreadPool.QueueUserWorkItem`.
   - Mantém telemetria em memória RAM (último payload + janela circular de até **60 pontos**) e histórico de backups persistido atomicamente em `data/backup-history.json` (até **200 registros**).
3. **Agente de Coleta (`agent/server-agent.ps1`)**:
   - Compila as classes nativas `ServerMonitorCpuNative` e `ServerMonitorSessionNative` para chamadas P/Invoke às DLLs `kernel32.dll` e `wtsapi32.dll`.
   - Mantém cache de propriedades estáticas de hardware e cache de 30 segundos para a varredura de logs/tarefas de backup.
4. **Interface Web (`public/`)**:
   - Aplicação *Single Page* em HTML5, CSS3 e Vanilla JS, sem dependências de build ou CDNs externas.
   - Consulta `/api/config` na inicialização para obter parâmetros públicos (nome da aplicação, intervalo de polling, status de autenticação e endpoints de conexão configurados).

---

## 3. Estrutura de Arquivos

```text
ServerMonitor/
├── agent/
│   ├── config.example.json          # Modelo versionável para configurações do agente
│   ├── config.json                  # (Ignorado no Git) Configuração local do agente
│   └── server-agent.ps1             # Agente PowerShell/C# de coleta de telemetria
├── config/
│   └── config-loader.ps1            # Parser de .env, resolução de prioridades e validação
├── server/
│   └── local-server.ps1             # Servidor HTTP TCP/C# embarcado e API REST
├── public/
│   ├── index.html                   # Estrutura HTML5 da dashboard e modal "Como conectar"
│   ├── app.js                       # Polling, gráficos SVG, alertas, auth e Modo Demo
│   ├── styles.css                   # Estilos responsivos e temas dark/light
│   ├── manifest.json                # Metadados Web App
│   ├── favicon.ico / .png / .svg    # Ícones neutros da aplicação
├── data/                            # (Ignorado no Git) Logs locais e backup-history.json
├── backups/                         # (Ignorado no Git) Backups e arquivos arquivados locais
├── .env.example                     # Modelo versionável de variáveis de ambiente
├── .env                             # (Ignorado no Git) Variáveis reais do ambiente
├── .gitignore                       # Regras de exclusão para publicação segura
├── ServerMonitor-Gerenciador.bat    # Painel interativo de controle dos serviços
├── instalar-no-servidor.ps1         # Instalador automático (Porta, Firewall, Tarefas)
├── desinstalar-do-servidor.ps1      # Removedor de tarefas agendadas e regras de firewall
├── README.md                        # Visão geral do projeto
├── GUIA-COMO-USAR.md                # Guia rápido operacional
└── DOCUMENTACAO.md                  # Esta documentação técnica
```

---

## 4. Instalação, Operação, Migração e Desinstalação

### 4.1. Pré-requisitos

- Windows 10 / Windows 11 / Windows Server (64-bit recomendado).
- Windows PowerShell 5.1+ e .NET Framework (nativos no Windows).
- Conta com privilégios de **Administrador** para instalação, criação de regras de Firewall e registro de Tarefas Agendadas.

### 4.2. Instalação Automática no Servidor

1. Copie a pasta completa para o diretório de destino no servidor (ex.: `C:\ServerMonitor`).
2. Copie `.env.example` para `.env` e ajuste as variáveis conforme o ambiente.
3. Execute **`ServerMonitor-Gerenciador.bat`** e escolha **`[1] Iniciar dashboard`**, ou execute pelo PowerShell como Administrador:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File "C:\ServerMonitor\instalar-no-servidor.ps1"
```

Para informar uma porta inicial específica via CLI:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File "C:\ServerMonitor\instalar-no-servidor.ps1" -PreferredPort 8080
```

#### O que o instalador (`instalar-no-servidor.ps1`) executa

1. **Detecção e parada de tarefas anteriores**: identifica e para tanto `<SERVICE_TASK_PREFIX>Dashboard` / `<SERVICE_TASK_PREFIX>Agente` quanto eventuais tarefas legadas vinculadas a `local-server.ps1` ou `server-agent.ps1`.
2. **Seleção de porta**: testa `SERVER_PORT` (padrão `8080`, ou `-PreferredPort`). Se ocupada, utiliza `SERVER_FALLBACK_PORT` (padrão `3000`).
3. **Configuração do agente**: cria `agent\config.json` a partir de `agent\config.example.json` se ausente, atualiza `endpointUrl` e gera tokens aleatórios criptográficos de 256 bits apenas quando vazios ou placeholders.
4. **Regra de Firewall**: cria regra no grupo `ServerMonitor` restrita a `FIREWALL_ALLOWED_SUBNETS` e `FIREWALL_PROFILES`.
5. **Registro das Tarefas Agendadas**: cria as tarefas sob `SYSTEM` (`RunLevel Highest`, gatilho `AtStartup`, reinício automático em caso de falha).
6. **Inicialização**: sobe o servidor HTTP e o agente e exibe os endereços detectados.

### 4.3. Migração de instalações existentes

Instalações antigas que utilizavam prefixos de tarefas legados ou apenas `agent\config.json` continuam compatíveis:

- `ServerMonitor-Gerenciador.bat` detecta automaticamente tarefas agendadas vinculadas aos scripts `local-server.ps1` e `server-agent.ps1`, mantendo o controle operacional mesmo antes de reinstalar.
- Ao executar `instalar-no-servidor.ps1`, as tarefas legadas são migradas para o prefixo configurado em `SERVICE_TASK_PREFIX` (padrão `ServerMonitor`), preservando as chaves válidas existentes em `agent\config.json`.
- Recomenda-se criar o arquivo `.env` a partir de `.env.example` e **rotacionar** eventuais chaves antigas estáticas antes de publicar ou expor o serviço em novos segmentos de rede.

### 4.4. Execução Manual e Depuração

```powershell
# Servidor HTTP manual na porta 8080 com arquivo .env específico
powershell -NoProfile -ExecutionPolicy Bypass -File "C:\ServerMonitor\server\local-server.ps1" `
  -Port 8080 -EnvFile "C:\ServerMonitor\.env"

# Agente em modo DryRun (imprime payload JSON no console sem enviar)
powershell -NoProfile -ExecutionPolicy Bypass -File "C:\ServerMonitor\agent\server-agent.ps1" -DryRun

# Agente com envio único sobrescrevendo o endpoint
powershell -NoProfile -ExecutionPolicy Bypass -File "C:\ServerMonitor\agent\server-agent.ps1" `
  -RunOnce -EndpointUrlOverride "http://127.0.0.1:8080/api/metrics"
```

### 4.5. Desinstalação

```powershell
powershell -ExecutionPolicy Bypass -File "C:\ServerMonitor\desinstalar-do-servidor.ps1"
```

Remove as tarefas agendadas registradas para o projeto e todas as regras do grupo de firewall `ServerMonitor`.

---

## 5. Configuração Centralizada (`.env` e `agent/config.json`)

### Ordem de precedência

1. Parâmetros explícitos de linha de comando (`-Port`, `-BindHost`, `-ApiKey`, `-BackupToken`, `-ReadToken`, `-CorsOrigin`, `-OfflineThresholdSeconds`, `-EndpointUrlOverride`).
2. Variáveis de ambiente do sistema/processo.
3. Arquivo `.env` (ou caminho informado em `-EnvFile`).
4. Campos correspondentes em `agent/config.json` (quando aplicável).
5. Valores padrão seguros definidos em `config/config-loader.ps1`.

### Variáveis de ambiente suportadas

| Variável | Tipo / Padrão | Descrição |
|---|---|---|
| `APP_NAME` | `string` (`Server Monitor`) | Nome exibido na UI, gerenciador e logs de inicialização |
| `APP_ENV` | `enum` (`production`) | Ambiente: `production`, `development` ou `test` |
| `APP_DEBUG` | `bool` (`false`) | Quando `true`, inclui detalhes de exceções em respostas HTTP `400` |
| `LOG_LEVEL` | `enum` (`INFO`) | Verbosidade no console do servidor (`ERROR`, `WARN`, `INFO`, `DEBUG`) |
| `SERVER_ID` | `string` (hostname) | Identificador enviado no payload do agente |
| `SERVER_NAME` | `string` (auto) | Sobrescreve o hostname detectado automaticamente |
| `SERVER_LABEL` | `string` (`Servidor <HOST>`) | Título exibido no cabeçalho principal da dashboard |
| `SERVER_HOST` | `string` (`0.0.0.0`) | Endereço de bind TCP (`0.0.0.0`, `localhost`, `127.0.0.1` ou IP específico) |
| `SERVER_PORT` | `int` (`8080`) | Porta HTTP principal (`1..65535`) |
| `SERVER_FALLBACK_PORT` | `int` (`3000`) | Porta alternativa usada pelo instalador se `SERVER_PORT` estiver em uso |
| `SERVER_LOCAL_IP` | `string` (auto) | IP local manual do servidor (vazio = detecção automática) |
| `SERVER_PUBLIC_URL` | `url` (vazio) | URL pública ou proxy reverso exibido no modal de conexão |
| `VPN_ENABLED` | `bool` (`false`) | Habilita exibição do endereço VPN em `GET /api/config` e no modal |
| `VPN_PROVIDER` | `string` (vazio) | Nome do provedor VPN (ex.: `WireGuard`, `OpenVPN`) |
| `VPN_HOST` | `string` (vazio) | IP ou hostname na rede VPN |
| `FIREWALL_ALLOWED_SUBNETS` | `csv` | Sub-redes permitidas na regra do Firewall do Windows |
| `FIREWALL_PROFILES` | `csv` (`Private,Domain`) | Perfis do Firewall onde a regra é aplicada |
| `NETWORK_GATEWAY` | `string` (auto) | IP do gateway para o teste ICMP do agente |
| `NETWORK_DOMAIN` | `string` (vazio) | Domínio personalizado (ex.: `monitor.example.test`) |
| `API_KEY` | `string` (vazio) | Chave `x-api-key` para `POST/DELETE /api/metrics`. Placeholders não são aceitos |
| `BACKUP_API_TOKEN` | `string` (`API_KEY`) | Token Bearer para `POST/DELETE /api/backup` |
| `DASHBOARD_READ_TOKEN` | `string` (vazio) | Quando definido, exige Bearer ou `x-read-token` nas rotas `GET` |
| `CORS_ORIGIN` | `string` (vazio) | Origem CORS permitida nas rotas `/api/*` (desabilitado se vazio) |
| `REDACT_SENSITIVE_METRICS` | `bool` (`false`) | Mascara MACs, nomes completos de contas, IPs SMB e caminhos locais |
| `MONITORING_INTERVAL` | `int` (`5000`) | Intervalo de coleta do agente em ms (`2000..3600000`) |
| `FRONTEND_POLL_INTERVAL` | `int` (`3000`) | Intervalo de atualização do navegador em ms (`1000..60000`) |
| `OFFLINE_THRESHOLD_SECONDS` | `int` (`20`) | Limite em segundos sem heartbeat para estado `OFFLINE` (`5..3600`) |
| `AGENT_ENDPOINT_URL` | `url` (auto) | Destino HTTP do agente (`http://127.0.0.1:<SERVER_PORT>/api/metrics`) |
| `BACKUP_LABEL` | `string` (`Rotina de Backup`) | Rótulo padrão exibido no painel de backup |
| `BACKUP_WARN_HOURS` | `int` (`24`) | Horas sem backup para alerta de atenção |
| `BACKUP_CRITICAL_HOURS` | `int` (`48`) | Horas sem backup para alerta crítico |
| `INSTALL_PATH` | `string` (`C:/ServerMonitor`) | Caminho de referência para instalação |
| `SERVICE_TASK_PREFIX` | `string` (`ServerMonitor`) | Prefixo das Tarefas Agendadas do Windows |
| `TIMEZONE` | `string` (`America/Sao_Paulo`) | Fuso horário de referência |
| `LANGUAGE` | `string` (`pt-BR`) | Localização/idioma da interface (`pt-BR`) |

### Campos específicos de `agent/config.json`

Além de poder fornecer fallback para `serverId`, `serverLabel`, `endpointUrl`, `apiKey`, `intervalSeconds`, `gatewayToPing` e `backup`, o arquivo `agent/config.json` mantém listas estruturadas:

- `watchedServices`: lista de `{ "name": "<NomeServico>", "label": "<Rotulo>" }` monitorados via `Get-Service`.
- `backup.logPaths` e `backup.destinationPaths`: diretórios adicionais para descoberta de logs e sincronização.
- `backup.taskNameContains`: palavras-chave para identificar tarefas agendadas de backup.

---

## 6. Referência da API HTTP

Todas as respostas da API incluem:

- `Content-Type: application/json; charset=utf-8`
- `Cache-Control: no-store, max-age=0`
- `X-Content-Type-Options: nosniff`
- `X-Frame-Options: DENY`
- `Referrer-Policy: no-referrer`
- `Content-Security-Policy` restritiva (`default-src 'self'`, `frame-ancestors 'none'`)
- Cabeçalhos CORS enviados **somente** quando `CORS_ORIGIN` estiver configurado (desabilitado por padrão).
- Limite de corpo: **5 MB**.

### Resumo das rotas

| Método | Rota | Autenticação | Descrição |
|---|---|---|---|
| `GET` | `/api/health` | Pública | Verificação de disponibilidade do servidor HTTP |
| `GET` | `/api/config` | Pública (ou Bearer quando `DASHBOARD_READ_TOKEN` ativo) | Configurações públicas não sensíveis para o frontend |
| `GET` | `/api/metrics` | Aberta na LAN ou Bearer/x-read-token se `DASHBOARD_READ_TOKEN` ativo | Status, última telemetria e histórico de até 60 pontos |
| `POST` | `/api/metrics` | Header `x-api-key` | Recebe heartbeat JSON do agente |
| `DELETE` | `/api/metrics` | Header `x-api-key` | Limpa telemetria e histórico em memória |
| `GET` | `/api/backup` | Aberta na LAN ou Bearer/x-read-token se `DASHBOARD_READ_TOKEN` ativo | Último registro de backup, flags de atraso e histórico |
| `POST` | `/api/backup` | `Authorization: Bearer <token>` | Registra execução de backup e persiste em disco |
| `DELETE` | `/api/backup` | `Authorization: Bearer <token>` | Apaga histórico de backups em memória e no disco |
| `OPTIONS` | `*` | Pública | Resposta `204 No Content` para preflight CORS |
| `GET` / `HEAD` | `/*` | Pública | Serve arquivos estáticos de `public/` |

### Exemplo de integração com `POST /api/backup` (PowerShell)

```powershell
$body = @{
    tarefa      = "Backup_Diario_Servidor"
    agendamento = "Diario 02:00"
    status      = "sucesso"   # sucesso | aviso | erro | cancelado
    codigo      = 0
    maquina     = $env:COMPUTERNAME
} | ConvertTo-Json -Compress

Invoke-RestMethod `
  -Uri "http://127.0.0.1:8080/api/backup" `
  -Method Post `
  -Headers @{ Authorization = "Bearer <SEU_BACKUP_API_TOKEN>" } `
  -Body ([System.Text.Encoding]::UTF8.GetBytes($body)) `
  -ContentType "application/json; charset=utf-8"
```

---

## 7. Detalhamento Técnico do Agente Coletor

O agente `agent/server-agent.ps1` usa cadeias de fallback para operar em Windows PT-BR e EN-US:

| Módulo | Fonte Primária | Fallbacks |
|---|---|---|
| **CPU (%)** | P/Invoke `kernel32.dll::GetSystemTimes` (`ServerMonitorCpuNative`) | `Win32_Processor.LoadPercentage` → `PerfOS_Processor` |
| **Memória RAM** | `Win32_OperatingSystem` | `Microsoft.VisualBasic.Devices.ComputerInfo` |
| **Discos** | `Win32_LogicalDisk` (`DriveType=3`) | `[System.IO.DriveInfo]::GetDrives()` |
| **Rede & Gateway** | `Win32_NetworkAdapterConfiguration` + `Get-NetAdapterStatistics` | `Win32_PerfRawData_Tcpip_NetworkInterface` |
| **Shares SMB** | `Get-SmbShare` | `Win32_Share` |
| **Sessões Interativas** | P/Invoke `wtsapi32.dll` (`ServerMonitorSessionNative`) | Processos `explorer.exe` → `quser` → `Win32_ComputerSystem.UserName` |
| **Sessões SMB** | `Get-SmbSession` | `net session` |
| **Contas Locais** | `Get-LocalUser` | `Win32_UserAccount` |
| **Top Processos** | `Get-Process` (Top 6 por `WorkingSet64`) | — |
| **Extras** | `Get-Service` + `System.Net.NetworkInformation.Ping` | — |

---

## 8. Monitoramento de Backup

Opera de forma híbrida:

1. **Via API (`POST /api/backup`)**: prioridade máxima na interface web, persistindo até 200 registros em `data/backup-history.json` (validação de comprimento máximo de strings e comparação em tempo constante via hash SHA-256).
2. **Via Autodescoberta do Agente (`Get-BackupMetrics`)**: monitora processos (`FreeFileSync`, `RealTimeSync`, `OneDrive`) e varre logs `.html`/`.log`, `sync.ffs_db`, `LastRun.ffs_gui` e Tarefas Agendadas não pertencentes ao próprio Server Monitor.

---

## 9. Interface Web (Frontend)

- **Configuração dinâmica (`GET /api/config`)**: atualiza o nome da aplicação, intervalo de polling, janelas de alerta de backup e os endereços sugeridos no modal **Como conectar ao servidor** (ocultando campos não configurados e nunca expondo segredos).
- **Autenticação opcional de leitura**: quando `DASHBOARD_READ_TOKEN` está ativo no servidor, exibe um formulário inline para desbloqueio com armazenamento temporário em `sessionStorage`.
- **Gráficos SVG nativos**: medidores radiais e *sparklines* dos últimos 40 pontos.
- **Tema claro / escuro**: persistido em `localStorage` (`server-monitor-theme`).
- **Modo Demo**: acessível via botão ou `?demo=1`, utilizando exclusivamente dados fictícios (`SERVER-01`, `192.168.1.100`, `192.168.1.1`).

---

## 10. Segurança e Boas Práticas

1. **Segredos externos e bloqueio de placeholders**: `API_KEY`, `BACKUP_API_TOKEN` e `DASHBOARD_READ_TOKEN` não possuem valores padrão fixos; strings de exemplo como `CHANGE_ME_ON_INSTALL` são rejeitadas automaticamente.
2. **Comparação em tempo constante com hash SHA-256**: `FixedTimeEquals` compara o digest SHA-256 dos tokens, evitando vazamento de tamanho por análise de tempo.
3. **CORS restrito por padrão**: cabeçalhos `Access-Control-Allow-Origin` só são enviados quando `CORS_ORIGIN` é explicitamente configurado.
4. **Firewall com menor privilégio**: por padrão, a regra criada pelo instalador aplica-se apenas aos perfis `Private,Domain` (excluindo redes públicas `Public`).
5. **Proteção de diretórios e cabeçalhos HTTP**: validação contra *path traversal* (`fullPath.StartsWith(_publicDirPrefix)`), `X-Frame-Options: DENY`, `X-Content-Type-Options: nosniff`, `Referrer-Policy: no-referrer` e `Content-Security-Policy`.
6. **Redação opcional de dados sensíveis**: `REDACT_SENSITIVE_METRICS=true` mascara endereços MAC, nomes completos de contas, IPs SMB de estações e caminhos locais de compartilhamentos/backups.
7. **Permissões NTFS no diretório de instalação**: como os serviços rodam sob `SYSTEM`, restrinja escrita na pasta de instalação apenas a `Administradores` e `SYSTEM` (ex.: `icacls C:\ServerMonitor /inheritance:r /grant:r "SYSTEM:(OI)(CI)F" "Administradores:(OI)(CI)F"`).
8. **Acesso remoto**: nunca publique a porta HTTP diretamente na internet; utilize VPN ou proxy reverso com HTTPS e `DASHBOARD_READ_TOKEN`.

---

## 11. Solução de Problemas (Troubleshooting)

| Sintoma | Causa provável | Como resolver |
|---|---|---|
| **Dashboard não abre na rede** | Porta ocupada, serviço parado ou firewall bloqueando perfil/sub-rede | Confira o status no `ServerMonitor-Gerenciador.bat` e ajuste `FIREWALL_ALLOWED_SUBNETS` / `FIREWALL_PROFILES` no `.env` antes de reinstalar. |
| **Status em `AGUARDANDO` ou `OFFLINE`** | Agente parado, porta divergente ou `API_KEY` inválida | Teste o agente com `server-agent.ps1 -RunOnce` e verifique `SERVER_PORT` vs. `AGENT_ENDPOINT_URL`. |
| **Erro de configuração na inicialização** | Valor inválido no `.env` (porta fora de `1..65535`, `SERVER_HOST` ou URL malformada) | Verifique a mensagem `[ERRO CONFIG]` no console ou em `data\server-error.log` e corrija o `.env`. |
| **Sessões SMB sempre vazias** | Agente executado sem elevação | Inicie pelos serviços do `ServerMonitor-Gerenciador.bat` (conta `SYSTEM`) ou em PowerShell como Administrador. |
| **Alterações em scripts `.ps1` ou `.env` não refletem** | Serviços continuam com configuração em memória | Execute `[2] Reiniciar dashboard` no `ServerMonitor-Gerenciador.bat`. |
