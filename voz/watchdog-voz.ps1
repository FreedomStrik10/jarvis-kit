<#
  watchdog-voz.ps1 - WATCHDOG DEL JARVIS DE VOZ
  ---------------------------------------------------------------------------
  Comprueba que el cerebro de voz (jarvis_voz.py) esta vivo y escribiendo en
  su log. Si no lo esta, lo relanza por la tarea programada JarvisVoz (el
  mismo camino que el arranque en el inicio de sesion).

  Senales de vida:
    1) hay un proceso python.exe cuya linea de comandos contiene "jarvis_voz"
    2) voz/jarvis-voz.log se escribe (el cerebro anota "escuchando..." cada
       ~15 s). Un log parado = bloqueado, aunque el PID exista: el dia
       20-11 un cerebro quedo congelado en la lectura de audio (CPU 0,
       proceso vivo) y solo esto lo delato.

  SONDEO DE DOS MUESTRAS: si el log esta viejo, se esperan 40 s y se vuelve a
  mirar antes de matar nada. Asi un PC que acaba de despertar de suspension
  (el log "viejo" solo por estar dormido) no provoca un relanzado en falso.

  POLITICA DE RELANZADO: antes de arrancar uno nuevo se corta la tarea y se
  matan los procesos python huermanos (Stop-ScheduledTask NO los mata: el dia
  20-11 quedaron dos cerebros viviendo a la vez). Todo queda anotado en
  voz/watchdog-voz.log.

  Tarea: JarvisVozWatchdog (cada 5 min + al iniciar sesion; fix 2026-11-27,
  antes 15 min). Limite natural de relanzados: 4/hora.

  Uso manual:
    powershell -NoProfile -ExecutionPolicy Bypass -File voz\watchdog-voz.ps1
#>
$ErrorActionPreference = "Continue"

$raiz    = Split-Path -Parent $MyInvocation.MyCommand.Definition
$logVoz  = Join-Path $raiz "jarvis-voz.log"
$logWd   = Join-Path $raiz "watchdog-voz.log"
$tarea   = "JarvisVoz"
$umbralS = 5    # minutos sin escribir en su log = sospechoso de colgado
$sondeoS = 40   # segundos de espera entre la 1a y la 2a muestra

function Registrar([string]$msg) {
  $linea = "[{0}] {1}" -f (Get-Date).ToString("yyyy-MM-dd HH:mm:ss"), $msg
  [IO.File]::AppendAllText($logWd, $linea + "`r`n", (New-Object System.Text.UTF8Encoding($false)))
}

function Get-ProcesoVoz {
  Get-CimInstance Win32_Process -Filter "Name='python.exe'" |
    Where-Object { $_.CommandLine -match "jarvis_voz" }
}

function Get-UltimaEscritura {
  if (Test-Path -LiteralPath $logVoz) { (Get-Item -LiteralPath $logVoz).LastWriteTime } else { $null }
}

# --- 0. Forense: codigo de salida de la tarea ------------------------------
# Muertes historicas con 0xC000013A (cierre de consola) sin rastro: ahora
# cada turno anota el LastTaskResult para tener HORA EXACTA y CODIGO de la
# proxima muerte. Solo se registra si el codigo CAMBIA (evita ruido diario).
$codFile = Join-Path $raiz "watchdog-voz.codigo"
$info0 = Get-ScheduledTaskInfo -TaskName $tarea -ErrorAction SilentlyContinue
if ($info0) {
  $codigo = $info0.LastTaskResult
  $codAnterior = $null
  if (Test-Path -LiteralPath $codFile) { $codAnterior = [int](Get-Content -LiteralPath $codFile -Raw).Trim() }
  $conocidoBueno = ($codigo -eq 0 -or $codigo -eq 267008 -or $codigo -eq 267009)
  if ($codigo -ne $codAnterior) {
    if (-not $conocidoBueno) {
      $hex = "0x{0:X8}" -f $codigo
      Registrar ("ULTIMO RESULTADO de ${tarea}: " + $hex + " (" + $codigo + ") " +
                 "ultimo arranque " + $info0.LastRunTime.ToString("yyyy-MM-dd HH:mm:ss"))
    }
    [IO.File]::WriteAllText($codFile, [string]$codigo, (New-Object System.Text.UTF8Encoding($false)))
  }
}

# --- 0b. Volcado forense al detectar una muerte ----------------------------
# Si al cerebro lo matan, antes de relanzarlo se vuelcan los eventos de
# sesion/Conexion RDP de los ultimos 30 min: es lo que falta hoy para
# identificar al asesino (la correlacion RDP->muerte es sospechosa).
function Dump-Forense {
  $l = @("== FORENSE " + (Get-Date -Format "yyyy-MM-dd HH:mm:ss") + " ==")
  try {
    $ses = (query session 2>&1 | Out-String) -replace "`r`n", " | "
    $l += "sessions: " + $ses.Trim()
  } catch { }
  foreach ($nombre in @(
      "Microsoft-Windows-TerminalServices-LocalSessionManager/Operational",
      "Microsoft-Windows-TerminalServices-RemoteConnectionManager/Operational")) {
    try {
      $ev = Get-WinEvent -LogName $nombre -MaxEvents 40 -ErrorAction Stop |
            Where-Object { $_.TimeCreated -gt (Get-Date).AddMinutes(-30) } |
            Sort-Object TimeCreated
      foreach ($e in $ev) {
        $msg = ($e.Message -replace "\s+", " ")
        if ($msg.Length -gt 110) { $msg = $msg.Substring(0, 110) }
        $l += ("  " + $e.TimeCreated.ToString("HH:mm:ss") + " [" +
               ($nombre.Split("/")[-1]) + " id=" + $e.Id + "] " + $msg)
      }
    } catch { $l += "  (sin eventos: $nombre)" }
  }
  Registrar ($l -join "`n")
}

