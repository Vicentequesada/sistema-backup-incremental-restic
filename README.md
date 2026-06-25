# Sistema de copias de seguridad incremental, distribuido y automatizado

Trabajo de Fin de Grado — Grado en Ingeniería Informática (UAX).

Sistema resiliente y automatizado de copias de seguridad **incrementales y cifradas** en un entorno **distribuido**, construido con **software libre** y hardware modesto. Orquestado con PowerShell sobre [Restic](https://restic.net) y una red privada [Tailscale](https://tailscale.com) (WireGuard).

> El código publicado usa **valores de ejemplo** (placeholders como `IP_SERVIDOR`, `TU_BOT_TOKEN_AQUI`, `XX:XX:XX:XX:XX:XX`, rutas, etc.). Está pensado para un entorno concreto y **no funciona "tal cual"**: debe adaptarse a la red, las rutas y las credenciales del entorno (ver _Configuración_).

## Qué hace

- Copia de seguridad **incremental** con deduplicación y **cifrado AES-256** (Restic).
- **Red privada cifrada de extremo a extremo** entre dos ubicaciones sin red local común, mediante Tailscale (WireGuard) y un **enrutador de subred** en un nodo intermediario.
- **Eficiencia energética**: enciende el servidor de copias por **Wake-on-LAN** y lo apaga por **WinRM**, de modo que solo consume energía durante la copia.
- **Validación de integridad** en cada ejecución y **política de retención** automática (`forget --prune`).
- **Notificaciones por Telegram** (inicio, éxito, error) y monitor de progreso para copias grandes.
- **Credenciales fuera del código**: contraseña del repositorio en variable de entorno y credenciales remotas en un fichero cifrado con DPAPI.
- **Resiliencia**: control de errores con reintentos, registro de eventos y códigos de salida; el repositorio nunca queda en estado inconsistente.

## Arquitectura

| Equipo | Papel |
|--------|-------|
| **Ordenador1** | Equipo de origen. Lanza la copia de forma desatendida. |
| **Ordenador2** | Servidor de copias (repositorio Restic). Permanece **apagado** salvo durante la copia. |
| **Ordenador3** | Nodo intermediario **siempre encendido** y de bajo consumo. Hace de **enrutador de subred** (subnet router de Tailscale) y de **relé de Wake-on-LAN**, ya que el paquete de encendido no puede cruzar la VPN. |

## Requisitos

- Windows 10/11 con **PowerShell 5.1+**.
- **Restic** (el programa lo descarga e instala automáticamente si no lo encuentra).
- **Tailscale** instalado en Ordenador1 y en Ordenador3 (este último configurado como subnet router).
- **WinRM** habilitado para el apagado remoto.
- Acceso **SSH sin contraseña** desde Ordenador1 a Ordenador3 (para lanzar el `etherwake`).

## Configuración

1. Editar el bloque de configuración al principio de `Backup_Restic.ps1` (o tomar `config.example.ps1` como guía) y sustituir los placeholders por los valores reales del entorno: IP del servidor, IP del nodo, MAC, rutas, token y chat ID de Telegram, etc.

2. Definir la **contraseña del repositorio** como variable de entorno de máquina (no se guarda en el código):

   ```powershell
   [Environment]::SetEnvironmentVariable("RESTIC_PASSWORD", "<contrasena>", "Machine")
   ```

3. Exportar las **credenciales de acceso al servidor** (SMB / WinRM) a un fichero cifrado con DPAPI (ligado al usuario y a la máquina):

   ```powershell
   Get-Credential | Export-Clixml "C:\Users\<usuario>\cred_ordenador2.xml"
   ```

## Registrar la ejecución diaria (tarea programada)

Para que la copia se ejecute de forma desatendida cada noche, registrar una tarea en el **Programador de tareas de Windows**. Ejemplo (PowerShell **como administrador**), que la lanza todos los días a las 5:00 con privilegios elevados:

```powershell
$action    = New-ScheduledTaskAction -Execute "powershell.exe" `
             -Argument '-NoProfile -ExecutionPolicy Bypass -File "C:\ruta\a\Backup_Restic.ps1"'
$trigger   = New-ScheduledTaskTrigger -Daily -At 5:00AM
$principal = New-ScheduledTaskPrincipal -UserId "SYSTEM" -RunLevel Highest
$settings  = New-ScheduledTaskSettingsSet -StartWhenAvailable -DontStopOnIdleEnd

Register-ScheduledTask -TaskName "BackupRestic" `
    -Action $action -Trigger $trigger -Principal $principal -Settings $settings
```

La ruta del `-File` y la hora del `-At` deben ajustarse según el caso. El código de salida del script (0 = correcto, 1 = error) permite que el Programador de tareas detecte si la copia falló.

## Uso manual

```powershell
powershell -ExecutionPolicy Bypass -File .\Backup_Restic.ps1
```

## Autor

Vicente Quesada Camón — Trabajo de Fin de Grado, Grado en Ingeniería Informática, UAX.
