<#
  iniciar-jarvis.ps1 - ARRANQUE DEL JARVIS DE VOZ
  ---------------------------------------------------------------------------
  Lanza voz/jarvis_voz.py con uv. Primera vez: descarga los modelos (whisper
  y wakeword), puede tardar. Despues: di "Jarvis".

  IMPORTANTE (por que no se usa "uv run <ruta>"): la carpeta del usuario
  contiene un ESPACIO ("Posible Jarvis"). uv parte la ruta en dos y falla
  con "os error 2". Por eso este lanzador:
    1) fija su propio directorio de trabajo en la carpeta del script, y
    2) le pasa a uv SOLO el nombre del archivo (sin ruta, sin espacios).
  Asi la ruta con espacio nunca llega a uv como argumento.

  Uso:
    powershell -NoProfile -ExecutionPolicy Bypass -File voz\iniciar-jarvis.ps1 [-SelfTest] [-PruebaDespertar]
#>
param(
  [switch]$SelfTest,
  [switch]$PruebaDespertar
)

$ErrorActionPreference = "Stop"
$Here = Split-Path -Parent $MyInvocation.MyCommand.Definition

# uv: el que ya hay en esta maquina (o el del PATH).
$uv = "C:\Users\adria\.local\bin\uv.exe"
if (-not (Test-Path -LiteralPath $uv)) {
  $enPath = Get-Command uv -ErrorAction SilentlyContinue
  if ($enPath) { $uv = $enPath.Source }
  else {
    Write-Output "No encuentro uv. Instalalo: winget install astral-sh.uv"
    exit 1
  }
}

# Fijamos el CWD en la carpeta del script y le pasamos solo el nombre del
# archivo. Ver la explicacion de arriba: evita que el espacio de la ruta rompa uv.
Set-Location -LiteralPath $Here

$argList = @("run", "--python", "3.12", "jarvis_voz.py")
if ($SelfTest) { $argList += "--selftest" }
if ($PruebaDespertar) { $argList += "--prueba-despertar" }

Write-Output ("Arrancando Jarvis voz (cwd=" + $Here + ")")
& $uv @argList
exit $LASTEXITCODE
