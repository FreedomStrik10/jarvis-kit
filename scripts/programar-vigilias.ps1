<#
  programar-vigilias.ps1 - M5 (08-12): programa SOLO las tres vigilias de
  un dia de mercado, sin clonar nada a mano. La ejecuta la tarea diaria
  "Jarvis-Vigilias-Diarias" a las 08:00 (y puede lanzarse a mano).

  Para cada fecha (por defecto HOY):
    13:16  vigilar-dia-1316.ps1  (sombra: lock + datos + control)
    16:16  vigilar-dia-1616.ps1  (sesion viva)
    17:15  vigilar-dia-1715.ps1  (cierre + auditor)

  Registra cada una EXACTAMENTE como jarvis.programar: wrapper en
  jarvis-vigilias/<id>.ps1 + tarea Windows JarvisVigilia_<id> (via VBS,
  sin ventana) + entrada en jarvis.vigilias.json. Asi jarvis_vigilias,
  JarvisSalud y el resto del sistema la ven igual que una programada a
  mano.

  Reglas:
    - fin de semana y festivos: nada que programar (exit 0)
    - idempotente: si la fecha ya tiene vigilias, no duplica
    - hora ya pasada: no la programa (evita el relanzamiento a deshoras
      con StartWhenAvailable)
    - PC dormido a las 08:00: la tarea corre al reanudar (StartWhenAvailable)

  Log propio: scripts/programar-vigilias.log
  (solo ASCII en este fichero: regla de la casa para .ps1)
#>
param(
  [string]$Fecha = ""   # ISO yyyy-MM-dd; por defecto hoy (pruebas: -Fecha 2026-12-09)
)

$ErrorActionPreference = "Continue"

$Scripts = Split-Path -Parent $MyInvocation.MyCommand.Definition
$Raiz    = Split-Path -Parent $Scripts
$VigDir  = Join-Path $Raiz "jarvis-vigilias"
$VigFile = Join-Path $Raiz "jarvis.vigilias.json"
$Log     = Join-Path $Scripts "programar-vigilias.log"
$EnvFile = Join-Path $Raiz ".env"
$Trading = "C:\Users\adria\Downloads\Trading With IA\trading"
$WorkDir = $Raiz

function Log([string]$m) {
  $l = "{0} | {1}" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss"), $m
  try { Add-Content -LiteralPath $Log -Value $l -Encoding UTF8 } catch { }
}

if (-not $Fecha) { $Fecha = (Get-Date).ToString("yyyy-MM-dd") }
try { $fechaDt = [datetime]::ParseExact($Fecha, "yyyy-MM-dd", $null) } catch {
  Log "fecha invalida: $Fecha"; exit 1
}

# ---- festivos (mejor no programar: la sesion no tiene que correr) ----
$Festivos = @("2026-12-25", "2027-01-01", "2027-01-06")

$dow = $fechaDt.DayOfWeek
if ($dow -eq [DayOfWeek]::Saturday -or $dow -eq [DayOfWeek]::Sunday) {
  Log "fin de semana ($Fecha); nada que programar"; exit 0
}
if ($Festivos -contains $Fecha) {
  Log "festivo ($Fecha); nada que programar"; exit 0
}

# ---- idempotencia: la fecha ya tiene vigilias ----
$lista = @()
if (Test-Path -LiteralPath $VigFile) {
  try { $lista = @(Get-Content -LiteralPath $VigFile -Raw -Encoding UTF8 | ConvertFrom-Json) } catch {
    Log "AVISO: jarvis.vigilias.json ilegible; se recrea la lista"
  }
  # PS5.1: ConvertFrom-Json devuelve el array JSON como UN solo objeto (Object[]),
  # asi que @(...) queda anidado (Count=1). Sin aplanar, el chequeo de abajo no
  # ve las entradas existentes (duplicados) y ConvertTo-Json serializa el anidado
  # como {"value":[...],"Count":N} (JSON corrupto). Bug visto 2026-12-09 09:33.
  if ($lista.Count -eq 1 -and $lista[0] -is [System.Array]) { $lista = @($lista[0]) }
  # Tolerancia a un JSON ya corrupto por el bug anterior: descartar el objeto
  # envoltorio {"value":[...],"Count":N} y quedarse con sus entradas hijas.
  $lista = @($lista | ForEach-Object {
    if ($_ -and $_.PSObject.Properties['value'] -and $_.PSObject.Properties['Count'] -and -not $_.PSObject.Properties['id']) {
      @($_.value)
    } else { $_ }
  })
}
$yaHay = @($lista | Where-Object { $_.cuando -and $_.cuando.ToString().StartsWith($Fecha) }).Count
if ($yaHay -gt 0) {
  Log "ya hay $yaHay vigilias para $Fecha; nada que hacer"; exit 0
}