# --- 1. Estado ------------------------------------------------------------
$proc = Get-ProcesoVoz
if (-not $proc) {
  $razon = "CAIDO: no hay proceso jarvis_voz"
} else {
  $pidVoz = $proc[0].ProcessId
  # Edad del proceso: por Get-Process (CreationDate de CIM ya es DateTime y el
  # convertidor DMTF revienta). Si no se puede medir, $minProc queda en 999
  # y se confia en la comprobacion del log (el senal de vida real).
  $minProc = 999
  try {
    $pr = Get-Process -Id $pidVoz -ErrorAction Stop
    if ($pr.StartTime) { $minProc = ((Get-Date) - $pr.StartTime).TotalMinutes }
  } catch { }
  if ($minProc -lt $umbralS) { exit 0 }   # recien arrancado: aun sin log

  $ultima1 = Get-UltimaEscritura
  if ($ultima1 -and ((Get-Date) - $ultima1).TotalMinutes -lt $umbralS) { exit 0 }

  # Log viejo (o ausente): SONDEO DE DOS MUESTRAS. No se declara muerto a
  # nadie con una sola lectura: puede ser un despues de suspender.
  Start-Sleep -Seconds $sondeoS
  $proc2 = Get-ProcesoVoz
  if (-not $proc2) {
    $razon = "CAIDO: el proceso desaparecio durante el sondeo"
  } else {
    $ultima2 = Get-UltimaEscritura
    if ($ultima1 -and $ultima2 -and $ultima2 -gt $ultima1) { exit 0 }  # escribio: vivo
    if ($ultima2 -and ((Get-Date) - $ultima2).TotalMinutes -lt $umbralS) { exit 0 }
    $desde = if ($ultima2) { $ultima2.ToString("HH:mm:ss") } else { "sin log" }
    $razon = "COLGADO: pid=$($proc2[0].ProcessId) vivo pero sin escribir desde $desde"
  }
}

if (-not $razon) { exit 0 }

# Se detecto una muerte: volcar el contexto de sesion ANTES de relanzar.
Dump-Forense

# --- 2. Preparar el relanzado --------------------------------------------
$t = Get-ScheduledTask -TaskName $tarea -ErrorAction SilentlyContinue
if (-not $t) {
  Registrar "$razon -> FALLO: no existe la tarea $tarea"
  exit 1
}

$info = Get-ScheduledTaskInfo -TaskName $tarea
$minArranque = ((Get-Date) - $info.LastRunTime).TotalMinutes

if ($t.State -eq "Running") {
  if ($minArranque -lt 4) {
    # La tarea arranco hace instantes: uv/python estan arrancando. Se esperan
    # 75 s y se vuelve a mirar antes de darlo por bueno: el 21-11 mataron al
    # cerebro 30 s despues de arrancar y sin esta espera el watchdog lo daba
    # por sano y se iba a casa.
    Registrar ("$razon -> ESPERO: $tarea arranco hace " +
               [math]::Round($minArranque,1) + " min; espero 75 s a confirmar")
    Start-Sleep -Seconds 75
    if (Get-ProcesoVoz) { exit 0 }   # arranco y sigue vivo: no se toca nada
    # El arranque fue cortado: se cae al relanzado de abajo.
    $razon = "ARRANQUE CORTADO: $tarea arranco pero no hay proceso tras 75 s"
    $t = Get-ScheduledTask -TaskName $tarea
    if ($t.State -eq "Running") {
      Stop-ScheduledTask -TaskName $tarea -ErrorAction SilentlyContinue
      Start-Sleep -Seconds 3
      Registrar "$razon -> tarea detenida para relanzar"
    }
  } else {
    Stop-ScheduledTask -TaskName $tarea -ErrorAction SilentlyContinue
    Start-Sleep -Seconds 3
    Registrar "$razon -> tarea $tarea colgada; detenida"
  }
}

# Huermanos: Stop-ScheduledTask corta el lanzador pero deja los python vivos
# (dia 20-11: quedaron dos cerebros a la vez). Se limpian antes de relanzar.
$huermanos = Get-ProcesoVoz
foreach ($h in $huermanos) {
  Stop-Process -Id $h.ProcessId -Force -ErrorAction SilentlyContinue
  Registrar "eliminado python huerfano pid=$($h.ProcessId)"
}
if ($huermanos) { Start-Sleep -Seconds 2 }

# --- 3. Relanzar ----------------------------------------------------------
$tRelanzo = Get-Date
Start-ScheduledTask -TaskName $tarea
Registrar "$razon -> relanzando $tarea"

$limite = (Get-Date).AddSeconds(120)
$ok = $false
$nuevoPid = $null
while ((Get-Date) -lt $limite) {
  Start-Sleep -Seconds 5
  $p2 = Get-ProcesoVoz
  if ($p2) {
    $nuevoPid = $p2[0].ProcessId
    $u = Get-UltimaEscritura
    # Exigir escritura POSTERIOR al relanzado: un log viejo no vale (asi no
    # se confunde con el cerebro anterior).
    if ($u -and $u -gt $tRelanzo) { $ok = $true; break }
  }
}

if ($ok) {
  Registrar "RELANZADO OK: pid=$nuevoPid, escribiendo tras el relanzado"
} else {
  Registrar "FALLO el relanzado de $tarea en 120 s (revisa voz/jarvis-voz.log)"
  exit 1
}
exit 0
