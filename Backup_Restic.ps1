<#
.SYNOPSIS
    Sistema de Backup Incremental con Restic - Fase 7 (version final)
    Wake-on-LAN + Backup + Retencion/Prune + Check + Apagado remoto
    + Notificaciones Telegram (inicio / exito / error) + Monitor de progreso
    + Hardening: credenciales fuera del codigo (variable de entorno + DPAPI).
#>

[CmdletBinding()]
param()

# --- CONFIGURACION GENERAL ---------------------------------------------------
$ScriptBase          = "F:\Folder\ProyectoTFG"
$SourcePath          = "F:\Folder\ProyectoTFG\ArchivosBackup"
$LogDir              = Join-Path $ScriptBase "Logs"
$LogFile             = Join-Path $LogDir ("backup_" + (Get-Date -Format "yyyyMMdd") + ".log")
# La contrasena del repositorio Restic se lee de la variable de entorno de maquina
# RESTIC_PASSWORD, definida una sola vez (no se almacena en el codigo):
#   [Environment]::SetEnvironmentVariable("RESTIC_PASSWORD","<contrasena>","Machine")
# Restic la toma automaticamente del entorno.

# --- CONFIGURACION TELEGRAM (Fase 6) -----------------------------------------
# Bot dedicado al TFG (solo para pruebas / testing).
$TelegramToken      = "TU_BOT_TOKEN_AQUI"
$TelegramChatID     = "TU_CHAT_ID_AQUI"
# Umbral (GB) a partir del cual una copia se considera "pesada" y se notifica
# el progreso. En produccion se usaria un valor alto (p.ej. 50). Para las
# pruebas del TFG se baja a 1 GB para poder verificar el monitor con un fichero grande.
$MonitorThresholdGB = 1

# --- CONFIGURACION RED REMOTA ------------------------------------------------
$RemoteHost  = "IP_SERVIDOR"
$RemoteShare = "Backups_TFG"
# Credenciales de acceso a Ordenador2 (SMB / WinRM). Se leen de un fichero cifrado
# con DPAPI, ligado al usuario y a la maquina. Se genera UNA sola vez con:
#   Get-Credential | Export-Clixml $CredFile
$CredFile    = "C:\Users\user1\cred_ordenador2.xml"
$RemoteCred  = Import-Clixml $CredFile
$RemoteUser  = $RemoteCred.UserName
$UncBase     = "\\$RemoteHost\$RemoteShare"
$RepoPath    = "$UncBase\Repositorio_TFG"

# --- CONFIGURACION WOL / APAGADO REMOTO --------------------------------------
$GatewayIP          = "IP_NODO"
$GatewaySSHUser     = "root"
$RemoteMAC          = "XX:XX:XX:XX:XX:XX"
$WolInterface       = "nic0"
$WolRafagas         = 3
$WolWaitMax         = 300
$WinRMWaitMax       = 120
$ShutdownVerifyWait = 45

# --- FUNCIONES GENERALES -----------------------------------------------------

function Send-Telegram {
    param([string]$Message)
    $URL  = "https://api.telegram.org/bot$TelegramToken/sendMessage"
    $Body = @{ chat_id = $TelegramChatID; text = $Message; parse_mode = "Markdown" }
    try { Invoke-RestMethod -Uri $URL -Method Post -Body $Body -ErrorAction Stop | Out-Null } catch { }
}

function Write-Log {
    param(
        [string]$Message,
        [ValidateSet("INFO","OK","WARN","ERROR")]
        [string]$Level = "INFO"
    )
    $timestamp = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
    $entry = "[$timestamp][$Level] $Message"
    Add-Content -Path $LogFile -Value $entry -Encoding UTF8
    switch ($Level) {
        "OK"    { Write-Host $entry -ForegroundColor Green }
        "WARN"  { Write-Host $entry -ForegroundColor Yellow }
        "ERROR" { Write-Host $entry -ForegroundColor Red }
        default { Write-Host $entry -ForegroundColor Cyan }
    }
}

function Remove-OldLogs {
    param([int]$DaysToKeep = 30)
    if (-not (Test-Path $LogDir)) { return }
    Get-ChildItem -Path $LogDir -Filter "backup_*.log" |
        Where-Object { $_.LastWriteTime -lt (Get-Date).AddDays(-$DaysToKeep) } |
        ForEach-Object { Remove-Item $_.FullName -Force }
}

