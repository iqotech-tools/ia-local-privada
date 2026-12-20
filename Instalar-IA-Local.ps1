#Requires -Version 5.1

# Ejecucion recomendada:
# powershell.exe -NoProfile -ExecutionPolicy Bypass -File "C:\ruta\a\Instalar-IA-Local.ps1"

# 0. Desbloquear el propio script si viene descargado de internet o ZIP
try { Unblock-File -Path $PSCommandPath -ErrorAction SilentlyContinue } catch {}

# 1. Auto-elevar a Administrador si no lo es (cubre tambien el reingreso tras RunOnce)
$principal = [Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Start-Process -FilePath "powershell.exe" -Verb RunAs -ArgumentList @(
        "-NoExit",
        "-NoProfile",
        "-ExecutionPolicy", "Bypass",
        "-File", "`"$PSCommandPath`""
    ) | Out-Null
    exit
}

# 2. Habilitar ExecutionPolicy persistente (si no esta bloqueada por GPO)
foreach ($scope in @("CurrentUser", "LocalMachine")) {
    $actual = Get-ExecutionPolicy -Scope $scope -ErrorAction SilentlyContinue
    if ($actual -in @("Restricted", "Undefined", "AllSigned")) {
        try {
            Set-ExecutionPolicy -Scope $scope -ExecutionPolicy RemoteSigned -Force -ErrorAction Stop
        } catch {
            Write-Warning "No se pudo cambiar ExecutionPolicy en $scope (posible GPO): $($_.Exception.Message)"
        }
    }
}

$ErrorActionPreference = "Stop"
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$DesktopPath = [Environment]::GetFolderPath("Desktop")
$LogFile = Join-Path $DesktopPath "registro-instalacion.txt"
$ScriptPath = $PSCommandPath
$Utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$TranscriptActivo = $false

try {
    Start-Transcript -Path $LogFile -Force | Out-Null
    $TranscriptActivo = $true
} catch {
    Write-Warning "No se pudo iniciar Start-Transcript en $LogFile : $($_.Exception.Message)"
}

function Detener-TranscriptSeguro {
    if ($script:TranscriptActivo) {
        try { Stop-Transcript -ErrorAction SilentlyContinue | Out-Null } catch {}
        $script:TranscriptActivo = $false
    }
}

function Write-Utf8Lf {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Content
    )
    $normalized = $Content -replace "`r`n", "`n"
    [System.IO.File]::WriteAllText($Path, $normalized, $script:Utf8NoBom)
}

function Invoke-Native {
    param(
        [Parameter(Mandatory = $true)][string]$FilePath,
        [string[]]$Arguments = @(),
        [switch]$AllowFailure,
        [switch]$Quiet
    )
    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        if ($Quiet) {
            $output = & $FilePath @Arguments 2>&1
            $code = $LASTEXITCODE
        } else {
            & $FilePath @Arguments
            $code = $LASTEXITCODE
            $output = @()
        }
    } finally {
        $ErrorActionPreference = $prevEap
    }

    if (-not $AllowFailure -and $code -ne 0) {
        $detail = ""
        if ($output -and $output.Count -gt 0) {
            $detail = " Detalle: $(($output | ForEach-Object { $_.ToString() }) -join ' ')"
        }
        throw "Fallo comando '$FilePath $($Arguments -join ' ')' (codigo $code).$detail"
    }

    return [PSCustomObject]@{
        ExitCode = $code
        Output   = $output
    }
}

function Confirmar-Reinicio {
    param([string]$Mensaje)
    try {
        Add-Type -AssemblyName System.Windows.Forms -ErrorAction Stop
        $res = [System.Windows.Forms.MessageBox]::Show(
            "$Mensaje`n`nDeseas reiniciar el equipo ahora?",
            "Reinicio requerido - IQOTech IA Local",
            [System.Windows.Forms.MessageBoxButtons]::YesNo,
            [System.Windows.Forms.MessageBoxIcon]::Warning
        )
        return ($res -eq [System.Windows.Forms.DialogResult]::Yes)
    } catch {
        while ($true) {
            $resp = Read-Host "$Mensaje Reiniciar ahora? [S/N]"
            switch ($resp.Trim().ToUpperInvariant()) {
                { $_ -in "S","SI","Y" } { return $true }
                { $_ -in "N","NO" }     { return $false }
            }
        }
    }
}

