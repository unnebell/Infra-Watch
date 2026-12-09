# Guia Passo a Passo — Server Monitor (100% Local)

Este guia mostra como instalar e executar a **Dashboard + Agente** no servidor Windows que você deseja monitorar, rodando em segundo plano e iniciando automaticamente com o sistema — para que outros computadores e celulares precisem apenas abrir o navegador.

---

## Como funciona na prática

```text
┌──────────────────────────────────────────────────────────┐
│            SERVIDOR MONITORADO (ex.: SERVER-01)          │
│                                                          │
│  • Roda o Agente em segundo plano (coleta a cada 5s)     │
│  • Roda a Dashboard na porta configurada (ex.: 8080)     │
└───────────────────────────┬──────────────────────────────┘
                            │
                            │  Rede Local / VPN Autorizada
                            ▼
┌──────────────────────────────────────────────────────────┐
│     QUALQUER COMPUTADOR / NOTEBOOK / CELULAR NA REDE     │
│                                                          │
│  Não precisa instalar nem executar nenhum script!        │
│  Basta abrir no navegador:                               │
│    • http://server-01:8080                               │
│    • ou http://192.168.1.100:8080                        │
└──────────────────────────────────────────────────────────┘
```

---

## PASSO 1 — Preparar e instalar no servidor

1. Copie a pasta completa do projeto para um diretório fixo no servidor (exemplo: `C:\ServerMonitor`).
   *(Dentro da pasta devem permanecer `agent`, `config`, `public`, `server`, `.env.example`, `ServerMonitor-Gerenciador.bat` e `instalar-no-servidor.ps1`.)*
2. Crie o arquivo `.env` a partir do modelo `.env.example` e ajuste as opções desejadas (como `SERVER_PORT`, `APP_NAME` e `FIREWALL_ALLOWED_SUBNETS`).
3. Dê **dois cliques** em **`ServerMonitor-Gerenciador.bat`** e escolha **`[1] Iniciar dashboard`**.
4. Aceite o pedido de permissão de Administrador (UAC). Se os serviços ainda não estiverem instalados, o gerenciador oferecerá executar o instalador automaticamente.
5. O instalador (`instalar-no-servidor.ps1`) executa automaticamente:
   - Verifica se a porta configurada (`SERVER_PORT`, padrão `8080`) está livre; se estiver ocupada, utiliza a porta alternativa (`SERVER_FALLBACK_PORT`, padrão `3000`).
   - Cria `agent\config.json` a partir de `agent\config.example.json` (se ainda não existir) e gera chaves aleatórias seguras para `apiKey` e `backup.apiToken`.
   - Cria uma regra no Firewall do Windows restrita às sub-redes e perfis configurados em `.env`.
   - Registra as Tarefas Agendadas em segundo plano (`ServerMonitorDashboard` e `ServerMonitorAgente`) iniciando com o Windows.
   - Inicia os serviços e exibe os endereços de acesso na tela.

---

## PASSO 2 — Abrir a Dashboard em outros dispositivos

Nos computadores clientes ou celulares da mesma rede autorizada, **não é necessário instalar nada**. Abra o navegador e acesse usando o hostname ou IP do servidor, acompanhado da porta configurada:

- **Pelo hostname:** `http://server-01:8080`
- **Pelo IP local:** `http://192.168.1.100:8080`
- **Via VPN (se configurada):** utilize o endereço virtual ou hostname da VPN (ex.: `http://10.8.0.10:8080`)

*(Caso configure `SERVER_PORT=80` e a porta 80 esteja disponível, o acesso ocorre sem precisar informar `:8080`.)*

---

## PASSO 3 — Configurar um endereço personalizado (Opcional)

Se desejar acessar a dashboard utilizando um nome amigável na sua rede (exemplo ilustrativo: `http://monitor.example.test:8080`):

1. **No servidor DNS ou roteador da rede:** cadastre uma entrada DNS local apontando `monitor.example.test` para o IP do servidor (`192.168.1.100`).
2. **Ou diretamente no arquivo `hosts` do dispositivo cliente:**
   - No Windows, abra o Bloco de Notas **como Administrador**.
   - Abra `C:\Windows\System32\drivers\etc\hosts`.
   - Adicione ao final:
     ```text
     192.168.1.100   monitor.example.test
     ```
   - Opcionalmente, defina `NETWORK_DOMAIN=monitor.example.test` no `.env` do servidor para exibi-lo no modal **Como conectar**.

---

## PASSO 4 — Gerenciar, atualizar ou desinstalar

- **Iniciar, reiniciar, encerrar ou checar status:** abra **`ServerMonitor-Gerenciador.bat`** e selecione a opção desejada no menu (`[1]` a `[4]`).
- **Atualizar arquivos:** após substituir scripts em `server\`, `agent\` ou `config\`, abra **`ServerMonitor-Gerenciador.bat`** e escolha **`[2] Reiniciar dashboard`**. Alterações apenas em `public\` refletem ao recarregar o navegador.
- **Desinstalar tarefas e regras de firewall:** abra o PowerShell como Administrador e execute:
  ```powershell
  powershell -ExecutionPolicy Bypass -File "C:\ServerMonitor\desinstalar-do-servidor.ps1"
  ```