function Ensure-Restic {
    $localPath = Join-Path $ScriptBase "Restic\restic.exe"
    if (Test-Path $localPath) { return $localPath }
    $inPath = Get-Command restic.exe -ErrorAction SilentlyContinue
    if ($inPath) { return $inPath.Source }
    throw "No se encontro Restic."
}

function Test-PortFast {
    param([string]$IP, [int]$Port, [int]$TimeoutMs = 1000)
    $tcp = New-Object System.Net.Sockets.TcpClient
    try {
        $async = $tcp.BeginConnect($IP, $Port, $null, $null)
        $success = $async.AsyncWaitHandle.WaitOne($TimeoutMs, $false)
        if ($success) { $tcp.EndConnect($async) }
        return $success
    } catch { return $false } finally { $tcp.Close() }
}

# --- FUNCIONES SMB -----------------------------------------------------------

function Connect-RemoteShare {
    Write-Log "Verificando conectividad SMB con $RemoteHost..."
    if (-not (Test-Connection -ComputerName $RemoteHost -Count 1 -Quiet)) { throw "El host $RemoteHost no responde." }

    $existing = Get-SmbMapping -RemotePath $UncBase -ErrorAction SilentlyContinue
    if ($existing) { Remove-SmbMapping -RemotePath $UncBase -Force -ErrorAction SilentlyContinue }

    New-SmbMapping -RemotePath $UncBase -Username "$RemoteHost\$RemoteUser" -Password $RemoteCred.GetNetworkCredential().Password -Persistent $false -ErrorAction Stop | Out-Null
    Write-Log "Recurso SMB montado correctamente." -Level OK
}

function Disconnect-RemoteShare {
    $existing = Get-SmbMapping -RemotePath $UncBase -ErrorAction SilentlyContinue
    if ($existing) {
        Remove-SmbMapping -RemotePath $UncBase -Force -ErrorAction SilentlyContinue
        Write-Log "Recurso SMB desmontado: $UncBase" -Level OK
    }
}

# --- FUNCIONES WOL / APAGADO REMOTO ------------------------------------------

function Invoke-WakeOnLan {
    Write-Log "Enviando magic packet WoL via SSH -> Ordenador3 -> Ordenador2..."
    $sentOk = $false
    for ($i = 1; $i -le $WolRafagas; $i++) {
        $result = ssh -o BatchMode=yes -o StrictHostKeyChecking=no -o ConnectTimeout=5 "${GatewaySSHUser}@${GatewayIP}" "etherwake -i $WolInterface $RemoteMAC" 2>&1
        if ($LASTEXITCODE -eq 0) { $sentOk = $true; break }
        if ($i -lt $WolRafagas) { Start-Sleep -Seconds 1 }
    }
    if (-not $sentOk) { throw "El comando SSH WoL fallo." }
    Write-Log "Magic packet enviado correctamente." -Level OK
}

function Wait-ForHost {
    Write-Log "Esperando respuesta ICMP de Ordenador2..."
    $deadline = (Get-Date).AddSeconds($WolWaitMax)
    $online   = $false
    while ((Get-Date) -lt $deadline) {
        if (Test-Connection -ComputerName $RemoteHost -Count 1 -Quiet) {
            Write-Host " [ONLINE]" -ForegroundColor Green
            $online = $true
            break
        }
        Write-Host "." -NoNewline
        Start-Sleep -Seconds 1
    }
    Write-Host ""
    if (-not $online) { throw "Ordenador2 no respondio a tiempo." }
    Write-Log "Ordenador2 responde a ICMP." -Level OK
}

function Invoke-RemoteShutdown {
    Write-Log "Esperando WinRM (5985) para el apagado..."
    $winrmDeadline = (Get-Date).AddSeconds($WinRMWaitMax)
    $winrmReady    = $false
    while ((Get-Date) -lt $winrmDeadline) {
        if (Test-PortFast -IP $RemoteHost -Port 5985 -TimeoutMs 1000) { $winrmReady = $true; break }
        Write-Host "." -NoNewline
        Start-Sleep -Seconds 1
    }
    Write-Host ""
    if (-not $winrmReady) { Write-Log "WinRM no disponible para apagar." -Level WARN; return }

    Write-Log "Enviando apagado via WinRM..."
    try {
        Invoke-Command -ComputerName $RemoteHost -Credential $RemoteCred -ScriptBlock { Stop-Computer -Force } -ErrorAction Stop
        Write-Log "Comando de apagado enviado." -Level OK
    }
    catch { Write-Log "Fallo el apagado: $_" -Level WARN }
}