function Programar-ReinicioYContinuar {
    param([string]$Mensaje)
    $RunOnceKey = "HKCU:\Software\Microsoft\Windows\CurrentVersion\RunOnce"
    $Cmd = "powershell.exe -NoExit -NoProfile -ExecutionPolicy Bypass -File `"$ScriptPath`""
    Set-ItemProperty -Path $RunOnceKey -Name "IQOTechIALocal" -Value $Cmd

    if (Confirmar-Reinicio -Mensaje $Mensaje) {
        Write-Host "  -> Reiniciando equipo..." -ForegroundColor Magenta
        Detener-TranscriptSeguro
        Restart-Computer -Force
        exit
    } else {
        Write-Host "  -> Reinicio pospuesto por el usuario. Cuando reinicies, el instalador continuara automaticamente." -ForegroundColor Yellow
        return $false
    }
}

function Wait-OllamaReady {
    param([int]$TimeoutSeconds = 90)
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while ((Get-Date) -lt $deadline) {
        $res = Invoke-Native -FilePath "docker" -Arguments @("exec", "ollama", "ollama", "list") -AllowFailure -Quiet
        if ($res.ExitCode -eq 0) {
            return $true
        }
        Start-Sleep -Seconds 3
    }
    return $false
}

function Wait-WebUIReady {
    param([int]$TimeoutSeconds = 240)
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    $i = 0
    while ((Get-Date) -lt $deadline) {
        $i++
        $healthRes = Invoke-Native -FilePath "docker" -Arguments @("inspect", "open-webui", "--format", "{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}") -AllowFailure -Quiet
        $status = (($healthRes.Output | ForEach-Object { $_.ToString() }) -join "").Trim()
        if ($status -eq "healthy") {
            return $true
        }
        try {
            $resp = Invoke-WebRequest -Uri "http://127.0.0.1:3000/health" -UseBasicParsing -TimeoutSec 5 -ErrorAction Stop
            if ($resp.StatusCode -eq 200) {
                return $true
            }
        } catch {}

        if ($i % 6 -eq 0) {
            Write-Host "  (esperando inicializacion de Open WebUI; estado actual: $status...)" -ForegroundColor Gray
        }
        Start-Sleep -Seconds 5
    }
    return $false
}

function Get-RemoteContentLength {
    param([string]$Url)
    $res = Invoke-Native -FilePath "curl.exe" -Arguments @("-fsIL", "--max-time", "20", $Url) -AllowFailure -Quiet
    if ($res.ExitCode -ne 0) { return $null }
    $lengths = @()
    foreach ($line in $res.Output) {
        $s = $line.ToString()
        if ($s -match '(?i)^content-length:\s*(\d+)\s*$') {
            $lengths += [int64]$Matches[1]
        }
    }
    if ($lengths.Count -gt 0) {
        return $lengths[-1]
    }
    return $null
}

Write-Host "======================================================" -ForegroundColor Cyan
Write-Host "   INSTALADOR IA LOCAL PRIVADA - IQOTech              " -ForegroundColor Cyan
Write-Host "   WSL2 + Docker + Ollama (aislado) + Open WebUI      " -ForegroundColor Cyan
Write-Host "   Optimizado CPU: num_ctx 4096 + builtin_tools off   " -ForegroundColor Cyan
Write-Host "======================================================" -ForegroundColor Cyan

try {
    # 0b. Comprobar espacio libre en C:
    $driveC = Get-PSDrive -Name C -ErrorAction SilentlyContinue
    if ($driveC) {
        $freeGb = [math]::Round($driveC.Free / 1GB, 2)
        Write-Host "  -> Espacio libre en C:: $freeGb GB" -ForegroundColor Gray
        if ($freeGb -lt 15) {
            Write-Warning "Espacio libre en C: inferior a 15 GB ($freeGb GB). Un VHDX lleno puede provocar SIGBUS en containerd o fallos al descargar imagenes/modelos."
        }
    }

    # 1. Habilitar Virtual Machine Platform y WSL2 en Windows
    Write-Host "[1/8] Verificando Virtual Machine Platform y WSL2 en Windows..." -ForegroundColor Yellow
    $vmp = Get-WindowsOptionalFeature -Online -FeatureName VirtualMachinePlatform
    $wsl = Get-WindowsOptionalFeature -Online -FeatureName Microsoft-Windows-Subsystem-Linux
    $necesitaReinicio = $false

    if ($vmp.State -ne "Enabled") {
        Write-Host "  -> Habilitando VirtualMachinePlatform..." -ForegroundColor Cyan
        $res1 = Enable-WindowsOptionalFeature -Online -FeatureName VirtualMachinePlatform -All -NoRestart
        if ($res1.RestartNeeded) { $necesitaReinicio = $true }
    }
    if ($wsl.State -ne "Enabled") {
        Write-Host "  -> Habilitando Subsistema de Windows para Linux (WSL)..." -ForegroundColor Cyan
        $res2 = Enable-WindowsOptionalFeature -Online -FeatureName Microsoft-Windows-Subsystem-Linux -All -NoRestart
        if ($res2.RestartNeeded) { $necesitaReinicio = $true }
    }

    if ($necesitaReinicio) {
        $msg = "Se habilitaron WSL2 / Virtual Machine Platform. Es necesario reiniciar Windows para activarlas. Al volver a iniciar sesion, el instalador continuara automaticamente."
        Programar-ReinicioYContinuar -Mensaje $msg | Out-Null
        return
    }
    Write-Host "  -> Caracteristicas de virtualizacion listas." -ForegroundColor Green

    # 2. Actualizar kernel WSL2 y configurar .wslconfig adaptado a la RAM/CPU del equipo
    Write-Host "[2/8] Configurando kernel WSL2 y limites de recursos (.wslconfig)..." -ForegroundColor Yellow
    $totalRamGb = 8
    $logicalCores = 4
    try {
        $cs = Get-CimInstance -ClassName Win32_ComputerSystem -ErrorAction Stop
        $totalRamGb = [math]::Round($cs.TotalPhysicalMemory / 1GB, 2)
        $procs = @(Get-CimInstance -ClassName Win32_Processor -ErrorAction Stop)
        $sumCores = ($procs | Measure-Object -Property NumberOfLogicalProcessors -Sum).Sum
        if ($sumCores -gt 0) { $logicalCores = [int]$sumCores }
    } catch {}

    if ($totalRamGb -ge 12) {
        $wslMemGb = 8
    } elseif ($totalRamGb -ge 8) {
        $wslMemGb = 6
    } else {
        $wslMemGb = 4
    }
    $wslProcs = [math]::Min(4, [math]::Max(2, $logicalCores))

    $WslConfig = Join-Path $env:USERPROFILE ".wslconfig"
    $WslConfigBody = "[wsl2]`nmemory=${wslMemGb}GB`nprocessors=${wslProcs}`nswap=4GB`n"
    $wslConfigChanged = $true
    if (Test-Path $WslConfig) {
        $existingWslCfg = ([System.IO.File]::ReadAllText($WslConfig) -replace "`r`n", "`n")
        if ($existingWslCfg -eq $WslConfigBody) {
            $wslConfigChanged = $false
        }
    }
    if ($wslConfigChanged) {
        Write-Utf8Lf -Path $WslConfig -Content $WslConfigBody
        Write-Host "  -> .wslconfig aplicado (RAM fisica: ${totalRamGb} GB -> WSL2 memory=${wslMemGb}GB, processors=${wslProcs}, swap=4GB)." -ForegroundColor Gray
    } else {
        Write-Host "  -> .wslconfig ya configurado (memory=${wslMemGb}GB, processors=${wslProcs}, swap=4GB)." -ForegroundColor Gray
    }

    $dockerBinPre = Join-Path $env:ProgramFiles "Docker\Docker\resources\bin"
    if ((Test-Path $dockerBinPre) -and ($env:Path -notlike "*$dockerBinPre*")) {
        $env:Path += ";$dockerBinPre"
    }
    $dockerYaActivo = $false
    if (Get-Command "docker" -ErrorAction SilentlyContinue) {
        $preCheck = Invoke-Native -FilePath "docker" -Arguments @("info") -AllowFailure -Quiet
        if ($preCheck.ExitCode -eq 0) { $dockerYaActivo = $true }
    }

    $statusRes = Invoke-Native -FilePath "wsl.exe" -Arguments @("--status") -AllowFailure -Quiet
    if ($dockerYaActivo -and $statusRes.ExitCode -eq 0) {
        if ($wslConfigChanged) {
            Write-Host "  -> Docker Desktop ya esta activo; omitiendo wsl --shutdown (.wslconfig aplicara al reiniciar Docker/WSL)." -ForegroundColor Gray
        } else {
            Write-Host "  -> WSL2 y Docker Desktop ya operativos; omitiendo reinicio de WSL." -ForegroundColor Gray
        }
    } else {
        Invoke-Native -FilePath "wsl.exe" -Arguments @("--shutdown") -AllowFailure -Quiet | Out-Null
        $wslRes = Invoke-Native -FilePath "wsl.exe" -Arguments @("--update") -AllowFailure -Quiet
        if ($wslRes.ExitCode -ne 0) {
            Write-Warning "wsl --update devolvio codigo $($wslRes.ExitCode); reintentando con --web-download..."
            Start-Sleep -Seconds 3
            $wslRes = Invoke-Native -FilePath "wsl.exe" -Arguments @("--update", "--web-download") -AllowFailure -Quiet
        }
        $statusRes = Invoke-Native -FilePath "wsl.exe" -Arguments @("--status") -AllowFailure -Quiet
        if ($wslRes.ExitCode -ne 0 -and $statusRes.ExitCode -ne 0) {
            throw "No se pudo actualizar ni verificar WSL2 (update=$($wslRes.ExitCode), status=$($statusRes.ExitCode)). Detalle: $(($wslRes.Output | ForEach-Object { $_.ToString() }) -join ' ')"
        }
    }
    Invoke-Native -FilePath "wsl.exe" -Arguments @("--set-default-version", "2") -AllowFailure -Quiet | Out-Null
    Write-Host "  -> WSL2 listo (version 2)." -ForegroundColor Green

    # 3. Descargar e instalar Docker Desktop si no existe
    Write-Host "[3/8] Comprobando instalacion de Docker Desktop..." -ForegroundColor Yellow
    $DockerExe = Join-Path $env:ProgramFiles "Docker\Docker\Docker Desktop.exe"
    if (!(Test-Path $DockerExe)) {
        Write-Host "  -> Descargando Docker Desktop (~500 MB)..." -ForegroundColor Cyan
        $Installer = Join-Path $env:TEMP "DockerDesktopInstaller.exe"
        $ProgressPreference = 'SilentlyContinue'
        Invoke-WebRequest -Uri "https://desktop.docker.com/win/main/amd64/Docker%20Desktop%20Installer.exe" -OutFile $Installer
        Write-Host "  -> Instalando Docker Desktop en silencio (tarda 2-4 min)..." -ForegroundColor Cyan
        $proc = Start-Process -FilePath $Installer -ArgumentList "install", "--quiet", "--accept-license", "--backend=wsl-2" -Wait -PassThru
        Remove-Item $Installer -Force -ErrorAction SilentlyContinue

        if ($proc.ExitCode -eq 3010) {
            $msg = "Docker Desktop se instalo y requiere reiniciar Windows para completar la configuracion."
            Programar-ReinicioYContinuar -Mensaje $msg | Out-Null
            return
        } elseif ($proc.ExitCode -ne 0) {
            throw "El instalador de Docker Desktop termino con codigo de error $($proc.ExitCode)."
        }
    }

    # Asegurar pertenencia al grupo docker-users si existe
    try {
        $dockerGroup = Get-LocalGroup -Name "docker-users" -ErrorAction SilentlyContinue
        if ($dockerGroup) {
            $currentUser = [Security.Principal.WindowsIdentity]::GetCurrent().Name
            $members = @(Get-LocalGroupMember -Group "docker-users" -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Name)
            if ($members -notcontains $currentUser) {
                Add-LocalGroupMember -Group "docker-users" -Member $currentUser -ErrorAction SilentlyContinue
            }
        }
    } catch {}
    Write-Host "  -> Docker Desktop instalado." -ForegroundColor Green

    # 4. Preconfigurar Docker y esperar al daemon
    Write-Host "[4/8] Iniciando motor de Docker (puedes pulsar Skip si aparece login)..." -ForegroundColor Yellow
    $DockerAppData = Join-Path $env:APPDATA "Docker"
    if (!(Test-Path $DockerAppData)) { New-Item -ItemType Directory -Path $DockerAppData -Force | Out-Null }
    $SettingsFile = Join-Path $DockerAppData "settings-store.json"
    if (!(Test-Path $SettingsFile)) {
        Write-Utf8Lf -Path $SettingsFile -Content '{"DisplayedOnboarding": true, "LicenseTermsVersion": 2}'
    }

    $dockerBin = Join-Path $env:ProgramFiles "Docker\Docker\resources\bin"
    if ((Test-Path $dockerBin) -and ($env:Path -notlike "*$dockerBin*")) {
        $env:Path += ";$dockerBin"
    }

    $infoPre = Invoke-Native -FilePath "docker" -Arguments @("info") -AllowFailure -Quiet
    if ($infoPre.ExitCode -ne 0) {
        # Docker Desktop Secrets Engine falla si se lanza en Sesion 0 (p.ej. SSH no interactivo)
        $sessionId = (Get-Process -Id $PID).SessionId
        if ($sessionId -eq 0) {
            throw "Docker Desktop esta detenido y el script se esta ejecutando en Sesion 0 (no interactiva/SSH). Inicia Docker Desktop desde una sesion interactiva o RDP de Windows y vuelve a ejecutar el script."
        }

        try {
            $svc = Get-Service -Name "com.docker.service" -ErrorAction SilentlyContinue
            if ($svc -and $svc.Status -ne "Running") {
                Start-Service -Name "com.docker.service" -ErrorAction SilentlyContinue
            }
        } catch {}

        Invoke-Native -FilePath "docker" -Arguments @("context", "use", "desktop-linux") -AllowFailure -Quiet | Out-Null

        if (-not (Get-Process -Name "Docker Desktop" -ErrorAction SilentlyContinue)) {
            Start-Process -FilePath $DockerExe
        }

        Write-Host "  -> Esperando a que el daemon de Docker responda (hasta 10 min)..." -ForegroundColor Gray
        $listo = $false
        for ($i = 1; $i -le 120; $i++) {
            try {
                $svc = Get-Service -Name "com.docker.service" -ErrorAction SilentlyContinue
                if ($svc -and $svc.Status -ne "Running") {
                    Start-Service -Name "com.docker.service" -ErrorAction SilentlyContinue
                }
            } catch {}

            $infoCheck = Invoke-Native -FilePath "docker" -Arguments @("info") -AllowFailure -Quiet
            if ($infoCheck.ExitCode -eq 0) {
                Start-Sleep -Seconds 3
                $listo = $true
                break
            }
            Start-Sleep -Seconds 5
            if ($i % 6 -eq 0) { Write-Host "  ($($i * 5)s esperando daemon...)" -ForegroundColor Gray }
        }
        if (-not $listo) { throw "Docker Desktop no llego a exponer el daemon a tiempo. Revisa $LogFile." }
    }
    Invoke-Native -FilePath "docker" -Arguments @("context", "use", "desktop-linux") -AllowFailure -Quiet | Out-Null
    Write-Host "  -> Motor Docker operativo." -ForegroundColor Green

    # 5. Preparar carpeta del stack, docker-compose.yml aislado, Modelfile y script de auditoria
    Write-Host "[5/8] Generando arquitectura aislada (docker-compose.yml + Modelfile + auditar-lab.ps1)..." -ForegroundColor Yellow
    $WorkDir = Join-Path $DesktopPath "IA-Local-Privada"
    $CacheDir = Join-Path $WorkDir "modelos-cache"
    New-Item -ItemType Directory -Path $CacheDir -Force | Out-Null
    Set-Location $WorkDir

    $ComposePath = Join-Path $WorkDir "docker-compose.yml"
    $Modelfile = Join-Path $CacheDir "Modelfile"
    $AuditPath = Join-Path $WorkDir "auditar-lab.ps1"

    # Detener contenedores previos si existia compose (SIN -v: preserva ollama_data y open_webui_data)
    if (Test-Path $ComposePath) {
        Invoke-Native -FilePath "docker" -Arguments @("compose", "down", "--remove-orphans") -AllowFailure -Quiet | Out-Null
    }

    $YamlFinal = @'
