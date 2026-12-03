# JarvisSalud - chequeo unificado de salud (tarea JarvisSalud, cada 15 min).
#
# Comprueba de una pasada TODOS los subsistemas y SOLO avisa por Telegram
# cuando hay un fallo que no se haya avisado en los ultimos 60 min:
#   1. VOZ     - proceso jarvis_voz + frescura de voz/jarvis-voz.log
#                + incidencias recientes en voz/watchdog-voz.log
#                (gracia de 15 min tras arrancar/despertar: el proceso y el
#                log vuelven en segundos y el watchdog de 5 min relanza;
#                asi no llega el aviso falso de siempre al reanudar)
#   2. MT5     - terminal64.exe + lock sesion-forex.lock (solo lu-ve 13:10-16:30)
#   3. VIGILIAS- las de HOY en jarvis.vigilias.json: fallidas o programadas
#                que no corrieron, y su tarea Windows ausente/inactiva
#   3b. MODELOS - una vez al dia (cache 24 h en scripts/modelos-estado.json)
#                que los modelos de la sesion (parametros.json) y de la voz
#                (jarvis_voz.py) siguen en el catalogo de OpenCode.
#                Caso real 02-12: beam-free desaparecio y la sesion no
#                arranco 4 intentos. Solo avisa con evidencia de modelo
#                muerto ("Model unavailable"); fallos de red/cuota no
#                alarman aqui.
#   4. DISCO   - C: con >= 5 GB libres
#   5. REGISTRO- jarvis.projects.json legible (si no, nada de arriba se puede leer)
#
# Cada pasada deja una linea en scripts/salud.log. Los avisos NO se repiten:
# clave y hora del ultimo aviso en scripts/salud-estado.json (cooldown 60 min).
# ASCII a proposito: el script lo ejecuta la tarea con el codigo de pagina
# por defecto, sin acentos no hay sorpresas.
$ErrorActionPreference = "Continue"

$Scripts = Split-Path -Parent $MyInvocation.MyCommand.Definition
$Raiz    = Split-Path -Parent $Scripts
$Log     = Join-Path $Scripts "salud.log"
$EstFile = Join-Path $Scripts "salud-estado.json"
$EnvFile = Join-Path $Raiz ".env"
$RegFile = Join-Path $Raiz "jarvis.projects.json"

$ahora    = Get-Date
$marcador = "[{0}]" -f $ahora.ToString("yyyy-MM-dd HH:mm:ss")