# --- INICIO ------------------------------------------------------------------

if (-not (Test-Path $LogDir)) { New-Item -ItemType Directory -Path $LogDir -Force | Out-Null }
Write-Host "`n==========================================`n  SISTEMA DE BACKUP - FASE 7`n==========================================`n" -ForegroundColor DarkCyan
Write-Log "========== INICIO DE EJECUCION =========="
Remove-OldLogs -DaysToKeep 30
Send-Telegram "🚀 *Backup TFG:* Proceso iniciado."

try {
    # --- 1 & 2. PREPARACION --------------------------------------------------
    $restic = Ensure-Restic

    # Configuracion de WinRM (cliente) para el apagado remoto. Solo se necesita
    # UNA VEZ y requiere admin. Si ya esta configurada, se omite (NO requiere admin).
    try {
        $trusted = (Get-Item WSMan:\localhost\Client\TrustedHosts -ErrorAction SilentlyContinue).Value
        if ($trusted -notlike "*$RemoteHost*") {
            $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
            if ($isAdmin) {
                Write-Log "Configurando WinRM/TrustedHosts (primera vez, requiere admin)..."
                Enable-PSRemoting -Force -SkipNetworkProfileCheck -ErrorAction SilentlyContinue | Out-Null
                $newTrusted = if ($trusted) { "$trusted,$RemoteHost" } else { $RemoteHost }
                Set-Item WSMan:\localhost\Client\TrustedHosts -Value $newTrusted -Force
                Write-Log "WinRM/TrustedHosts configurado." -Level OK
            } else {
                Write-Log "WinRM no configurado y sin admin. Ejecuta UNA VEZ como administrador: Set-Item WSMan:\localhost\Client\TrustedHosts -Value '$RemoteHost' -Force. El apagado remoto podria fallar en esta ejecucion." -Level WARN
            }
        }
    } catch {
        Write-Log "No se pudo comprobar/configurar WinRM (continuo igualmente): $_" -Level WARN
    }

    # --- 3. WAKE-ON-LAN ------------------------------------------------------
    if (-not (Test-Connection -ComputerName $RemoteHost -Count 1 -Quiet)) {
        Invoke-WakeOnLan
        Wait-ForHost
    } else { Write-Log "Ordenador2 ya esta encendida." -Level OK }

    # --- 4. CONECTAR SMB -----------------------------------------------------
    Connect-RemoteShare

    # --- 5. REPOSITORIO ------------------------------------------------------
    if (-not (Test-Path (Join-Path $RepoPath "config"))) {
        Write-Log "Inicializando repositorio..."
        & $restic -r $RepoPath init
    }

    # --- 6. BACKUP (con monitor de progreso) ---------------------------------
    Write-Log "Iniciando copia de seguridad..."
    & $restic -r $RepoPath unlock 2>&1 | Out-Null

    # Tamano y numero de ficheros del origen (asi el monitor calcula el avance
    # sin depender de parsear la salida del escaneo de restic).
    $srcInfo    = Get-ChildItem $SourcePath -Recurse -File -ErrorAction SilentlyContinue | Measure-Object -Property Length -Sum
    $srcFiles   = [int]$srcInfo.Count
    $srcGB      = if ($srcInfo.Sum) { [math]::Round($srcInfo.Sum / 1GB, 2) } else { 0 }
    $isHeavy    = ($srcGB -gt $MonitorThresholdGB)
    $srcSizeStr = "$srcGB GiB"
    if ($isHeavy) { Write-Log "Copia pesada detectada ($srcSizeStr, $srcFiles ficheros): monitor de progreso activo." }

    if ($isHeavy) { Send-Telegram "💾 *Copia pesada en curso*`n📦 Origen: $srcSizeStr ($srcFiles ficheros)`n⏳ Se enviaran avances de progreso..." }

    # El propio bucle del backup cuenta los ficheros procesados (--verbose=2 imprime
    # una linea new/modified/unchanged por archivo) y envia un aviso cada 10%. Al ir
    # en linea, el unico proceso que escribe en el log es este, lo que evita el
    # bloqueo de E/S que provocaba un job lector en paralelo.
    $processed  = 0
    $lastDecile = 0
    & $restic -r $RepoPath backup $SourcePath --verbose=2 2>&1 | ForEach-Object {
        Add-Content -Path $LogFile -Value $_
        Write-Host $_
        if ($isHeavy -and $srcFiles -gt 0 -and $_ -match "^\s*(new|modified|unchanged)\s") {
            $processed++
            $decile = [math]::Floor(($processed / $srcFiles) * 10)
            if ($decile -gt $lastDecile -and $decile -ge 1 -and $decile -le 9) {
                $lastDecile = $decile
                Send-Telegram "💾 *Progreso de la copia*`n📊 ~$($decile * 10)% ($processed / $srcFiles ficheros)"
            }
        }
    }
    $backupExit = $LASTEXITCODE
    if ($backupExit -ne 0) { throw "Restic devolvio error $backupExit" }
    Write-Log "Copia completada." -Level OK

    # --- 7. RETENCION Y LIMPIEZA (prune) -------------------------------------
    Write-Log "Aplicando politica de retencion y limpieza de datos (prune)..."
    & $restic -r $RepoPath forget --keep-daily 7 --keep-weekly 4 --prune 2>&1 | ForEach-Object { Add-Content -Path $LogFile -Value $_; Write-Host $_ }
    if ($LASTEXITCODE -ne 0) { throw "restic forget/prune fallo" }

    # --- 8. SNAPSHOTS + CHECK ------------------------------------------------
    Write-Log "Consultando snapshots..."
    $snapOut = & $restic -r $RepoPath snapshots 2>&1
    $snapOut | ForEach-Object { Add-Content -Path $LogFile -Value $_; Write-Host $_ }
    if ($LASTEXITCODE -ne 0) { throw "restic snapshots fallo" }
    $snapCount = (& $restic -r $RepoPath snapshots --json 2>$null | ConvertFrom-Json).Count
    Write-Log "Snapshots listados correctamente. Total: $snapCount" -Level OK

    Write-Log "Verificando integridad del repositorio..."
    & $restic -r $RepoPath check 2>&1 | ForEach-Object { Add-Content -Path $LogFile -Value $_ -Encoding UTF8; Write-Host $_ }
    if ($LASTEXITCODE -ne 0) { throw "restic check fallo" }
    Write-Log "Integridad verificada sin errores." -Level OK

    # --- EXITO ---------------------------------------------------------------
    Send-Telegram "✅ *Backup TFG:* Completado con exito.`n📦 *Instantaneas en repositorio:* $snapCount`n🔒 *Integridad:* verificada sin errores."
}
catch {
    $errMsg = $_.Exception.Message
    Write-Log "FALLO: $errMsg" -Level ERROR
    Send-Telegram "⚠️ *ALERTA TFG:* El backup ha fallado.`n*Motivo:* $errMsg"
    Disconnect-RemoteShare
    Write-Log "========== EJECUCION FINALIZADA CON ERROR ==========" -Level ERROR
    exit 1
}