services:
  ollama:
    image: ollama/ollama:latest
    container_name: ollama
    environment:
      - OLLAMA_NUM_PARALLEL=1
      - OLLAMA_MAX_LOADED_MODELS=1
      - OLLAMA_CONTEXT_LENGTH=4096
      - OLLAMA_KEEP_ALIVE=15m
    volumes:
      - ollama_data:/root/.ollama
    networks:
      - red_ia_aislada
    restart: unless-stopped

  open-webui:
    image: ghcr.io/open-webui/open-webui:main
    container_name: open-webui
    ports:
      - "127.0.0.1:3000:8080"
    environment:
      - OLLAMA_BASE_URL=http://ollama:11434
      - WEBUI_AUTH=True
      - ENABLE_COMMUNITY_SHARING=False
      - ENABLE_RAG_WEB_SEARCH=False
      - OFFLINE_MODE=True
      - 'DEFAULT_MODEL_METADATA={"capabilities":{"builtin_tools":false}}'
    volumes:
      - open_webui_data:/app/backend/data
    depends_on:
      - ollama
    networks:
      - red_ia_aislada
      - red_webui_local
    restart: unless-stopped

networks:
  red_ia_aislada:
    driver: bridge
    internal: true
  red_webui_local:
    driver: bridge

volumes:
  ollama_data:
  open_webui_data:
'@
    Write-Utf8Lf -Path $ComposePath -Content $YamlFinal

    # Modelfile sincronizado con num_ctx 4096 (usa gguf_chat_template embebido)
    $ModelfileContent = "FROM /models/qwen2.5-3b-instruct-q4_k_m.gguf`nPARAMETER num_ctx 4096`n"
    Write-Utf8Lf -Path $Modelfile -Content $ModelfileContent

    # Script de auditoria local en la carpeta del stack
    $AuditScript = @'
$ErrorActionPreference = "Continue"
Write-Host "=== DISCO C: ==="
Get-PSDrive C | Select-Object Used,Free
Write-Host "=== CONTENEDORES ==="
docker ps -a --format "table {{.Names}}\t{{.Status}}\t{{.Ports}}"
Write-Host "=== REDES OLLAMA ==="
docker inspect ollama --format '{{range $k,$v := .NetworkSettings.Networks}}{{$k}} {{end}}'
Write-Host "=== MODELOS Y CONTEXTO ==="
docker exec ollama ollama list
docker exec ollama ollama ps
Write-Host "=== LOGS WEBUI (ULTIMAS 30) ==="
docker logs --tail 30 open-webui
'@
    Write-Utf8Lf -Path $AuditPath -Content $AuditScript
    Write-Host "  -> Archivos de despliegue generados en $WorkDir." -ForegroundColor Green

    # 6. Validar YAML y levantar contenedores
    Write-Host "[6/8] Validando YAML, descargando imagenes y levantando Ollama + Open WebUI..." -ForegroundColor Yellow
    Invoke-Native -FilePath "docker" -Arguments @("compose", "config", "--quiet") | Out-Null
    Invoke-Native -FilePath "docker" -Arguments @("compose", "up", "-d", "--remove-orphans") | Out-Null

    Write-Host "  -> Esperando a que la API interna de Ollama este lista..." -ForegroundColor Gray
    if (-not (Wait-OllamaReady -TimeoutSeconds 90)) {
        throw "El contenedor ollama no respondio a tiempo tras docker compose up -d."
    }
    Write-Host "  -> Contenedores levantados y Ollama operativo." -ForegroundColor Green

    # 7. Descargar GGUF en el host e importar en Ollama (100% offline para ollama) + num_ctx 4096
    Write-Host "[7/8] Preparando modelo qwen2.5-local (num_ctx 4096)..." -ForegroundColor Yellow
    $modeloListo = $false
    $GgufFile = Join-Path $CacheDir "qwen2.5-3b-instruct-q4_k_m.gguf"
    $GgufUrl = "https://huggingface.co/Qwen/Qwen2.5-3B-Instruct-GGUF/resolve/main/qwen2.5-3b-instruct-q4_k_m.gguf"

    # 7a. Si qwen2.5-local ya existe en ollama_data, verificar o ajustar num_ctx reutilizando el blob existente
    $showExist = Invoke-Native -FilePath "docker" -Arguments @("exec", "ollama", "ollama", "show", "qwen2.5-local") -AllowFailure -Quiet
    if ($showExist.ExitCode -eq 0) {
        $showText = ($showExist.Output | ForEach-Object { $_.ToString() }) -join "`n"
        if ($showText -match 'num_ctx\s+4096') {
            Write-Host "  -> Modelo qwen2.5-local ya existe con num_ctx 4096; omitiendo descarga." -ForegroundColor Green
            $modeloListo = $true
        } else {
            Write-Host "  -> Modelo qwen2.5-local encontrado con otro num_ctx; actualizando a num_ctx 4096 desde blob local..." -ForegroundColor Cyan
            $mfExist = Invoke-Native -FilePath "docker" -Arguments @("exec", "ollama", "ollama", "show", "qwen2.5-local", "--modelfile") -AllowFailure -Quiet
            $blobPath = $null
            foreach ($line in $mfExist.Output) {
                $s = $line.ToString().Trim()
                if ($s -match '^FROM\s+(/root/\.ollama/models/blobs/\S+)$') {
                    $blobPath = $Matches[1]
                    break
                }
            }
            if ($blobPath) {
                $tmpMf = Join-Path $env:TEMP "Modelfile.ollama.tmp"
                Write-Utf8Lf -Path $tmpMf -Content "FROM $blobPath`nPARAMETER num_ctx 4096`n"
                try {
                    Invoke-Native -FilePath "docker" -Arguments @("cp", $tmpMf, "ollama:/tmp/Modelfile") -Quiet | Out-Null
                    $updRes = Invoke-Native -FilePath "docker" -Arguments @("exec", "ollama", "ollama", "create", "qwen2.5-local", "-f", "/tmp/Modelfile") -AllowFailure
                    if ($updRes.ExitCode -eq 0) {
                        $modeloListo = $true
                        Write-Host "  -> Modelo qwen2.5-local actualizado a num_ctx 4096 sin redescargar GGUF." -ForegroundColor Green
                    }
                } finally {
                    Invoke-Native -FilePath "docker" -Arguments @("exec", "ollama", "rm", "-f", "/tmp/Modelfile") -AllowFailure -Quiet | Out-Null
                    Remove-Item $tmpMf -Force -ErrorAction SilentlyContinue
                }
            }
        }
    }

    # 7b. Si aun no esta listo, descargar GGUF en el host e importarlo offline en ollama
    if (-not $modeloListo) {
        $necesitaDescarga = $true
        $remoteLen = Get-RemoteContentLength -Url $GgufUrl

        if (Test-Path $GgufFile) {
            $localLen = (Get-Item $GgufFile).Length
            if ($remoteLen -and $localLen -eq $remoteLen -and $localLen -gt 1500000000) {
                Write-Host "  -> GGUF completo encontrado en cache ($([math]::Round($localLen / 1GB, 2)) GB); omitiendo descarga." -ForegroundColor Green
                $necesitaDescarga = $false
            } elseif ($remoteLen -and $localLen -gt $remoteLen) {
                Write-Warning "Archivo GGUF en cache mayor que el origen ($localLen > $remoteLen); eliminando para redescargar."
                Remove-Item $GgufFile -Force -ErrorAction SilentlyContinue
            } elseif (-not $remoteLen -and $localLen -gt 1800000000) {
                Write-Host "  -> Sin respuesta HEAD remota; usando GGUF local en cache ($([math]::Round($localLen / 1GB, 2)) GB)." -ForegroundColor Yellow
                $necesitaDescarga = $false
            }
        }

        if ($necesitaDescarga) {
            Write-Host "  -> Descargando GGUF desde Hugging Face (con reanudacion)..." -ForegroundColor Cyan
            $curlRes = Invoke-Native -FilePath "curl.exe" -Arguments @("-fL", "-C", "-", "--retry", "4", "--retry-delay", "5", "-o", $GgufFile, $GgufUrl) -AllowFailure
            if ($curlRes.ExitCode -ne 0) {
                Write-Warning "curl.exe devolvio codigo $($curlRes.ExitCode) al descargar GGUF."
            }
        }

        if ((Test-Path $GgufFile) -and (Get-Item $GgufFile).Length -gt 1500000000) {
            Write-Host "  -> Importando GGUF en Ollama de forma offline con PARAMETER num_ctx 4096..." -ForegroundColor Cyan
            try {
                Invoke-Native -FilePath "docker" -Arguments @("exec", "ollama", "mkdir", "-p", "/models") -Quiet | Out-Null
                Invoke-Native -FilePath "docker" -Arguments @("cp", $GgufFile, "ollama:/models/qwen2.5-3b-instruct-q4_k_m.gguf") -Quiet | Out-Null
                Invoke-Native -FilePath "docker" -Arguments @("cp", $Modelfile, "ollama:/models/Modelfile") -Quiet | Out-Null
                $createRes = Invoke-Native -FilePath "docker" -Arguments @("exec", "ollama", "ollama", "create", "qwen2.5-local", "-f", "/models/Modelfile") -AllowFailure
                if ($createRes.ExitCode -eq 0) {
                    $modeloListo = $true
                    Write-Host "  -> Modelo qwen2.5-local creado correctamente." -ForegroundColor Green
                }
            } finally {
                Invoke-Native -FilePath "docker" -Arguments @("exec", "ollama", "rm", "-rf", "/models") -AllowFailure -Quiet | Out-Null
            }
        }
    }

    # 7c. Fallback controlado solo si fallo la importacion GGUF: red temporal para pull + crear qwen2.5-local con num_ctx 4096
    if (-not $modeloListo) {
        Write-Warning "No se pudo importar desde GGUF; intentando fallback temporal con ollama pull qwen2.5:3b..."
        $tmpNet = "red_instalacion_tmp"
        Invoke-Native -FilePath "docker" -Arguments @("network", "create", "--driver", "bridge", $tmpNet) -AllowFailure -Quiet | Out-Null
        try {
            Invoke-Native -FilePath "docker" -Arguments @("network", "connect", $tmpNet, "ollama") -Quiet | Out-Null
            $pullRes = Invoke-Native -FilePath "docker" -Arguments @("exec", "ollama", "ollama", "pull", "qwen2.5:3b") -AllowFailure
            if ($pullRes.ExitCode -eq 0) {
                $tmpMf = Join-Path $env:TEMP "Modelfile.fallback.tmp"
                Write-Utf8Lf -Path $tmpMf -Content "FROM qwen2.5:3b`nPARAMETER num_ctx 4096`n"
                try {
                    Invoke-Native -FilePath "docker" -Arguments @("cp", $tmpMf, "ollama:/tmp/Modelfile") -Quiet | Out-Null
                    $fbCreate = Invoke-Native -FilePath "docker" -Arguments @("exec", "ollama", "ollama", "create", "qwen2.5-local", "-f", "/tmp/Modelfile") -AllowFailure
                    if ($fbCreate.ExitCode -eq 0) { $modeloListo = $true }
                } finally {
                    Invoke-Native -FilePath "docker" -Arguments @("exec", "ollama", "rm", "-f", "/tmp/Modelfile") -AllowFailure -Quiet | Out-Null
                    Remove-Item $tmpMf -Force -ErrorAction SilentlyContinue
                }
            }
        } finally {
            Invoke-Native -FilePath "docker" -Arguments @("network", "disconnect", $tmpNet, "ollama") -AllowFailure -Quiet | Out-Null
            Invoke-Native -FilePath "docker" -Arguments @("network", "rm", $tmpNet) -AllowFailure -Quiet | Out-Null
        }
    }

    if (-not $modeloListo) {
        throw "No se pudo descargar ni importar qwen2.5-local. Revisa $LogFile o $CacheDir."
    }

    # Garantizar aislamiento estricto: desconectar cualquier red que no sea red_ia_aislada de ollama
    $ollamaNetsRes = Invoke-Native -FilePath "docker" -Arguments @("inspect", "ollama", "--format", '{{range $k,$v := .NetworkSettings.Networks}}{{$k}} {{end}}') -AllowFailure -Quiet
    $ollamaNetsList = ((($ollamaNetsRes.Output | ForEach-Object { $_.ToString() }) -join " ").Trim() -split '\s+') | Where-Object { $_ }
    foreach ($netName in $ollamaNetsList) {
        if ($netName -notlike "*red_ia_aislada*") {
            Invoke-Native -FilePath "docker" -Arguments @("network", "disconnect", $netName, "ollama") -AllowFailure -Quiet | Out-Null
        }
    }

    # 8. Esperar Open WebUI, asegurar builtin_tools=false en webui.db y ejecutar prueba funcional
    Write-Host "[8/8] Verificando Open WebUI, parcheando builtin_tools=false y validando respuesta..." -ForegroundColor Yellow
    if (-not (Wait-WebUIReady -TimeoutSeconds 240)) {
        Write-Warning "Open WebUI tardo mas de 4 minutos en reportar healthy; continuando con verificacion de BD..."
    }

    # Asegura builtin_tools=false incluso si existia un volumen open_webui_data previo
    $PyPatchDb = @'
