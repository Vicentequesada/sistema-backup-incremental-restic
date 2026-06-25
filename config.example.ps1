# ======================================================================
# config.example.ps1  -  Plantilla de configuracion
# Copiar este bloque al principio de Backup_Restic.ps1 y rellenar los
# valores reales. Los placeholders (IP_SERVIDOR, TU_BOT_TOKEN_AQUI,
# XX:XX:..., etc.) deben sustituirse por los del entorno.
# La contrasena del repositorio NO va aqui: se define como variable de
# entorno de maquina RESTIC_PASSWORD (ver README).
# ======================================================================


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