if (-not (Test-Path -LiteralPath $VigDir)) {
  New-Item -ItemType Directory -Path $VigDir | Out-Null
}

# ---- lanzador VBS (sin ventana), idem jarvis.programar ----
$vbs = Join-Path $VigDir "lanzar-oculto.vbs"
if (-not (Test-Path -LiteralPath $vbs)) {
  $vbsTxt = @(
    "' lanzar-oculto.vbs - Lanza un script de PowerShell TOTALMENTE oculto (sin ventana).",
    "' Generado por programar-vigilias.ps1 (idem jarvis.programar).",
    "' Run con estilo 0 = ventana oculta; espera (True) y WScript.Quit conserva",
    "' el codigo de salida de la tarea.",
    "Option Explicit",
    "Dim sh, script, cmd, code",
    "If WScript.Arguments.Count < 1 Then WScript.Quit 2",
    "script = WScript.Arguments(0)",
    "Set sh = CreateObject(""WScript.Shell"")",
    "cmd = ""powershell.exe -NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File """" "" & script & """"""",
    "code = sh.Run(cmd, 0, True)",
    "WScript.Quit code",
    ""
  ) -join "`r`n"
  [System.IO.File]::WriteAllText($vbs, $vbsTxt, (New-Object System.Text.UTF8Encoding($false)))
  Log "creado lanzar-oculto.vbs"
}

# ---- helper Telegram (lee .env; identico al del plugin) ----
# OJO: TODAS las lineas van en comillas simples. En comillas dobles
# PowerShell interpolaria $text/$tok/$env... y el wrapper saldria sin
# variables (bug visto en la primera prueba del 08-12).
function Get-TelegramHelper {
  $envQ = $EnvFile -replace "'", "''"
  return @(
    'function Send-Telegram($text) {',
    ('  $envFile = ''' + $envQ + '''' ),
    '  if (-not (Test-Path -LiteralPath $envFile)) { return }',
    '  $tok = $null; $chat = $null',
    '  foreach ($line in [System.IO.File]::ReadAllLines($envFile)) {',
    '    if ($line -match ''^\s*TELEGRAM_BOT_TOKEN\s*=\s*(.*)$'') { $tok = $Matches[1].Trim().Trim([char]34).Trim([char]39) }',
    '    if ($line -match ''^\s*TELEGRAM_CHAT_ID\s*=\s*(.*)$'') { $chat = $Matches[1].Trim().Trim([char]34).Trim([char]39) }',
    '  }',
    '  if (-not $tok -or -not $chat) { return }',
    '  $payload = @{ chat_id = $chat; text = $text } | ConvertTo-Json',
    '  try {',
    '    Invoke-RestMethod -Uri (''https://api.telegram.org/bot'' + $tok + ''/sendMessage'') -Method Post -ContentType ''application/json'' -Body ([System.Text.Encoding]::UTF8.GetBytes($payload)) | Out-Null',
    '  } catch { }',
    '}'
  ) -join "`r`n"
}

# ---- XML de tarea (una vez, StartWhenAvailable) ----
function New-TaskXml([string]$desc, [datetime]$start, [string]$ps1Path, [string]$vbsPath, [string]$wd) {
  $iso = "{0}-{1:D2}-{2:D2}T{3:D2}:{4:D2}:{5:D2}" -f $start.Year, $start.Month, $start.Day, $start.Hour, $start.Minute, $start.Second
  $esc = { param($s) $s -replace '&', '&amp;' -replace '<', '&lt;' -replace '>', '&gt;' -replace '"', '&quot;' }
  $argTxt = '//B "' + $vbsPath + '" "' + $ps1Path + '"'
  return (@(
    '<?xml version="1.0" encoding="UTF-16"?>',
    '<Task version="1.4" xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task">',
    '  <RegistrationInfo>',
    ('    <Description>' + (& $esc $desc) + '</Description>'),
    '  </RegistrationInfo>',
    '  <Triggers>',
    '    <TimeTrigger>',
    ('      <StartBoundary>' + $iso + '</StartBoundary>'),
    '      <Enabled>true</Enabled>',
    '    </TimeTrigger>',
    '  </Triggers>',
    '  <Principals>',
    '    <Principal id="Author">',
    '      <LogonType>InteractiveToken</LogonType>',
    '      <RunLevel>LeastPrivilege</RunLevel>',
    '    </Principal>',
    '  </Principals>',
    '  <Settings>',
    '    <MultipleInstancesPolicy>IgnoreNew</MultipleInstancesPolicy>',
    '    <DisallowStartIfOnBatteries>false</DisallowStartIfOnBatteries>',
    '    <StopIfGoingOnBatteries>false</StopIfGoingOnBatteries>',
    '    <AllowHardTerminate>true</AllowHardTerminate>',
    '    <StartWhenAvailable>true</StartWhenAvailable>',
    '    <RunOnlyIfNetworkAvailable>false</RunOnlyIfNetworkAvailable>',
    '    <IdleSettings>',
    '      <StopOnIdleEnd>false</StopOnIdleEnd>',
    '      <RestartOnIdle>false</RestartOnIdle>',
    '    </IdleSettings>',
    '    <AllowStartOnDemand>true</AllowStartOnDemand>',
    '    <Enabled>true</Enabled>',
    '    <Hidden>false</Hidden>',
    '    <RunOnlyIfIdle>false</RunOnlyIfIdle>',
    '    <WakeToRun>false</WakeToRun>',
    '    <ExecutionTimeLimit>PT72H</ExecutionTimeLimit>',
    '    <Priority>7</Priority>',
    '    <RestartOnFailure><Interval>PT10M</Interval><Count>3</Count></RestartOnFailure>',
    '  </Settings>',
    '  <Actions Context="Author">',
    '    <Exec>',
    '      <Command>wscript.exe</Command>',
    ('      <Arguments>' + (& $esc $argTxt) + '</Arguments>'),
    ('      <WorkingDirectory>' + (& $esc $wd) + '</WorkingDirectory>'),
    '    </Exec>',
    '  </Actions>',
    '</Task>',
    ''
  ) -join "`r`n")
}

# ---- wrapper del tipo "script" (identico al de jarvis.programar) ----
function New-Wrapper([string]$id, [string]$etiqueta, [string]$scriptAbs, [string]$logPath) {
  $telegram = Get-TelegramHelper
  $scriptQ = $scriptAbs -replace "'", "''"
  $logQ = $logPath -replace "'", "''"
  $envQ = $EnvFile -replace "'", "''"
  $lines = @(
    "# Jarvis vigilia (script) - generado por programar-vigilias.ps1. No editar a mano.",
    '# El script debe terminar con "exit 0" (ok) o "exit 1" (fallo).',
    '$ErrorActionPreference = "Continue"',
    ('$log = ''' + $logQ + '''' ),
    'function Log($m) {',
    '  $line = "[" + (Get-Date -Format "yyyy-MM-dd HH:mm:ss") + "] " + $m',
    '  [System.IO.File]::AppendAllText($log, $line + [char]10, (New-Object System.Text.UTF8Encoding($false)))',
    '}',
    $telegram,
    ('Log "=== vigilia ' + $id + ' iniciada (script) ==="'),
    '  $out = ""',
    '  $code = -1',
    '  try {',
    ('    $out = (& ''' + $scriptQ + ''' 2>&1 | Out-String)'),
    '    $code = 0',
    '    if ($LASTEXITCODE) { $code = $LASTEXITCODE }',
    '  } catch {',
    '    $out = $_.Exception.Message',
    '    $code = -1',
    '  }',
    'Log ("exit=" + $code + " :: " + $out.Trim())',
    'if ($code -eq 0) {',
    '  Log "=== SCRIPT OK ==="',
    '} else {',
    '  Log "=== SCRIPT FALLIDO ==="',
    ('  Send-Telegram ("Jarvis: la vigilia ' + $id + ' (' + $etiqueta + ') ha terminado con errores (exit " + $code + "). Revisa jarvis-vigilias/' + $id + '.log")'),
    '}',
    ''
  )
  return ($lines -join "`r`n")
}

# ---- nombre del dia en espanol (etiqueta) ----
$Dias = @{ "Monday"="lunes"; "Tuesday"="martes"; "Wednesday"="miercoles";
           "Thursday"="jueves"; "Friday"="viernes" }
$diaNombre = $Dias[$dow.ToString()]

$plan = @(
  @{ hh = 13; mm = 16; script = "vigilar-dia-1316.ps1" },
  @{ hh = 16; mm = 16; script = "vigilar-dia-1616.ps1" },
  @{ hh = 17; mm = 15; script = "vigilar-dia-1715.ps1" }
)

$creadas = 0
foreach ($p in $plan) {
  $scriptAbs = Join-Path $Trading $p.script
  if (-not (Test-Path -LiteralPath $scriptAbs)) {
    Log "FALLO: no existe $scriptAbs (no se programa $($p.hh):$($p.mm))"
    continue
  }

  $when = Get-Date -Year $fechaDt.Year -Month $fechaDt.Month -Day $fechaDt.Day -Hour $p.hh -Minute $p.mm -Second 0
  if ($when -lt (Get-Date)) {
    Log "las $($p.hh):$($p.mm) de $Fecha ya han pasado; no se programa"
    continue
  }

  $rand = [guid]::NewGuid().ToString("N").Substring(0, 4)
  $id = "vig-$Fecha-$($p.hh.ToString('D2'))-$($p.mm.ToString('D2'))-00-$rand"
  $tarea = "JarvisVigilia_$id"
  $ps1 = Join-Path $VigDir "$id.ps1"
  $lg  = Join-Path $VigDir "$id.log"
  $xmlPath = Join-Path $VigDir "$id.xml"
  $etiqueta = "$diaNombre $($p.hh.ToString('D2')):$($p.mm.ToString('D2'))"

  # wrapper + xml
  try {
    [System.IO.File]::WriteAllText($ps1, (New-Wrapper $id $etiqueta $scriptAbs $lg), (New-Object System.Text.UTF8Encoding($false)))
    $xml = New-TaskXml ("Jarvis: " + $etiqueta) $when $ps1 $vbs $WorkDir
    [System.IO.File]::WriteAllText($xmlPath, $xml, [System.Text.Encoding]::Unicode)
  } catch {
    Log "FALLO al escribir wrapper/xml de $id : $($_.Exception.Message)"
    continue
  }

  $out = & schtasks.exe /create /tn $tarea /xml $xmlPath /f 2>&1 | Out-String
  if ($LASTEXITCODE -ne 0) {
    Log "FALLO schtasks ($id): $($out.Trim())"
    continue
  }

  $entrada = [pscustomobject]@{
    id       = $id
    etiqueta = $etiqueta
    tipo     = "script"
    cuando   = ("{0}-{1:D2}-{2:D2}T{3:D2}:{4:D2}:00" -f $fechaDt.Year, $fechaDt.Month, $fechaDt.Day, $p.hh, $p.mm)
    estado   = "programada"
    tarea    = $tarea
    creada   = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ss.fffZ")
    ps1      = $ps1
    script   = $scriptAbs
  }
  $lista += $entrada
  $creadas++
  Log "programada $id ($etiqueta) -> $tarea"
}

if ($creadas -gt 0) {
  try {
    # SIN BOM: el plugin lee con JSON.parse(readFileSync utf8) y un BOM lo rompe
    # (y su catch en silencio haria perder el historial al reescribir).
    $json = ($lista | ConvertTo-Json -Depth 5)
    [System.IO.File]::WriteAllText($VigFile, $json, (New-Object System.Text.UTF8Encoding($false)))
  } catch {
    Log "FALLO al guardar jarvis.vigilias.json: $($_.Exception.Message)"
    exit 1
  }
}
Log "fin: $creadas vigilias creadas para $Fecha"
exit 0