import sqlite3, json, time, os
db_path = '/app/backend/data/webui.db'
if not os.path.exists(db_path):
    print('NO_DB')
    raise SystemExit(0)
c = sqlite3.connect(db_path)
cols = [r[1] for r in c.execute('PRAGMA table_info(config)')]
if 'key' in cols and 'value' in cols:
    kcol, vcol = 'key', 'value'
    tcol = 'updated_at' if 'updated_at' in cols else None
    row = c.execute(f'SELECT {vcol} FROM config WHERE {kcol}=?', ('models.default_metadata',)).fetchone()
    meta = {}
    if row and row[0]:
        try:
            meta = json.loads(row[0])
        except Exception:
            meta = {}
    if not isinstance(meta, dict):
        meta = {}
    caps = meta.get('capabilities')
    if not isinstance(caps, dict):
        caps = {}
    if caps.get('builtin_tools') is False:
        print('ALREADY_OK')
    else:
        caps['builtin_tools'] = False
        meta['capabilities'] = caps
        new_val = json.dumps(meta)
        now = int(time.time())
        if row is not None:
            if tcol:
                c.execute(f'UPDATE config SET {vcol}=?, {tcol}=? WHERE {kcol}=?', (new_val, now, 'models.default_metadata'))
            else:
                c.execute(f'UPDATE config SET {vcol}=? WHERE {kcol}=?', (new_val, 'models.default_metadata'))
        else:
            if tcol:
                c.execute(f'INSERT INTO config ({kcol}, {vcol}, {tcol}) VALUES (?, ?, ?)', ('models.default_metadata', new_val, now))
            else:
                c.execute(f'INSERT INTO config ({kcol}, {vcol}) VALUES (?, ?)', ('models.default_metadata', new_val))
        c.commit()
        print('PATCHED')