# --- 9. CIERRE (apagado remoto) ----------------------------------------------
Invoke-RemoteShutdown

# Se desmonta la red MIENTRAS el PC se esta apagando para evitar el bloqueo TCP.
Disconnect-RemoteShare

Write-Log "Verificando apagado fisico del equipo..."
$shutdownDeadline = (Get-Date).AddSeconds($ShutdownVerifyWait)
$isOff = $false
while ((Get-Date) -lt $shutdownDeadline) {
    if (-not (Test-Connection -ComputerName $RemoteHost -Count 1 -Quiet)) { $isOff = $true; break }
    Write-Host "." -NoNewline
    Start-Sleep -Seconds 1
}
Write-Host ""
if ($isOff) { Write-Log "Ordenador2 apagada correctamente." -Level OK }
else { Write-Log "Ordenador2 aun responde tras el apagado." -Level WARN }

Write-Log "========== EJECUCION FINALIZADA CON EXITO ==========" -Level OK
Write-Host "`n==========================================`n  BACKUP COMPLETADO`n==========================================`n" -ForegroundColor DarkGreen

<#
.SYNOPSIS
    Sistema de Backup Incremental con Restic - Fase 7 (version final)
    Wake-on-LAN + Backup + Retencion/Prune + Check + Apagado remoto
    + Notificaciones Telegram (inicio / exito / error) + Monitor de progreso
    + Hardening: credenciales fuera del codigo (variable de entorno + DPAPI).