# ---------------------------------------------------------------- Telegram --
function Send-Telegram($text) {
  if (-not (Test-Path -LiteralPath $EnvFile)) { return }
  $tok = $null; $chat = $null
  foreach ($line in [System.IO.File]::ReadAllLines($EnvFile)) {
    if ($line -match '^\s*TELEGRAM_BOT_TOKEN\s*=\s*(.*)$') { $tok = $Matches[1].Trim().Trim([char]34).Trim([char]39) }
    if ($line -match '^\s*TELEGRAM_CHAT_ID\s*=\s*(.*)$') { $chat = $Matches[1].Trim().Trim([char]34).Trim([char]39) }
  }
  if (-not $tok -or -not $chat) { return }
  $payload = @{ chat_id = $chat; text = $text } | ConvertTo-Json
  try {
    Invoke-RestMethod -Uri ("https://api.telegram.org/bot" + $tok + "/sendMessage") -Method Post `
      -ContentType "application/json" -Body ([System.Text.Encoding]::UTF8.GetBytes($payload)) | Out-Null
  } catch { }
}

$fallos = @()   # objetos { k = clave estable, t = texto para Telegram }

# ------------------------------------------------------- 0. registro de proyectos --
$reg   = $null
$trading = $null
if (Test-Path -LiteralPath $RegFile) {
  try {
    $reg = Get-Content -LiteralPath $RegFile -Raw -Encoding UTF8 | ConvertFrom-Json
    $p = @($reg.projects | Where-Object { $_.id -eq "trading" })
    if ($p.Count -gt 0) { $trading = $p[0].path }
  } catch { }
}
if (-not $trading) {
  $fallos += [pscustomobject]@{ k = "registro"; t = "REGISTRO: jarvis.projects.json ilegible o sin proyecto trading" }
}

# ------------------------------------------------ gracia tras despertar --
# Tras un arranque o un despertar (evento Kernel-Power 107) el proceso puede
# tardar unos segundos en volver y el log queda viejo hasta el primer
# heartbeat. Gracia de 15 min: el watchdog (5 min) relanza los casos reales,
# aqui solo evitamos el aviso falso de siempre al reanudar.
$graciaDespertar = $false
try {
  $boot = (Get-CimInstance Win32_OperatingSystem -ErrorAction Stop).LastBootUpTime
  if (($ahora - $boot).TotalMinutes -lt 15) { $graciaDespertar = $true }
} catch { }
if (-not $graciaDespertar) {
  try {
    $evWake = Get-WinEvent -LogName System -FilterXPath '*[System[(EventID=107)]]' -MaxEvents 1 -ErrorAction Stop
    if ($evWake -and ($ahora - $evWake.TimeCreated).TotalMinutes -lt 15) { $graciaDespertar = $true }
  } catch { }
}
$notaGracia = ""

# ------------------------------------------------------------------ 1. VOZ --
$py = @(Get-CimInstance Win32_Process -Filter "Name='python.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $_.CommandLine -match "jarvis_voz" })
$logVoz = Join-Path $Raiz "voz\jarvis-voz.log"
if ($py.Count -eq 0) {
  if ($graciaDespertar) {
    $notaGracia = "voz-proceso en gracia tras despertar (watchdog de 5 min cubre)"
  } else {
    $fallos += [pscustomobject]@{ k = "voz-proceso"; t = "VOZ: sin proceso jarvis_voz (el watchdog deberia relanzarlo)" }
  }
} elseif (-not (Test-Path -LiteralPath $logVoz)) {
  $fallos += [pscustomobject]@{ k = "voz-log"; t = "VOZ: proceso vivo pero falta voz/jarvis-voz.log" }
} else {
  # 10 min de gracia: tras dormir el PC el log es viejo un rato y no es un fallo.
  # Los colgados reales los cazas el watchdog en 40 s; aqui solo queremos el aviso.
  $edad = $ahora - (Get-Item -LiteralPath $logVoz).LastWriteTime
  if ($edad.TotalSeconds -gt 600) {
    if ($graciaDespertar) {
      $notaGracia = "voz-log en gracia tras despertar (age " + [int]$edad.TotalMinutes + " min)"
    } else {
      $fallos += [pscustomobject]@{ k = "voz-log"; t = ("VOZ: el log lleva " + [int]$edad.TotalMinutes + " min sin escribirse") }
    }
  }
}

# Incidencias del watchdog en el ultimo ciclo (15 min): muertes/relanzados.
$wdLog = Join-Path $Raiz "voz\watchdog-voz.log"
if (Test-Path -LiteralPath $wdLog) {
  foreach ($l in (Get-Content -LiteralPath $wdLog -Tail 40)) {
    if ($l -match '^\[(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2})\]\s+(CAIDO|COLGADO|RELANZADO|ULTIMO RESULTADO)') {
      $ts = $null
      try { $ts = [datetime]::ParseExact($Matches[1], "yyyy-MM-dd HH:mm:ss", $null) } catch { }
      if ($ts -and $ts -ge $ahora.AddMinutes(-15)) {
        $cuerpo = $l.Substring($l.IndexOf("] ") + 2)
        if ($cuerpo.Length -gt 130) { $cuerpo = $cuerpo.Substring(0, 130) }
        $fallos += [pscustomobject]@{ k = "voz-watchdog"; t = ("VOZ (watchdog): " + $cuerpo) }
        break   # la PRIMERA incidencia del ciclo (la muerte, no el relanzado)
      }
    }
  }
}

# ------------------------------------------------- 2. MT5 + SESION (ventana) --
$dia  = [int]$ahora.DayOfWeek          # 0 = domingo
$minu = $ahora.Hour * 60 + $ahora.Minute
$enVentana = ($dia -ge 1 -and $dia -le 5) -and ($minu -ge 790) -and ($minu -lt 990)
if ($enVentana) {
  $mt5 = @(Get-Process -Name terminal64 -ErrorAction SilentlyContinue)
  if ($mt5.Count -eq 0) {
    $fallos += [pscustomobject]@{ k = "mt5"; t = "MT5: terminal64.exe no esta en marcha (ventana 13:10-16:30)" }
  }
  if ($trading) {
    $lockPath = Join-Path $trading "trading\sesion-forex.lock"
    if (-not (Test-Path -LiteralPath $lockPath)) {
      $fallos += [pscustomobject]@{ k = "sesion-lock"; t = "SESION: falta trading/sesion-forex.lock en plena ventana" }
    } else {
      $lk = $null
      try { $lk = Get-Content -LiteralPath $lockPath -Raw -Encoding UTF8 | ConvertFrom-Json } catch { }
      if (-not $lk) {
        $fallos += [pscustomobject]@{ k = "sesion-lock"; t = "SESION: sesion-forex.lock ilegible" }
      } else {
        $hoy = $ahora.ToString("yyyy-MM-dd")
        if ($lk.fecha -ne $hoy) {
          $fallos += [pscustomobject]@{ k = "sesion-lock"; t = ("SESION: lock de " + $lk.fecha + " (hoy " + $hoy + ")") }
        } elseif ($lk.pid -and -not (Get-Process -Id ([int]$lk.pid) -ErrorAction SilentlyContinue)) {
          $fallos += [pscustomobject]@{ k = "sesion-lock"; t = ("SESION: el pid " + $lk.pid + " del lock ya no esta vivo") }
        }
      }
    }
  }
}

# ------------------------------------------------------- 3. VIGILIAS DE HOY --
if ($reg) {
  $hoy    = $ahora.ToString("yyyy-MM-dd")
  $deHoy = @($reg | Where-Object { $_.cuando -and $_.cuando.ToString().StartsWith($hoy) })
  foreach ($v in $deHoy) {
    $cuando = $null
    try { $cuando = [datetime]::Parse([string]$v.cuando) } catch { }
    $etiqueta = [string]$v.etiqueta
    if ($v.estado -eq "fallida") {
      $fallos += [pscustomobject]@{ k = ("vig-" + $v.id); t = ("VIGILIA " + $etiqueta + ": fallida") }
    } elseif ($v.estado -eq "programada") {
      if ($cuando -and $cuando -lt $ahora.AddMinutes(-15)) {
        $fallos += [pscustomobject]@{ k = ("vig-" + $v.id);
          t = ("VIGILIA " + $etiqueta + ": programada a las " + $cuando.ToString("HH:mm") + " y no se ha ejecutado") }
      } else {
        $t = $null
        if ($v.tarea) { $t = Get-ScheduledTask -TaskName ([string]$v.tarea) -ErrorAction SilentlyContinue }
        if (-not $t) {
          $fallos += [pscustomobject]@{ k = ("vig-" + $v.id); t = ("VIGILIA " + $etiqueta + ": falta la tarea Windows " + $v.tarea) }
        } elseif ($t.State -ne "Ready" -and $t.State -ne "Running") {
          $fallos += [pscustomobject]@{ k = ("vig-" + $v.id);
            t = ("VIGILIA " + $etiqueta + ": tarea Windows en estado " + $t.State) }
        }
      }
    }
  }
}

# ---------------------------------------------------------- 3b. MODELOS --
# Una vez al dia (cache 24 h en scripts/modelos-estado.json): que los
# modelos de la sesion (parametros.json resiliencia) y de la voz
# (jarvis_voz.py) siguen en el catalogo de OpenCode. Caso real 02-12:
# opencode/beam-free desaparecio y la sesion no arranco 4 intentos.
# Solo avisa con evidencia de modelo muerto (fuera del catalogo); si el
# catalogo no responde (red/cuota) NO alarma: se reintenta en la pasada
# siguiente (no se actualiza la cache).
$ModCache = Join-Path $Scripts "modelos-estado.json"
$modEstado = $null
if (Test-Path -LiteralPath $ModCache) {
  try { $modEstado = Get-Content -LiteralPath $ModCache -Raw -Encoding UTF8 | ConvertFrom-Json } catch { }
}
$modCaducado = $true
if ($modEstado -and $modEstado.fecha) {
  try { $modCaducado = ((Get-Date) - [datetime]::Parse([string]$modEstado.fecha)).TotalHours -ge 24 } catch { }
}
if ($modCaducado) {
  # --- modelos configurados ---
  $modelosCfg = @()
  if ($trading) {
    $parFile = Join-Path $trading "trading\parametros.json"
    if (Test-Path -LiteralPath $parFile) {
      try {
        $pj = Get-Content -LiteralPath $parFile -Raw -Encoding UTF8 | ConvertFrom-Json
        $res = $pj.params.resiliencia
        if ($null -eq $res) { $res = $pj.resiliencia }
        if ($res) {
          if ($res.modelo) { $modelosCfg += [string]$res.modelo }
          if ($res.modelo_candidatos) {
            foreach ($c in ([string]$res.modelo_candidatos -split ",")) {
              $c = $c.Trim()
              if ($c) { $modelosCfg += $c }
            }
          }
        }
      } catch { }
    }
  }
  $vozPy = Join-Path $Raiz "voz\jarvis_voz.py"
  if (Test-Path -LiteralPath $vozPy) {
    try {
      $vt = [System.IO.File]::ReadAllText($vozPy)
      foreach ($m in [regex]::Matches($vt, '"(opencode/[^"\s]+)"')) {
        $modelosCfg += $m.Groups[1].Value
      }
    } catch { }
  }
  $modelosCfg = @($modelosCfg | Sort-Object -Unique)

  # --- catalogo de OpenCode ---
  $cliMod = $null
  if ($trading) {
    try {
      $pj2 = Get-Content -LiteralPath (Join-Path $trading "trading\parametros.json") -Raw -Encoding UTF8 | ConvertFrom-Json
      $res2 = $pj2.params.resiliencia
      if ($null -eq $res2) { $res2 = $pj2.resiliencia }
      if ($res2 -and $res2.cli_opencode -and (Test-Path -LiteralPath ([string]$res2.cli_opencode))) {
        $cliMod = [string]$res2.cli_opencode
      }
    } catch { }
  }
  if (-not $cliMod) {
    $cand = Join-Path $env:LOCALAPPDATA "Programs\ai.opencode.desktop\resources\opencode-cli.exe"
    if (Test-Path -LiteralPath $cand) { $cliMod = $cand }
  }
  if (-not $cliMod) {
    $hit = Get-ChildItem (Join-Path $env:LOCALAPPDATA "Programs") -Recurse -Filter "opencode-cli.exe" -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($hit) { $cliMod = $hit.FullName }
  }

  if ($cliMod -and $modelosCfg.Count -gt 0) {
    $catalogo = @()
    try {
      $psi = New-Object System.Diagnostics.ProcessStartInfo
      $psi.FileName = $cliMod
      $psi.Arguments = "models"
      $psi.RedirectStandardOutput = $true
      $psi.RedirectStandardError = $true
      $psi.UseShellExecute = $false
      $psi.CreateNoWindow = $true
      $pr = [System.Diagnostics.Process]::Start($psi)
      $so = $pr.StandardOutput.ReadToEnd() | Out-String
      $null = $pr.StandardError.ReadToEnd()
      $pr.WaitForExit()
      if ($pr.ExitCode -eq 0) {
        foreach ($l in ($so -split "`r?`n")) {
          $l = $l.Trim()
          if ($l -match "^[a-z0-9.-]+/[A-Za-z0-9._-]+$") { $catalogo += $l }
        }
      }
    } catch { }
    if ($catalogo.Count -gt 0) {
      $muertos = @()
      foreach ($m in $modelosCfg) {
        if ($catalogo -notcontains $m) { $muertos += $m }
      }
      foreach ($m in $muertos) {
        $fallos += [pscustomobject]@{ k = ("modelo-" + $m);
          t = ("MODELO: " + $m + " ya NO esta en el catalogo de OpenCode (caso beam-free 02-12); cambiarlo en parametros.json / jarvis_voz.py") }
      }
      $salidaMod = [pscustomobject]@{
        fecha    = $ahora.ToString("o")
        revisados = $modelosCfg
        catalogo = $catalogo.Count
        muertos  = $muertos
      }
      try { $salidaMod | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $ModCache -Encoding UTF8 } catch { }
    }
    # catalogo vacio -> cache SIN actualizar: se reintenta en la proxima pasada
  }
}

# ----------------------------------------------------------------- 4. DISCO --
$disco = Get-CimInstance Win32_LogicalDisk -Filter "DeviceID='C:'" -ErrorAction SilentlyContinue
if (-not $disco) {
  $fallos += [pscustomobject]@{ k = "disco"; t = "DISCO: no se puede leer C:" }
} elseif ($disco.FreeSpace -lt 5GB) {
  $fallos += [pscustomobject]@{ k = "disco";
    t = ("DISCO: C: con solo " + [math]::Round($disco.FreeSpace / 1GB, 1) + " GB libres") }
}

# ------------------------------------------- cooldown: no martillar a Telegram --
$estado = $null
if (Test-Path -LiteralPath $EstFile) {
  try { $estado = Get-Content -LiteralPath $EstFile -Raw -Encoding UTF8 | ConvertFrom-Json } catch { }
}
if (-not $estado -or -not $estado.avisos) { $estado = [pscustomobject]@{ avisos = [pscustomobject]@{} } }

$nuevos  = @()
$nuevoAv = @{}
foreach ($f in $fallos) {
  $ult = $null
  $prop = $estado.avisos.PSObject.Properties[[string]$f.k]
  if ($prop) { try { $ult = [datetime]::Parse([string]$prop.Value) } catch { } }
  if ($prop) { $nuevoAv[$f.k] = [string]$prop.Value } else { $nuevoAv[$f.k] = $ahora.ToString("o") }
  if ((-not $ult) -or (($ahora - $ult).TotalMinutes -gt 60)) {
    $nuevoAv[$f.k] = $ahora.ToString("o")
    $nuevos += $f
  }
}
try {
  $salida = [pscustomobject]@{ avisos = ([pscustomobject]$nuevoAv) }
  $salida | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $EstFile -Encoding UTF8
} catch { }

# ------------------------------------------------------------------ log own --
$estadoTxt = "OK"
if ($fallos.Count -gt 0) { $estadoTxt = "FALLOS: " + (($fallos | ForEach-Object { $_.k }) -join ", ") }
elseif ($notaGracia) { $estadoTxt = "OK (gracia: " + $notaGracia + ")" }
try {
  Add-Content -LiteralPath $Log -Value ($marcador + " salud " + $estadoTxt) -Encoding UTF8
  if ((Test-Path -LiteralPath $Log) -and (Get-Item -LiteralPath $Log).Length -gt 200KB) {
    $col = Get-Content -LiteralPath $Log -Tail 800
    [System.IO.File]::WriteAllLines($Log, $col, (New-Object System.Text.UTF8Encoding($false)))
  }
} catch { }

# --------------------------------------------------------------- aviso final --
if ($nuevos.Count -gt 0) {
  $txt = "Jarvis salud " + $ahora.ToString("HH:mm") + ": " + $nuevos.Count + " fallo(s):" + "`n"
  foreach ($f in $nuevos) { $txt = $txt + "- " + $f.t + "`n" }
  Send-Telegram $txt
}