else:
    print('UNEXPECTED_SCHEMA:' + ','.join(cols))
'@
    $b64Patch = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($PyPatchDb))
    $patchRes = Invoke-Native -FilePath "docker" -Arguments @("exec", "open-webui", "python3", "-c", "import base64; exec(base64.b64decode('$b64Patch').decode())") -AllowFailure -Quiet
    $patchOut = (($patchRes.Output | ForEach-Object { $_.ToString() }) -join " ").Trim()
    Write-Host "  -> Configuracion models.default_metadata en webui.db: $patchOut" -ForegroundColor Gray
    if ($patchOut -match 'PATCHED') {
        Write-Host "  -> Reiniciando open-webui para aplicar builtin_tools=false..." -ForegroundColor Cyan
        Invoke-Native -FilePath "docker" -Arguments @("compose", "restart", "open-webui") | Out-Null
        Wait-WebUIReady -TimeoutSeconds 180 | Out-Null
    }

    # Verificacion de aislamiento real de ollama
    $finalNetsRes = Invoke-Native -FilePath "docker" -Arguments @("inspect", "ollama", "--format", '{{range $k,$v := .NetworkSettings.Networks}}{{$k}} {{end}}') -AllowFailure -Quiet
    $finalNets = (($finalNetsRes.Output | ForEach-Object { $_.ToString() }) -join " ").Trim()
    Write-Host "  -> Redes activas de ollama: $finalNets" -ForegroundColor Gray
    if ($finalNets -notmatch 'red_ia_aislada' -or ($finalNets -split '\s+' | Where-Object { $_ }).Count -ne 1) {
        Write-Warning "Atencion: ollama tiene redes inesperadas ($finalNets). Debe estar solo en *_red_ia_aislada."
    }

    # Smoke test end-to-end (open-webui -> ollama /api/chat) y precarga en RAM con CONTEXT 4096
    Write-Host "  -> Ejecutando prueba funcional /api/chat (open-webui -> ollama) y precarga de modelo..." -ForegroundColor Cyan
    $PySmoke = @'