#>

[CmdletBinding()]
param()

# --- CONFIGURACION GENERAL ---------------------------------------------------
$ScriptBase          = "F:\Folder\ProyectoTFG"
$SourcePath          = "F:\Folder\ProyectoTFG\ArchivosBackup"
$LogDir              = Join-Path $ScriptBase "Logs"
$LogFile             = Join-Path $LogDir ("backup_" + (Get-Date -Format "yyyyMMdd") + ".log")
# La contrasena del repositorio Restic se lee de la variable de entorno de maquina
# RESTIC_PASSWORD, definida una sola vez (no se almacena en el codigo):
#   [Environment]::SetEnvironmentVariable("RESTIC_PASSWORD","<contrasena>","Machine")
# Restic la toma automaticamente del entorno.

# --- CONFIGURACION TELEGRAM (Fase 6) -----------------------------------------
# Bot dedicado al TFG (solo para pruebas / testing).
$TelegramToken      = "TU_BOT_TOKEN_AQUI"
$TelegramChatID     = "TU_CHAT_ID_AQUI"
# Umbral (GB) a partir del cual una copia se considera "pesada" y se notifica
# el progreso. En produccion se usaria un valor alto (p.ej. 50). Para las
# pruebas del TFG se baja a 1 GB para poder verificar el monitor con un fichero grande.
$MonitorThresholdGB = 1

# --- CONFIGURACION RED REMOTA ------------------------------------------------
$RemoteHost  = "IP_SERVIDOR"
$RemoteShare = "Backups_TFG"
# Credenciales de acceso a Ordenador2 (SMB / WinRM). Se leen de un fichero cifrado
# con DPAPI, ligado al usuario y a la maquina. Se genera UNA sola vez con:
#   Get-Credential | Export-Clixml $CredFile
$CredFile    = "C:\Users\user1\cred_ordenador2.xml"
$RemoteCred  = Import-Clixml $CredFile
$RemoteUser  = $RemoteCred.UserName
$UncBase     = "\\$RemoteHost\$RemoteShare"
$RepoPath    = "$UncBase\Repositorio_TFG"

# --- CONFIGURACION WOL / APAGADO REMOTO --------------------------------------
$GatewayIP          = "IP_NODO"
$GatewaySSHUser     = "root"
$RemoteMAC          = "XX:XX:XX:XX:XX:XX"
$WolInterface       = "nic0"
$WolRafagas         = 3
$WolWaitMax         = 300
$WinRMWaitMax       = 120
$ShutdownVerifyWait = 45

# --- FUNCIONES GENERALES -----------------------------------------------------

function Send-Telegram {
    param([string]$Message)
    $URL  = "https://api.telegram.org/bot$TelegramToken/sendMessage"
    $Body = @{ chat_id = $TelegramChatID; text = $Message; parse_mode = "Markdown" }
    try { Invoke-RestMethod -Uri $URL -Method Post -Body $Body -ErrorAction Stop | Out-Null } catch { }
}

function Write-Log {
    param(
        [string]$Message,
        [ValidateSet("INFO","OK","WARN","ERROR")]
        [string]$Level = "INFO"
    )
    $timestamp = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
    $entry = "[$timestamp][$Level] $Message"
    Add-Content -Path $LogFile -Value $entry -Encoding UTF8
    switch ($Level) {
        "OK"    { Write-Host $entry -ForegroundColor Green }
        "WARN"  { Write-Host $entry -ForegroundColor Yellow }
        "ERROR" { Write-Host $entry -ForegroundColor Red }
        default { Write-Host $entry -ForegroundColor Cyan }
    }
}

function Remove-OldLogs {
    param([int]$DaysToKeep = 30)
    if (-not (Test-Path $LogDir)) { return }
    Get-ChildItem -Path $LogDir -Filter "backup_*.log" |
        Where-Object { $_.LastWriteTime -lt (Get-Date).AddDays(-$DaysToKeep) } |
        ForEach-Object { Remove-Item $_.FullName -Force }
}

