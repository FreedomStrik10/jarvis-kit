# JarvisHistorial - snapshot diario + informe semanal (tarea JarvisHistorial).
#
# Cada dia a las 17:40 UTC anade UNA linea JSON a historial/historial.jsonl
# con el estado de todo: trading (equity, ops, sombra R2), Jarvis (fallos de
# salud, incidencias del watchdog, vigilias) y Hogar (mtimes de las notas).
#
# Los DOMINGOS, ademas, manda por Telegram el informe de los ultimos 7 dias
# (deltas de equity, suma de P&L, evolucion de la sombra, incidencias).
#
# Idempotente: si el dia ya tiene linea, no repite (reintento de la tarea
# no duplica). ASCII a proposito, igual que salud.ps1.
$ErrorActionPreference = "Continue"

$Scripts = Split-Path -Parent $MyInvocation.MyCommand.Definition
$Raiz    = Split-Path -Parent $Scripts
$Dir     = Join-Path $Raiz "historial"
$Jsonl   = Join-Path $Dir "historial.jsonl"
$EnvFile = Join-Path $Raiz ".env"
$RegFile = Join-Path $Raiz "jarvis.projects.json"
$VigFile = Join-Path $Raiz "jarvis.vigilias.json"
$SaludLog   = Join-Path $Scripts "salud.log"
$WatchdogLog = Join-Path $Raiz "voz\watchdog-voz.log"

$ahora = Get-Date
$hoy   = $ahora.ToString("yyyy-MM-dd")

# ---------------------------------------------------------------- Telegram --
function Send-Telegram($text) {
  if (-not (Test-Path -LiteralPath $EnvFile)) { return $false }
  $tok = $null; $chat = $null
  foreach ($line in [System.IO.File]::ReadAllLines($EnvFile)) {
    if ($line -match '^\s*TELEGRAM_BOT_TOKEN\s*=\s*(.*)$') { $tok = $Matches[1].Trim().Trim([char]34).Trim([char]39) }
    if ($line -match '^\s*TELEGRAM_CHAT_ID\s*=\s*(.*)$') { $chat = $Matches[1].Trim().Trim([char]34).Trim([char]39) }
  }
  if (-not $tok -or -not $chat) { return $false }
  $payload = @{ chat_id = $chat; text = $text } | ConvertTo-Json
  try {
    $r = Invoke-RestMethod -Uri ("https://api.telegram.org/bot" + $tok + "/sendMessage") -Method Post `
      -ContentType "application/json" -Body ([System.Text.Encoding]::UTF8.GetBytes($payload))
    return ([bool]$r.ok)
  } catch { return $false }
}

# ------------------------------------------------------- registro proyectos --
$tradingPath = $null
$hogarPath   = $null
$hogarFiles  = @()
if (Test-Path -LiteralPath $RegFile) {
  try {
    $reg = Get-Content -LiteralPath $RegFile -Raw -Encoding UTF8 | ConvertFrom-Json
    $p = @($reg.projects | Where-Object { $_.id -eq "trading" })
    if ($p.Count -gt 0) { $tradingPath = $p[0].path }
    $h = @($reg.projects | Where-Object { $_.id -eq "hogar" })
    if ($h.Count -gt 0) { $hogarPath = $h[0].path; $hogarFiles = @($h[0].files) }
  } catch { }
}

# ------------------------------------------------------------- fuentes ------
$equity = $null; $fase = $null; $ops = 0; $profit = $null
$sN = $null; $sExp = $null; $veredicto = $null
if ($tradingPath) {
  $estFile = Join-Path $tradingPath "trading\estado-forex.json"
  if (-not (Test-Path -LiteralPath $estFile)) { $estFile = Join-Path $tradingPath "trading\estado.json" }
  try {
    $est = Get-Content -LiteralPath $estFile -Raw -Encoding UTF8 | ConvertFrom-Json
    $fase = $est.fase
    if ($est.equity_referencia) { $equity = $est.equity_referencia.actual }
    # Los cierres solo cuentan si el archivo es DE HOY: en finde el estado
    # sigue siendo del ultimo dia de sesion y contarlo duplicaria el P&L.
    if ($est.sesion_actual -and $est.sesion_actual.cierres_hoy -and $est.fecha -eq $hoy) {
      $cierres = @($est.sesion_actual.cierres_hoy)
      $ops = $cierres.Count
      $profit = [math]::Round(($cierres | Measure-Object -Property profit -Sum).Sum, 2)
    }
  } catch { }
  try {
    $som = Get-Content -LiteralPath (Join-Path $tradingPath "trading\sombra-r2.json") -Raw -Encoding UTF8 | ConvertFrom-Json
    $sN = $som.n; $sExp = $som.exp_R; $veredicto = $som.veredicto
  } catch { }
}

# Jarvis: incidencias de HOY (salud.log y watchdog-voz.log llevan [fecha])
# Nota: los logs marcan [YYYY-MM-DD HH:MM:SS], por eso el corchete no
# cierra justo tras la fecha (un "] " a secas daba siempre 0).
$saludFallos = 0
if (Test-Path -LiteralPath $SaludLog) {
  $saludFallos = @(Get-Content -LiteralPath $SaludLog | Where-Object {
    $_ -match ("^\[" + $hoy + " .*FALLOS") -and $_ -notmatch "prueba"
  }).Count
}
$watchInc = 0
if (Test-Path -LiteralPath $WatchdogLog) {
  $watchInc = @(Get-Content -LiteralPath $WatchdogLog | Where-Object {
    $_ -match ("^\[" + $hoy + " .*\] *(CAIDO|COLGADO|RELANZADO|ULTIMO RESULTADO)")
  }).Count
}

# Vigilias de HOY por estado
$ve = 0; $vf = 0; $vp = 0
if (Test-Path -LiteralPath $VigFile) {
  try {
    $vig = Get-Content -LiteralPath $VigFile -Raw -Encoding UTF8 | ConvertFrom-Json
    foreach ($v in @($vig | Where-Object { $_.cuando -and $_.cuando.ToString().StartsWith($hoy) })) {
      if ($v.estado -eq "ejecutada") { $ve++ }
      elseif ($v.estado -eq "fallida") { $vf++ }
      elseif ($v.estado -eq "programada") { $vp++ }
    }
  } catch { }
}

# Hogar: mtime de las notas registradas
$hogB = $null; $hogP = $null
foreach ($f in $hogarFiles) {
  if (-not $hogarPath) { continue }
  $full = Join-Path $hogarPath ($f -replace "/", "\")
  if (Test-Path -LiteralPath $full) {
    $ts = (Get-Item -LiteralPath $full).LastWriteTimeUtc.ToString("yyyy-MM-dd")
    if ($f -like "*boceto*") { $hogB = $ts } elseif ($f -like "*PLAN*") { $hogP = $ts }
  }
}

# ------------------------------------------------------------ snapshot line --
if (-not (Test-Path -LiteralPath $Dir)) { New-Item -ItemType Directory -Path $Dir | Out-Null }
$existeHoy = $false
if (Test-Path -LiteralPath $Jsonl) {
  try {
    $ultima = (Get-Content -LiteralPath $Jsonl -Tail 1 -Encoding UTF8)
    if ($ultima -and $ultima.Contains('"' + $hoy + '"')) { $existeHoy = $true }
  } catch { }
}
if (-not $existeHoy) {
  $linea = (@{
    fecha = $hoy; equity = $equity; fase = $fase; ops = $ops; profit = $profit
    sombra_n = $sN; sombra_exp_R = $sExp; veredicto = $veredicto
    salud_fallos = $saludFallos; watchdog_inc = $watchInc
    vig_ejec = $ve; vig_fall = $vf; vig_prog = $vp
    hogar_boceto = $hogB; hogar_plan = $hogP
  } | ConvertTo-Json -Compress)
  try {
    [IO.File]::AppendAllText($Jsonl, $linea + "`n", (New-Object System.Text.UTF8Encoding($false)))
  } catch { }
}