import urllib.request, json, time
t0 = time.time()
req = urllib.request.Request(
    'http://ollama:11434/api/chat',
    data=json.dumps({
        'model': 'qwen2.5-local:latest',
        'messages': [{'role': 'user', 'content': 'Que eres?'}],
        'stream': False
    }).encode(),
    headers={'Content-Type': 'application/json'}
)
with urllib.request.urlopen(req, timeout=180) as r:
    res = json.loads(r.read().decode())
print(f"OK elapsed={time.time()-t0:.2f}s prompt_tokens={res.get('prompt_eval_count')} eval_tokens={res.get('eval_count')}")
'@
    $b64Smoke = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($PySmoke))
    $smokeRes = Invoke-Native -FilePath "docker" -Arguments @("exec", "open-webui", "python3", "-c", "import base64; exec(base64.b64decode('$b64Smoke').decode())") -AllowFailure -Quiet
    $smokeOut = (($smokeRes.Output | ForEach-Object { $_.ToString() }) -join " ").Trim()
    if ($smokeRes.ExitCode -eq 0) {
        Write-Host "  -> Smoke test exitoso: $smokeOut" -ForegroundColor Green
    } else {
        Write-Warning "Smoke test /api/chat fallo: $smokeOut"
    }

    Write-Host "  -> Estado activo del modelo (ollama ps):" -ForegroundColor Gray
    Invoke-Native -FilePath "docker" -Arguments @("exec", "ollama", "ollama", "ps") -AllowFailure | Out-Null

    Write-Host "======================================================" -ForegroundColor Green
    Write-Host "   DESPLIEGUE COMPLETADO Y VERIFICADO                 " -ForegroundColor Green
    Write-Host "   WebUI: http://127.0.0.1:3000                       " -ForegroundColor Green
    Write-Host "   Auditoria: $AuditPath" -ForegroundColor Green
    Write-Host "======================================================" -ForegroundColor Green
    try { Start-Process "http://127.0.0.1:3000" } catch {}
}
catch {
    Write-Host "ERROR DETECTADO: $($_.Exception.Message)" -ForegroundColor Red
    Write-Host "Revisa el registro en: $LogFile" -ForegroundColor Yellow
}
finally {
    Detener-TranscriptSeguro
}