function Ensure-Restic {
    $localPath = Join-Path $ScriptBase "Restic\restic.exe"
    if (Test-Path $localPath) { return $localPath }
    $inPath = Get-Command restic.exe -ErrorAction SilentlyContinue
    if ($inPath) { return $inPath.Source }
    throw "No se encontro Restic."
}

function Test-PortFast {
    param([string]$IP, [int]$Port, [int]$TimeoutMs = 1000)
    $tcp = New-Object System.Net.Sockets.TcpClient
    try {
        $async = $tcp.BeginConnect($IP, $Port, $null, $null)
        $success = $async.AsyncWaitHandle.WaitOne($TimeoutMs, $false)
        if ($success) { $tcp.EndConnect($async) }
        return $success
    } catch { return $false } finally { $tcp.Close() }
}

# --- FUNCIONES SMB -----------------------------------------------------------

function Connect-RemoteShare {
    Write-Log "Verificando conectividad SMB con $RemoteHost..."
    if (-not (Test-Connection -ComputerName $RemoteHost -Count 1 -Quiet)) { throw "El host $RemoteHost no responde." }

    $existing = Get-SmbMapping -RemotePath $UncBase -ErrorAction SilentlyContinue
    if ($existing) { Remove-SmbMapping -RemotePath $UncBase -Force -ErrorAction SilentlyContinue }

    New-SmbMapping -RemotePath $UncBase -Username "$RemoteHost\$RemoteUser" -Password $RemoteCred.GetNetworkCredential().Password -Persistent $false -ErrorAction Stop | Out-Null
    Write-Log "Recurso SMB montado correctamente." -Level OK
}

function Disconnect-RemoteShare {
    $existing = Get-SmbMapping -RemotePath $UncBase -ErrorAction SilentlyContinue
    if ($existing) {
        Remove-SmbMapping -RemotePath $UncBase -Force -ErrorAction SilentlyContinue
        Write-Log "Recurso SMB desmontado: $UncBase" -Level OK
    }
}

# --- FUNCIONES WOL / APAGADO REMOTO ------------------------------------------

function Invoke-WakeOnLan {
    Write-Log "Enviando magic packet WoL via SSH -> Ordenador3 -> Ordenador2..."
    $sentOk = $false
    for ($i = 1; $i -le $WolRafagas; $i++) {
        $result = ssh -o BatchMode=yes -o StrictHostKeyChecking=no -o ConnectTimeout=5 "${GatewaySSHUser}@${GatewayIP}" "etherwake -i $WolInterface $RemoteMAC" 2>&1
        if ($LASTEXITCODE -eq 0) { $sentOk = $true; break }
        if ($i -lt $WolRafagas) { Start-Sleep -Seconds 1 }
    }
    if (-not $sentOk) { throw "El comando SSH WoL fallo." }
    Write-Log "Magic packet enviado correctamente." -Level OK
}

function Wait-ForHost {
    Write-Log "Esperando respuesta ICMP de Ordenador2..."
    $deadline = (Get-Date).AddSeconds($WolWaitMax)
    $online   = $false
    while ((Get-Date) -lt $deadline) {
        if (Test-Connection -ComputerName $RemoteHost -Count 1 -Quiet) {
            Write-Host " [ONLINE]" -ForegroundColor Green
            $online = $true
            break
        }
        Write-Host "." -NoNewline
        Start-Sleep -Seconds 1
    }
    Write-Host ""
    if (-not $online) { throw "Ordenador2 no respondio a tiempo." }
    Write-Log "Ordenador2 responde a ICMP." -Level OK
}

function Invoke-RemoteShutdown {
    Write-Log "Esperando WinRM (5985) para el apagado..."
    $winrmDeadline = (Get-Date).AddSeconds($WinRMWaitMax)
    $winrmReady    = $false
    while ((Get-Date) -lt $winrmDeadline) {
        if (Test-PortFast -IP $RemoteHost -Port 5985 -TimeoutMs 1000) { $winrmReady = $true; break }
        Write-Host "." -NoNewline
        Start-Sleep -Seconds 1
    }
    Write-Host ""
    if (-not $winrmReady) { Write-Log "WinRM no disponible para apagar." -Level WARN; return }

    Write-Log "Enviando apagado via WinRM..."
    try {
        Invoke-Command -ComputerName $RemoteHost -Credential $RemoteCred -ScriptBlock { Stop-Computer -Force } -ErrorAction Stop
        Write-Log "Comando de apagado enviado." -Level OK
    }
    catch { Write-Log "Fallo el apagado: $_" -Level WARN }
}