# ----------------------------------------------------- informe semanal -------
if ($ahora.DayOfWeek -eq [DayOfWeek]::Sunday) {
  $dias = @()
  if (Test-Path -LiteralPath $Jsonl) {
    try {
      $desde = $ahora.AddDays(-6).ToString("yyyy-MM-dd")
      $dias = @(Get-Content -LiteralPath $Jsonl -Encoding UTF8 | ForEach-Object {
        $o = $null
        try { $o = $_ | ConvertFrom-Json } catch { }
        if ($o -and $o.fecha -and $o.fecha -ge $desde) { $o }
      })
    } catch { }
  }
  if ($dias.Count -gt 0) {
    $prim = $dias[0]; $ult = $dias[$dias.Count - 1]
    $txt = "Informe semanal Jarvis (" + $prim.fecha + " a " + $ult.fecha + ")" + "`n"
    $txt += "Trading demo:" + "`n"
    if ($null -ne $prim.equity -and $null -ne $ult.equity) {
      $delta = [math]::Round($ult.equity - $prim.equity, 2)
      $txt += "- equity " + $prim.equity + " -> " + $ult.equity + " (" + $delta + " EUR)" + "`n"
    }
    $sumaProfit = ($dias | Where-Object { $null -ne $_.profit } | Measure-Object -Property profit -Sum).Sum
    $totalOps = ($dias | Measure-Object -Property ops -Sum).Sum
    $diasSesion = @($dias | Where-Object { $_.ops -gt 0 }).Count
    $txt += "- " + $totalOps + " cierres en " + $diasSesion + $(if ($diasSesion -eq 1) { " dia con sesion" } else { " dias con sesion" }) + ", P&L suma " + [math]::Round($sumaProfit, 2) + " EUR" + "`n"
    if ($null -ne $sN) {
      $txt += "- sombra R2: n=" + $sN + ", exp_R=" + $sExp
      if ($veredicto) { $txt += ", veredicto " + $veredicto } else { $txt += ", veredicto pendiente" }
      $txt += "`n"
    }
    $sf = ($dias | Measure-Object -Property salud_fallos -Sum).Sum
    $wi = ($dias | Measure-Object -Property watchdog_inc -Sum).Sum
    $ve2 = ($dias | Measure-Object -Property vig_ejec -Sum).Sum
    $vf2 = ($dias | Measure-Object -Property vig_fall -Sum).Sum
    $txt += "Jarvis:" + "`n"
    $txt += "- salud: " + $sf + " fallos; watchdog: " + $wi + " incidencias" + "`n"
    $txt += "- vigilias: " + $ve2 + " ejecutadas, " + $vf2 + " fallidas" + "`n"
    $hb0 = $prim.hogar_boceto; $hb1 = $ult.hogar_boceto
    if ($hb0 -and $hb1) {
      if ($hb0 -eq $hb1) { $txt += "Hogar: boceto sin cambios (" + $hb1 + ")" }
      else { $txt += "Hogar: boceto actualizado (" + $hb0 + " -> " + $hb1 + ")" }
    } else { $txt = $txt + "Hogar: sin datos" }
    Send-Telegram $txt | Out-Null
  }
}