# --- INICIO ------------------------------------------------------------------

if (-not (Test-Path $LogDir)) { New-Item -ItemType Directory -Path $LogDir -Force | Out-Null }
Write-Host "`n==========================================`n  SISTEMA DE BACKUP - FASE 7`n==========================================`n" -ForegroundColor DarkCyan
Write-Log "========== INICIO DE EJECUCION =========="
Remove-OldLogs -DaysToKeep 30
Send-Telegram "🚀 *Backup TFG:* Proceso iniciado."

try {
    # --- 1 & 2. PREPARACION --------------------------------------------------
    $restic = Ensure-Restic

    # Configuracion de WinRM (cliente) para el apagado remoto. Solo se necesita
    # UNA VEZ y requiere admin. Si ya esta configurada, se omite (NO requiere admin).
    try {
        $trusted = (Get-Item WSMan:\localhost\Client\TrustedHosts -ErrorAction SilentlyContinue).Value
        if ($trusted -notlike "*$RemoteHost*") {
            $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
            if ($isAdmin) {
                Write-Log "Configurando WinRM/TrustedHosts (primera vez, requiere admin)..."
                Enable-PSRemoting -Force -SkipNetworkProfileCheck -ErrorAction SilentlyContinue | Out-Null
                $newTrusted = if ($trusted) { "$trusted,$RemoteHost" } else { $RemoteHost }
                Set-Item WSMan:\localhost\Client\TrustedHosts -Value $newTrusted -Force
                Write-Log "WinRM/TrustedHosts configurado." -Level OK
            } else {
                Write-Log "WinRM no configurado y sin admin. Ejecuta UNA VEZ como administrador: Set-Item WSMan:\localhost\Client\TrustedHosts -Value '$RemoteHost' -Force. El apagado remoto podria fallar en esta ejecucion." -Level WARN
            }
        }
    } catch {
        Write-Log "No se pudo comprobar/configurar WinRM (continuo igualmente): $_" -Level WARN
    }

    # --- 3. WAKE-ON-LAN ------------------------------------------------------
    if (-not (Test-Connection -ComputerName $RemoteHost -Count 1 -Quiet)) {
        Invoke-WakeOnLan
        Wait-ForHost
    } else { Write-Log "Ordenador2 ya esta encendida." -Level OK }

    # --- 4. CONECTAR SMB -----------------------------------------------------
    Connect-RemoteShare

    # --- 5. REPOSITORIO ------------------------------------------------------
    if (-not (Test-Path (Join-Path $RepoPath "config"))) {
        Write-Log "Inicializando repositorio..."
        & $restic -r $RepoPath init
    }

    # --- 6. BACKUP (con monitor de progreso) ---------------------------------
    Write-Log "Iniciando copia de seguridad..."
    & $restic -r $RepoPath unlock 2>&1 | Out-Null

    # Tamano y numero de ficheros del origen (asi el monitor calcula el avance
    # sin depender de parsear la salida del escaneo de restic).
    $srcInfo    = Get-ChildItem $SourcePath -Recurse -File -ErrorAction SilentlyContinue | Measure-Object -Property Length -Sum
    $srcFiles   = [int]$srcInfo.Count
    $srcGB      = if ($srcInfo.Sum) { [math]::Round($srcInfo.Sum / 1GB, 2) } else { 0 }
    $isHeavy    = ($srcGB -gt $MonitorThresholdGB)
    $srcSizeStr = "$srcGB GiB"
    if ($isHeavy) { Write-Log "Copia pesada detectada ($srcSizeStr, $srcFiles ficheros): monitor de progreso activo." }

    if ($isHeavy) { Send-Telegram "💾 *Copia pesada en curso*`n📦 Origen: $srcSizeStr ($srcFiles ficheros)`n⏳ Se enviaran avances de progreso..." }

    # El propio bucle del backup cuenta los ficheros procesados (--verbose=2 imprime
    # una linea new/modified/unchanged por archivo) y envia un aviso cada 10%. Al ir
    # en linea, el unico proceso que escribe en el log es este, lo que evita el
    # bloqueo de E/S que provocaba un job lector en paralelo.
    $processed  = 0
    $lastDecile = 0
    & $restic -r $RepoPath backup $SourcePath --verbose=2 2>&1 | ForEach-Object {
        Add-Content -Path $LogFile -Value $_
        Write-Host $_
        if ($isHeavy -and $srcFiles -gt 0 -and $_ -match "^\s*(new|modified|unchanged)\s") {
            $processed++
            $decile = [math]::Floor(($processed / $srcFiles) * 10)
            if ($decile -gt $lastDecile -and $decile -ge 1 -and $decile -le 9) {
                $lastDecile = $decile
                Send-Telegram "💾 *Progreso de la copia*`n📊 ~$($decile * 10)% ($processed / $srcFiles ficheros)"
            }
        }
    }
    $backupExit = $LASTEXITCODE
    if ($backupExit -ne 0) { throw "Restic devolvio error $backupExit" }
    Write-Log "Copia completada." -Level OK

    # --- 7. RETENCION Y LIMPIEZA (prune) -------------------------------------
    Write-Log "Aplicando politica de retencion y limpieza de datos (prune)..."
    & $restic -r $RepoPath forget --keep-daily 7 --keep-weekly 4 --prune 2>&1 | ForEach-Object { Add-Content -Path $LogFile -Value $_; Write-Host $_ }
    if ($LASTEXITCODE -ne 0) { throw "restic forget/prune fallo" }

    # --- 8. SNAPSHOTS + CHECK ------------------------------------------------
    Write-Log "Consultando snapshots..."
    $snapOut = & $restic -r $RepoPath snapshots 2>&1
    $snapOut | ForEach-Object { Add-Content -Path $LogFile -Value $_; Write-Host $_ }
    if ($LASTEXITCODE -ne 0) { throw "restic snapshots fallo" }
    $snapCount = (& $restic -r $RepoPath snapshots --json 2>$null | ConvertFrom-Json).Count
    Write-Log "Snapshots listados correctamente. Total: $snapCount" -Level OK

    Write-Log "Verificando integridad del repositorio..."
    & $restic -r $RepoPath check 2>&1 | ForEach-Object { Add-Content -Path $LogFile -Value $_ -Encoding UTF8; Write-Host $_ }
    if ($LASTEXITCODE -ne 0) { throw "restic check fallo" }
    Write-Log "Integridad verificada sin errores." -Level OK

    # --- EXITO ---------------------------------------------------------------
    Send-Telegram "✅ *Backup TFG:* Completado con exito.`n📦 *Instantaneas en repositorio:* $snapCount`n🔒 *Integridad:* verificada sin errores."
}
catch {
    $errMsg = $_.Exception.Message
    Write-Log "FALLO: $errMsg" -Level ERROR
    Send-Telegram "⚠️ *ALERTA TFG:* El backup ha fallado.`n*Motivo:* $errMsg"
    Disconnect-RemoteShare
    Write-Log "========== EJECUCION FINALIZADA CON ERROR ==========" -Level ERROR
    exit 1
}

# --- 9. CIERRE (apagado remoto) ----------------------------------------------
Invoke-RemoteShutdown

# Se desmonta la red MIENTRAS el PC se esta apagando para evitar el bloqueo TCP.
Disconnect-RemoteShare

Write-Log "Verificando apagado fisico del equipo..."
$shutdownDeadline = (Get-Date).AddSeconds($ShutdownVerifyWait)
$isOff = $false
while ((Get-Date) -lt $shutdownDeadline) {
    if (-not (Test-Connection -ComputerName $RemoteHost -Count 1 -Quiet)) { $isOff = $true; break }
    Write-Host "." -NoNewline
    Start-Sleep -Seconds 1
}
Write-Host ""
if ($isOff) { Write-Log "Ordenador2 apagada correctamente." -Level OK }
else { Write-Log "Ordenador2 aun responde tras el apagado." -Level WARN }

Write-Log "========== EJECUCION FINALIZADA CON EXITO ==========" -Level OK
Write-Host "`n==========================================`n  BACKUP COMPLETADO`n==========================================`n" -ForegroundColor DarkGreen
