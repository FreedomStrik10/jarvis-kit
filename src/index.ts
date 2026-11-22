import { Plugin } from "@opencode/plugin"
import { execFile } from "node:child_process"
import { existsSync, mkdirSync, readFileSync, statSync, writeFileSync } from "node:fs"
import { basename, dirname, resolve } from "node:path"
import { fileURLToPath } from "node:url"
import { promisify } from "node:util"

const runCmd = promisify(execFile)

const HERE = dirname(fileURLToPath(import.meta.url))

/** Un proyecto enlazado: dónde vive y qué archivos cuentan su estado. */
export interface ProjectDef {
  /** Identificador corto, usado como filtro (`proyecto: "trading"`). */
  id: string
  /** Nombre legible para el informe. */
  name: string
  /** Ruta absoluta (o relativa al config) de la raíz del proyecto. */
  path: string
  /** Archivos de estado relativos a `path`, en orden de prioridad. */
  files: string[]
  /** Edad máxima "sana" en minutos para los archivos de este proyecto (por defecto 240). */
  maxAgeMinutes?: number
  /** Claves a extraer si el archivo primario es JSON. Si se omite, las 15 primeras. */
  keys?: string[]
  /** Líneas a mostrar si el archivo es Markdown. */
  lines?: number
}

interface JarvisOptions {
  /** Lista de proyectos. Tiene prioridad sobre cualquier archivo. */
  projects?: ProjectDef[]
  /** Ruta a un .env con TELEGRAM_BOT_TOKEN / TELEGRAM_CHAT_ID. */
  envFile?: string
}

const MAX_STR = 400
const MAX_ARR = 6
const MAX_DEPTH = 3

/** Recorta estructuras para que el informe no desborde el contexto. */
function compact(value: unknown, depth = 0): unknown {
  if (typeof value === "string") {
    return value.length > MAX_STR
      ? `${value.slice(0, MAX_STR)} …(+${value.length - MAX_STR} car.)`
      : value
  }
  if (Array.isArray(value)) {
    if (depth >= MAX_DEPTH) return `[${value.length} elementos]`
    const head = value.slice(0, MAX_ARR).map((item) => compact(item, depth + 1))
    if (value.length > MAX_ARR) head.push(`…(+${value.length - MAX_ARR} más)`)
    return head
  }
  if (value && typeof value === "object") {
    if (depth >= MAX_DEPTH) return "{…}"
    const out: Record<string, unknown> = {}
    for (const [key, item] of Object.entries(value as Record<string, unknown>)) {
      out[key] = compact(item, depth + 1)
    }
    return out
  }
  return value
}

function parseJsonFile(file: string): unknown {
  try {
    if (!existsSync(file)) return undefined
    return JSON.parse(readFileSync(file, "utf8"))
  } catch {
    return undefined
  }
}

/** Acepta `ProjectDef[]` o `{ projects: [...] }` y descarta entradas incompletas. */
function normaliseProjects(raw: unknown): ProjectDef[] {
  if (!raw) return []
  const list = Array.isArray(raw) ? raw : (raw as { projects?: unknown }).projects
  if (!Array.isArray(list)) return []
  return list.filter(
    (item): item is ProjectDef =>
      !!item &&
      typeof item === "object" &&
      typeof (item as ProjectDef).id === "string" &&
      typeof (item as ProjectDef).path === "string" &&
      Array.isArray((item as ProjectDef).files),
  )
}

function readEnvFile(file: string): Record<string, string> {
  const out: Record<string, string> = {}
  if (!existsSync(file)) return out
  for (const line of readFileSync(file, "utf8").split(/\r?\n/)) {
    const match = line.match(/^\s*([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(.*?)\s*$/)
    if (!match) continue
    let value = match[2]
    if (
      (value.startsWith('"') && value.endsWith('"') && value.length > 1) ||
      (value.startsWith("'") && value.endsWith("'") && value.length > 1)
    ) {
      value = value.slice(1, -1)
    }
    out[match[1]] = value
  }
  return out
}

const LEVEL_BADGE: Record<string, string> = {
  info: "ℹ️",
  aviso: "⚠️",
  critico: "🚨",
}

// ── Vigilias: tareas programadas de Windows ────────────────────────────────
// Un shell de fondo de OpenCode muere con cada reinicio del servidor y con
// la suspensión del PC (pasó el 15-11-2026: vigilante del lunes + voz
// caídos). Estas vigilias viven en el Programador de Tareas de Windows:
// sobreviven a reinicios, y si la hora se pierde en suspensión se ejecutan
// al reanudar (StartWhenAvailable).

/** Qué tipo de vigilia es. */
type VigiliaTipo = "agente" | "script"
/** Estado según marcadores del log (no según el Programador, que está localizado). */
type VigiliaEstado = "programada" | "en_curso" | "ejecutada" | "fallida" | "cancelada"

interface Vigilia {
  id: string
  etiqueta: string
  tipo: VigiliaTipo
  /** Hora local planificada (ISO sin zona). */
  cuando: string
  estado: VigiliaEstado
  /** Nombre de la tarea en el Programador de Tareas (sin espacios). */
  tarea: string
  creada: string
  /** Lanzador .ps1 (ruta absoluta). El log es el mismo con .log. */
  ps1: string
  /** tipo=script: .ps1 del usuario a ejecutar (debe terminar con exit 0 / exit 1). */
  script?: string
  /** tipo=agente: instrucción (el texto completo vive en <id>.txt). */
  instruccion?: string
  modelo?: string
}

/** Sesión fija que continúan los despertos de agente (memoria entre vigilias). */
const SESION_VIGILANTE = "ses_vigilante_jarvis"
/** Modelo de los despertos: gratis, para no gastar créditos. */
const MODELO_POR_DEFECTO = "opencode/mimo-v2.6-flash-free"
/** Reintentos si la cuota gratis está agotada: 12 x 15 min = 3 h de margen.
 *  El intervalo vive en la REPETICION de la tarea (no en un Start-Sleep dentro
 *  de un solo proceso): el bug 2026-11-15 mató el bucle con 0xC000013A al
 *  suspenderse el PC a las 13:41 y perdió el contador. Ahora cada disparo hace
 *  UN intento y el contador persiste en <id>.estado.json. */
const VIG_INTENTOS = 12
const VIG_ESPERA_MIN = 15
/** Sin marcador final, pasadas estas minutos sin escribir en el log, la vigilia
 *  se da por interrumpida (proceso muerto) en vez de quedarse "en_curso". */
const VIG_STALE_AGENTE_MIN = 240 // ventana de reintentos (3 h) + 1 h de margen
const VIG_STALE_SCRIPT_MIN = 60

const pad2 = (n: number) => String(n).padStart(2, "0")

/** Fecha → ISO local sin zona (2026-11-16T13:16:00), como la espera schtasks. */
const localIso = (d: Date) =>
  `${d.getFullYear()}-${pad2(d.getMonth() + 1)}-${pad2(d.getDate())}T${pad2(d.getHours())}:${pad2(d.getMinutes())}:${pad2(d.getSeconds())}`

/** Acepta ISO local (2026-11-16T13:16) o un retraso (+30m, +2h). */
function parseCuando(raw: string): { when?: Date; error?: string } {
  const rel = raw.trim().match(/^\+(\d+)\s*([mh])$/i)
  if (rel) {
    const ms = rel[2].toLowerCase() === "h" ? 3_600_000 : 60_000
    return { when: new Date(Date.now() + Number(rel[1]) * ms) }
  }
  const t = Date.parse(raw.trim())
  if (!Number.isNaN(t)) return { when: new Date(t) }
  return {
    error:
      `No entiendo el momento "${raw}". Usa fecha ISO local (2026-11-16T13:16) ` +
      `o un retraso (+30m, +2h).`,
  }
}

/** Cita para PowerShell (comillas simples; ' internas → ''). */
const psQuote = (s: string) => `'${s.replace(/'/g, "''")}'`

/** Emoji de estado para los listados. */
const estadoEmoji = (estado: VigiliaEstado): string =>
  estado === "ejecutada"
    ? "✅"
    : estado === "fallida"
      ? "❌"
      : estado === "en_curso"
        ? "▶️"
        : estado === "cancelada"
          ? "🗑️"
          : "🕐"

const xmlEscape = (s: string) =>
  s.replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;").replace(/"/g, "&quot;")

/** Localiza el CLI headless (mismo criterio que voz/jarvis_voz.py). */
function descubrirCliOpencode(): string | undefined {
  const base = resolve(process.env.LOCALAPPDATA ?? "", "Programs")
  const candidatos = [
    resolve(base, "ai.opencode.desktop", "resources", "opencode-cli.exe"),
    resolve(base, "ai.opencode.desktop", "resources", "app.asar.unpacked", "opencode-cli.exe"),
  ]
  return candidatos.find((candidato) => existsSync(candidato))
}

/** XML de tarea: dispara a la hora, y si el PC dormía la ejecuta al reanudar.
 *  `repiteMin` añade una repetición cada N minutos durante `duraMin` (vigilias
 *  tipo agente: cada disparo es un intento, para sobrevivir a suspensiones). */
function taskXml(o: {
  desc: string
  start: Date
  ps1: string
  vbs: string
  workdir: string
  repiteMin?: number
  duraMin?: number
}): string {
  const repeticion = o.repiteMin
    ? [
        "      <Repetition>",
        `        <Interval>PT${o.repiteMin}M</Interval>`,
        `        <Duration>PT${o.duraMin ?? o.repiteMin * VIG_INTENTOS}M</Duration>`,
        "        <StopAtDurationEnd>false</StopAtDurationEnd>",
        "      </Repetition>",
      ]
    : []
  return [
    '<?xml version="1.0" encoding="UTF-16"?>',
    '<Task version="1.4" xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task">',
    "  <RegistrationInfo>",
    `    <Description>${xmlEscape(o.desc)}</Description>`,
    "  </RegistrationInfo>",
    "  <Triggers>",
    "    <TimeTrigger>",
    `      <StartBoundary>${localIso(o.start)}</StartBoundary>`,
    ...repeticion,
    "      <Enabled>true</Enabled>",
    "    </TimeTrigger>",
    "  </Triggers>",
    "  <Principals>",
    '    <Principal id="Author">',
    "      <LogonType>InteractiveToken</LogonType>",
    "      <RunLevel>LeastPrivilege</RunLevel>",
    "    </Principal>",
    "  </Principals>",
    "  <Settings>",
    "    <MultipleInstancesPolicy>IgnoreNew</MultipleInstancesPolicy>",
    "    <DisallowStartIfOnBatteries>false</DisallowStartIfOnBatteries>",
    "    <StopIfGoingOnBatteries>false</StopIfGoingOnBatteries>",
    "    <AllowHardTerminate>true</AllowHardTerminate>",
    "    <StartWhenAvailable>true</StartWhenAvailable>",
    "    <RunOnlyIfNetworkAvailable>false</RunOnlyIfNetworkAvailable>",
    "    <IdleSettings>",
    "      <StopOnIdleEnd>false</StopOnIdleEnd>",
    "      <RestartOnIdle>false</RestartOnIdle>",
    "    </IdleSettings>",
    "    <AllowStartOnDemand>true</AllowStartOnDemand>",
    "    <Enabled>true</Enabled>",
    "    <Hidden>false</Hidden>",
    "    <RunOnlyIfIdle>false</RunOnlyIfIdle>",
    "    <WakeToRun>false</WakeToRun>",
    "    <ExecutionTimeLimit>PT72H</ExecutionTimeLimit>",
    "    <Priority>7</Priority>",
    "    <RestartOnFailure><Interval>PT10M</Interval><Count>3</Count></RestartOnFailure>",
    "  </Settings>",
    '  <Actions Context="Author">',
    "    <Exec>",
    "      <Command>wscript.exe</Command>",
    `      <Arguments>${xmlEscape(`//B "${o.vbs}" "${o.ps1}"`)}</Arguments>`,
    `      <WorkingDirectory>${xmlEscape(o.workdir)}</WorkingDirectory>`,
    "    </Exec>",
    "  </Actions>",
    "</Task>",
    "",
  ].join("\r\n")
}

/** Función PS común: avisa por Telegram leyendo el .env del repo (sin imprimir secretos). */
function telegramHelper(envFile: string): string {
  return [
    "function Send-Telegram($text) {",
    `  $envFile = ${psQuote(envFile)}`,
    "  if (-not (Test-Path -LiteralPath $envFile)) { return }",
    "  $tok = $null; $chat = $null",
    "  foreach ($line in [System.IO.File]::ReadAllLines($envFile)) {",
    "    if ($line -match '^\\s*TELEGRAM_BOT_TOKEN\\s*=\\s*(.*)$') { $tok = $Matches[1].Trim().Trim([char]34).Trim([char]39) }",
    "    if ($line -match '^\\s*TELEGRAM_CHAT_ID\\s*=\\s*(.*)$') { $chat = $Matches[1].Trim().Trim([char]34).Trim([char]39) }",
    "  }",
    "  if (-not $tok -or -not $chat) { return }",
    "  $payload = @{ chat_id = $chat; text = $text } | ConvertTo-Json",
    "  try {",
    '    Invoke-RestMethod -Uri ("https://api.telegram.org/bot" + $tok + "/sendMessage") -Method Post -ContentType "application/json" -Body ([System.Text.Encoding]::UTF8.GetBytes($payload)) | Out-Null',
    "  } catch { }",
    "}",
  ].join("\r\n")
}

/** Lanzador VBS: ejecuta un .ps1 de PowerShell SIN ventana (ni parpadeo).
 *  WScript.Shell.Run estilo 0 oculta el proceso; espera (True) y WScript.Quit
 *  devuelve el codigo de salida para conservar el LastTaskResult de la tarea.
 *  Idéntico a scripts/lanzar-oculto.vbs del kit (ruta VBS de Trading). */
function vbsLanzador(): string {
  return [
    "' lanzar-oculto.vbs - Lanza un script de PowerShell TOTALMENTE oculto (sin ventana).",
    "' Generado por jarvis.programar (idem scripts/lanzar-oculto.vbs del kit).",
    "' Run con estilo 0 = ventana oculta; espera (True) y WScript.Quit conserva",
    "' el codigo de salida de la tarea (forensia 0xC000013A).",
    "Option Explicit",
    "Dim sh, script, cmd, code",
    "If WScript.Arguments.Count < 1 Then WScript.Quit 2",
    "script = WScript.Arguments(0)",
    'Set sh = CreateObject("WScript.Shell")',
    'cmd = "powershell.exe -NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File """ & script & """"',
    "code = sh.Run(cmd, 0, True)",
    "WScript.Quit code",
    "",
  ].join("\r\n")
}

/** Lanzador tipo agente: UN intento por disparo (la repetición de la tarea cada
 *  `VIG_ESPERA_MIN` es el reintento). El contador vive en <id>.estado.json, así
 *  que una suspensión o un cierre de consola no pierde el progreso (bug
 *  2026-11-15: el bucle Start-Sleep murió con 0xC000013A al suspender el PC). */
function ps1Agente(o: {
  id: string
  etiqueta: string
  cli: string
  modelo: string
  workdir: string
  log: string
  txt: string
  envFile: string
  estado: string
}): string {
  return [
    "# Jarvis vigilia (agente) - generado por jarvis.programar. No editar a mano.",
    "# Cada ejecucion hace UN intento; el Programador repite cada 15 min (3 h).",
    "# El contador de intentos vive en el fichero .estado.json (sobrevive a",
    "# suspensiones y cierres de consola).",
    '$ErrorActionPreference = "Continue"',
    `$log = ${psQuote(o.log)}`,
    `$estadoFile = ${psQuote(o.estado)}`,
    "function Log($m) {",
    '  $line = "[" + (Get-Date -Format "yyyy-MM-dd HH:mm:ss") + "] " + $m',
    "  [System.IO.File]::AppendAllText($log, $line + [char]10, (New-Object System.Text.UTF8Encoding($false)))",
    "}",
    "function Leer-Estado {",
    "  if (Test-Path -LiteralPath $estadoFile) {",
    "    try { return (Get-Content -LiteralPath $estadoFile -Raw -Encoding UTF8 | ConvertFrom-Json) } catch { }",
    "  }",
    "  return @{ intentos = 0; ok = $false }",
    "}",
    "function Guardar-Estado($e) {",
    "  ($e | ConvertTo-Json -Compress) | Set-Content -LiteralPath $estadoFile -Encoding UTF8",
    "}",
    telegramHelper(o.envFile),
    `Set-Location -LiteralPath ${psQuote(o.workdir)}`,
    "$e = Leer-Estado",
    "if ($e.ok) { exit 0 }",
    `if ([int]$e.intentos -ge ${VIG_INTENTOS}) {`,
    `  Log "=== VIGILIA FALLIDA ==="`,
    `  Send-Telegram "Jarvis: la vigilia ${o.id} (${o.etiqueta}) ha fallado tras ${VIG_INTENTOS} intentos (probable limite de cuota). Revisa jarvis-vigilias/${o.id}.log"`,
    "  exit 1",
    "}",
    "$e.intentos = [int]$e.intentos + 1",
    "Guardar-Estado $e",
    `Log ("=== vigilia ${o.id} iniciada (agente, intento " + $e.intentos + "/" + ${VIG_INTENTOS} + ") ===")`,
    '  $out = ""',
    "  $code = -1",
    "  try {",
    `    $out = (& ${psQuote(o.cli)} run --session ${SESION_VIGILANTE} --agent jarvis --model ${psQuote(o.modelo)} --auto --file ${psQuote(o.txt)} "Ejecuta la instruccion adjunta y avisa del resultado a Telegram con jarvis_alerta." 2>&1 | Out-String)`,
    "    $code = 0",
    "    if ($LASTEXITCODE) { $code = $LASTEXITCODE }",
    "  } catch {",
    "    $out = $_.Exception.Message",
    "    $code = -1",
    "  }",
    '  Log ("exit=" + $code + " :: " + $out.Trim())',
    "if ($code -eq 0) {",
    `  Log "=== VIGILIA OK ==="`,
    "  $e.ok = $true",
    "  Guardar-Estado $e",
    "  exit 0",
    "}",
    `Log ("intento " + $e.intentos + "/" + ${VIG_INTENTOS} + " fallido; el Programador reintentara en ${VIG_ESPERA_MIN} min")`,
    "exit 0",
    "",
  ].join("\r\n")
}

/** Lanzador tipo script: corre un .ps1 del usuario SIN modelo (puro determinista). */
function ps1Script(o: {
  id: string
  etiqueta: string
  script: string
  log: string
  envFile: string
}): string {
  return [
    "# Jarvis vigilia (script) - generado por jarvis.programar. No editar a mano.",
    '# El script debe terminar con "exit 0" (ok) o "exit 1" (fallo).',
    '$ErrorActionPreference = "Continue"',
    `$log = ${psQuote(o.log)}`,
    "function Log($m) {",
    '  $line = "[" + (Get-Date -Format "yyyy-MM-dd HH:mm:ss") + "] " + $m',
    "  [System.IO.File]::AppendAllText($log, $line + [char]10, (New-Object System.Text.UTF8Encoding($false)))",
    "}",
    telegramHelper(o.envFile),
    `Log "=== vigilia ${o.id} iniciada (script) ==="`,
    '  $out = ""',
    "  $code = -1",
    "  try {",
    `    $out = (& ${psQuote(o.script)} 2>&1 | Out-String)`,
    "    $code = 0",
    "    if ($LASTEXITCODE) { $code = $LASTEXITCODE }",
    "  } catch {",
    "    $out = $_.Exception.Message",
    "    $code = -1",
    "  }",
    'Log ("exit=" + $code + " :: " + $out.Trim())',
    "if ($code -eq 0) {",
    `  Log "=== SCRIPT OK ==="`,
    "} else {",
    `  Log "=== SCRIPT FALLIDO ==="`,
    `  Send-Telegram "Jarvis: la vigilia script ${o.id} (${o.etiqueta}) ha terminado con errores (exit " + $code + "). Revisa jarvis-vigilias/${o.id}.log"`,
    "}",
    "",
  ].join("\r\n")
}

export default Plugin.define({
  id: "jarvis",
  async setup(ctx) {
    const options = (ctx.options ?? {}) as JarvisOptions
    const locationDir = ctx.location?.directory ?? process.cwd()

    /** Orden de resolución del registro de proyectos. */
    const registry = (): ProjectDef[] => {
      const fromOptions = normaliseProjects(options.projects)
      if (fromOptions.length) return fromOptions

      const candidates = [
        process.env.JARVIS_PROJECTS,
        resolve(HERE, "..", "jarvis.projects.json"),
        resolve(locationDir, "jarvis.projects.json"),
        resolve(locationDir, ".opencode", "jarvis.projects.json"),
      ].filter((candidate): candidate is string => !!candidate)

      for (const candidate of candidates) {
        const found = normaliseProjects(parseJsonFile(candidate))
        if (found.length) return found
      }
      return []
    }

    /** Filtra proyectos por id o nombre parcial; error legible si no hay coincidencias. */
    const seleccionar = (
      projects: ProjectDef[],
      proyecto?: string,
    ): { selected: ProjectDef[]; error?: string } => {
      if (!proyecto) return { selected: projects }
      const selected = projects.filter(
        (project) =>
          project.id === proyecto ||
          project.name.toLowerCase().includes(proyecto.toLowerCase()),
      )
      return selected.length
        ? { selected }
        : {
            selected: [],
            error: `Proyecto "${proyecto}" no está enlazado. Enlazados: ${projects
              .map((project) => project.id)
              .join(", ")}`,
          }
    }

    /** Rutas en las que el plugin busca el .env con las credenciales de Telegram. */
    const envFileCandidates = (): string[] =>
      [
        options.envFile,
        process.env.JARVIS_ENV_FILE,
        resolve(HERE, "..", ".env"),
        resolve(locationDir, ".env"),
      ].filter((file): file is string => !!file)

    const credentials = (): { token: string; chat: string } | undefined => {
      const fileEnv = envFileCandidates()
        .map(readEnvFile)
        .reduce((merged, next) => ({ ...merged, ...next }), {} as Record<string, string>)

      const token =
        process.env.TELEGRAM_BOT_TOKEN || process.env.JARVIS_TELEGRAM_BOT_TOKEN || fileEnv.TELEGRAM_BOT_TOKEN
      const chat =
        process.env.TELEGRAM_CHAT_ID || process.env.JARVIS_TELEGRAM_CHAT_ID || fileEnv.TELEGRAM_CHAT_ID

      return token && chat ? { token, chat } : undefined
    }

    /** Diagnóstico para el error de "Telegram no configurado": qué se miró y qué había. */
    const envDiagnostics = (): string => {
      const paths = envFileCandidates().map((file) => {
        const exists = existsSync(file)
        const keys = exists ? Object.keys(readEnvFile(file)).length : 0
        return `  ${exists ? "existe    " : "no existe "} (${keys} claves): ${file}`
      })
      return [
        "Rutas de .env comprobadas:",
        ...paths,
        `process.env: TELEGRAM_BOT_TOKEN=${process.env.TELEGRAM_BOT_TOKEN ? "si" : "no"}, ` +
          `TELEGRAM_CHAT_ID=${process.env.TELEGRAM_CHAT_ID ? "si" : "no"}`,
        `locationDir: ${locationDir}`,
        `HERE (plugin): ${HERE}`,
      ].join("\n")
    }

    // ── Registro de vigilias ────────────────────────────────────────────────
    const vigDir = (): string => {
      const dir = resolve(locationDir, "jarvis-vigilias")
      if (!existsSync(dir)) mkdirSync(dir, { recursive: true })
      return dir
    }

    const vigFile = () => resolve(locationDir, "jarvis.vigilias.json")

    const leerVigilias = (): Vigilia[] => {
      const raw = parseJsonFile(vigFile())
      return Array.isArray(raw) ? (raw as Vigilia[]) : []
    }

    const guardarVigilias = (lista: Vigilia[]): void => {
      writeFileSync(vigFile(), JSON.stringify(lista, null, 2), "utf8")
    }

    /** Estado real a partir de los marcadores del log (fuente de verdad).
     *  Reglas: (1) cancelada manda sobre cualquier log viejo; (2) marcador final
     *  = ejecutada/fallida; (3) sin marcador final, si el log lleva más de la
     *  ventana esperada sin escribirse, el proceso murió → fallida (antes
     *  quedaba "en_curso" para siempre, bug 2026-11-15). */
    const estadoSegunLog = (v: Vigilia): { estado: VigiliaEstado; tail: string } => {
      const cancelada = v.estado === "cancelada"
      const log = v.ps1.replace(/\.ps1$/i, ".log")
      if (!existsSync(log)) return { estado: cancelada ? "cancelada" : "programada", tail: "" }
      const texto = readFileSync(log, "utf8")
      const tail = texto.slice(-1500)
      if (texto.includes("VIGILIA OK") || texto.includes("SCRIPT OK"))
        return { estado: cancelada ? "cancelada" : "ejecutada", tail }
      if (texto.includes("VIGILIA FALLIDA") || texto.includes("SCRIPT FALLIDO"))
        return { estado: cancelada ? "cancelada" : "fallida", tail }
      if (cancelada) return { estado: "cancelada", tail }
      if (texto.includes("iniciada")) {
        const mtime = statSync(log).mtimeMs
        const staleMin = v.tipo === "agente" ? VIG_STALE_AGENTE_MIN : VIG_STALE_SCRIPT_MIN
        if (Date.now() - mtime > staleMin * 60_000) {
          const edad = Math.round((Date.now() - mtime) / 60_000)
          return { estado: "fallida", tail: tail + `\n[interrumpida: sin escritura en el log desde hace ${edad} min]` }
        }
        return { estado: "en_curso", tail }
      }
      return { estado: "programada", tail }
    }

    /** Estado en el Programador de Tareas (cadena localizada; solo informativa). */
    const estadoWindows = async (tarea: string): Promise<string> => {
      try {
        const { stdout } = await runCmd("schtasks.exe", ["/query", "/tn", tarea, "/fo", "csv", "/nh"], {
          windowsHide: true,
        })
        return stdout.trim().split(/\r?\n/)[0] ?? ""
      } catch {
        return "no encontrada"
      }
    }

    // ── Herramientas ────────────────────────────────────────────────────────
    await ctx.tool.transform((editor) => {
      editor.namespace({
        name: "jarvis",
        description: "Orquestación entre los proyectos enlazados con el Jarvis.",
      })

      editor.add({
        name: "estado",
        description:
          "Lee el estado de TODOS los proyectos enlazados con el Jarvis (Trading With IA, Nuestro Hogar, …) y " +
          "devuelve un informe unificado de solo lectura: fase, mercado, posiciones, guardián, tareas pendientes " +
          "y última entrega. Úsala para responder a /jarvis o cuando el usuario pregunte cómo van los proyectos.",
        input: {
          type: "object",
          properties: {
            proyecto: {
              type: "string",
              description: "Filtro opcional: id o nombre parcial de un proyecto (p. ej. \"trading\").",
            },
          },
          additionalProperties: false,
        },
        options: { namespace: "jarvis" },
        execute: async (input, context) => {
          const { proyecto } = input as { proyecto?: string }
          const projects = registry()

          if (!projects.length) {
            return {
              content:
                "El Jarvis no tiene proyectos enlazados.\n\n" +
                "Copia `jarvis.projects.example.json` a `jarvis.projects.json` en la raíz de este proyecto " +
                "(o pásalos como `options.projects` en opencode.json(c)) y ajusta las rutas.\n" +
                "Guía: docs/INSTALACION.md",
            }
          }

          const { selected, error } = seleccionar(projects, proyecto)
          if (error) return { content: error }

          await context.progress({ status: `Leyendo ${selected.length} proyecto(s)` })

          const out: string[] = [
            "# Estado unificado — Jarvis",
            "",
            `_Generado: ${new Date().toISOString()}_`,
            "",
          ]

          for (const project of selected) {
            out.push(`## ${project.name}  ·  \`${project.id}\``, "")

            if (!existsSync(project.path)) {
              out.push(`- ⚠️ Ruta no encontrada: \`${project.path}\``, "")
              continue
            }

            for (const relative of project.files) {
              const absolute = resolve(project.path, relative)

              if (!existsSync(absolute)) {
                out.push(`- \`${relative}\` — no existe`)
                continue
              }

              const stats = statSync(absolute)
              const age = Math.round((Date.now() - stats.mtimeMs) / 60000)
              const stale = age > 240 ? " ⏳" : ""
              out.push(`- \`${relative}\` — modificado hace ${age} min${stale}`)

              const raw = readFileSync(absolute, "utf8")

              if (absolute.toLowerCase().endsWith(".json")) {
                try {
                  const parsed = JSON.parse(raw) as Record<string, unknown>
                  const keys = project.keys ?? Object.keys(parsed).slice(0, 15)
                  const picked: Record<string, unknown> = {}
                  for (const key of keys) if (key in parsed) picked[key] = parsed[key]
                  out.push("```json", JSON.stringify(compact(picked), null, 2), "```")
                } catch {
                  out.push("```json", raw.slice(0, 1200), "```")
                }
              } else {
                const limit = project.lines ?? 40
                const body = raw.split(/\r?\n/).slice(0, limit).join("\n")
                out.push("```markdown", body, "```")
              }
            }
            out.push("")
          }

          return { content: out.join("\n") }
        },
      })

      editor.add({
        name: "salud",
        description:
          "Comprueba la SALUD de los proyectos enlazados (solo existencia y frescura de sus archivos de estado) y " +
          "devuelve un diagnóstico compacto: ✅ sano / ⏳ obsoleto (archivo con más de maxAgeMinutes, por defecto 240) / " +
          "🚨 caído (ruta o archivo ausente), con tabla resumen arriba y detalle debajo. Úsala para /jarvis-salud o " +
          "cuando pidan un diagnóstico rápido del sistema.",
        input: {
          type: "object",
          properties: {
            proyecto: {
              type: "string",
              description: "Filtro opcional: id o nombre parcial de un proyecto (p. ej. \"trading\").",
            },
          },
          additionalProperties: false,
        },
        options: { namespace: "jarvis" },
        execute: async (input, context) => {
          const { proyecto } = input as { proyecto?: string }
          const projects = registry()

          if (!projects.length) {
            return {
              content:
                "El Jarvis no tiene proyectos enlazados: nada que comprobar.\n\n" +
                "Copia `jarvis.projects.example.json` a `jarvis.projects.json` en la raíz de este proyecto " +
                "y ajusta las rutas. Guía: docs/INSTALACION.md",
            }
          }

          const { selected, error } = seleccionar(projects, proyecto)
          if (error) return { content: error }

          await context.progress({ status: `Comprobando salud de ${selected.length} proyecto(s)` })

          const tabla: string[] = []
          const detalle: string[] = []
          let sanos = 0
          let obsoletos = 0
          let caidos = 0

          for (const project of selected) {
            if (!existsSync(project.path)) {
              caidos++
              tabla.push(`| ${project.name} | 🚨 | ruta ausente |`)
              detalle.push(`### ${project.name} — 🚨`, "", `- Ruta no encontrada: \`${project.path}\``, "")
              continue
            }

            const maxAge = project.maxAgeMinutes ?? 240
            const motivos: string[] = []
            let veredicto: "✅" | "⏳" | "🚨" = "✅"
            const lineas: string[] = []

            for (const relative of project.files) {
              const absolute = resolve(project.path, relative)
              if (!existsSync(absolute)) {
                veredicto = "🚨"
                motivos.push(`falta ${relative}`)
                lineas.push(`- \`${relative}\` — 🚨 no existe`)
                continue
              }
              const age = Math.round((Date.now() - statSync(absolute).mtimeMs) / 60000)
              if (age > maxAge) {
                if (veredicto !== "🚨") veredicto = "⏳"
                motivos.push(`${relative}: hace ${age} min (> ${maxAge})`)
                lineas.push(`- \`${relative}\` — ⏳ hace ${age} min (máx ${maxAge})`)
              } else {
                lineas.push(`- \`${relative}\` — ✅ hace ${age} min (máx ${maxAge})`)
              }
            }

            if (veredicto === "✅") sanos++
            else if (veredicto === "⏳") obsoletos++
            else caidos++
            tabla.push(
              `| ${project.name} | ${veredicto} | ${motivos.length ? motivos.join("; ") : `${project.files.length}/${project.files.length} sanos`} |`,
            )
            detalle.push(`### ${project.name} — ${veredicto}`, "", ...lineas, "")
          }

          const global = caidos > 0 ? "🚨" : obsoletos > 0 ? "⏳" : "✅"
          const out = [
            "# Salud — Jarvis",
            "",
            `_Generado: ${new Date().toISOString()}_`,
            "",
            "| Proyecto | Veredicto | Detalle |",
            "|---|---|---|",
            ...tabla,
            "",
            ...detalle,
            `**Veredicto global: ${global}** — sanos ${sanos} · obsoletos ${obsoletos} · caídos ${caidos}`,
            "",
            caidos > 0
              ? "Hay proyectos caídos: si quieres avisar por Telegram, pídelo con `/alerta <texto>` (no se envía solo)."
              : obsoletos > 0
                ? "Archivos obsoletos no son incidencia crítica: pueden esperar al siguiente ciclo del proyecto."
                : "Todo sano: los proyectos enlazados se actualizan dentro de su cadencia esperada.",
          ]
          return { content: out.join("\n") }
        },
      })

      editor.add({
        name: "resumen",
        description:
          "Resumen compacto de una mirada de TODO: una línea por proyecto enlazado (archivo de estado más " +
          "reciente + campos clave) y el estado local del Jarvis (voz, última pasada de salud, incidencias del " +
          "watchdog y vigilias de hoy). Úsala para /jarvis-resumen o para contestar en corto «¿cómo van los " +
          "proyectos?»; para el informe completo usa jarvis_estado.",
        input: {
          type: "object",
          properties: {
            proyecto: {
              type: "string",
              description: "Filtro opcional: id o nombre parcial de un proyecto (p. ej. \"trading\").",
            },
          },
          additionalProperties: false,
        },
        options: { namespace: "jarvis" },
        execute: async (input, context) => {
          const { proyecto } = input as { proyecto?: string }
          const projects = registry()

          if (!projects.length) {
            return {
              content:
                "El Jarvis no tiene proyectos enlazados.\n" +
                "Copia `jarvis.projects.example.json` a `jarvis.projects.json` en la raíz y ajusta las rutas " +
                "(guía: docs/INSTALACION.md).",
            }
          }

          const { selected, error } = seleccionar(projects, proyecto)
          if (error) return { content: error }

          await context.progress({ status: `Resumiendo ${selected.length} proyecto(s)` })

          const now = Date.now()
          const d = new Date(now)
          const pad = (n: number) => String(n).padStart(2, "0")
          const hoy = `${d.getFullYear()}-${pad(d.getMonth() + 1)}-${pad(d.getDate())}`

          const haceTxt = (ms: number): string => {
            const min = Math.round((now - ms) / 60000)
            if (min < 1) return "ahora mismo"
            if (min < 60) return `hace ${min} min`
            const h = Math.round(min / 60)
            if (h < 48) return `hace ${h} h`
            return `hace ${Math.round(h / 24)} d`
          }

          /** Primer archivo existente entre la raíz del kit y el dir de ubicación. */
          const local = (sub: string): string | undefined =>
            [resolve(HERE, "..", sub), resolve(locationDir, sub)].find((f) => existsSync(f))

          /** Escalar a texto (cadenas largas truncadas); null si no es escalar. */
          const escalar = (v: unknown): string | null => {
            if (typeof v === "string") return v.length > 48 ? v.slice(0, 45) + "…" : v
            if (typeof v === "number" || typeof v === "boolean") return String(v)
            return null
          }

          const out: string[] = [
            `# Resumen — Jarvis (${pad(d.getUTCHours())}:${pad(d.getUTCMinutes())} UTC)`,
            "",
            "**Proyectos**",
          ]

          for (const project of selected) {
            if (!existsSync(project.path)) {
              out.push(`- ${project.name}: 🚨 ruta ausente`)
              continue
            }

            let mejor: { abs: string; mtime: number } | undefined
            for (const relative of project.files) {
              const abs = resolve(project.path, relative)
              if (!existsSync(abs)) continue
              const mtime = statSync(abs).mtimeMs
              if (!mejor || mtime > mejor.mtime) mejor = { abs, mtime }
            }
            if (!mejor) {
              out.push(`- ${project.name}: 🚨 sin archivos de estado`)
              continue
            }

            // Del JSON más reciente: escalares primero, luego arrays (longitud),
            // luego objetos (2 subcampos); 4 como máximo para que quepa en una línea.
            let detalle = ""
            if (mejor.abs.toLowerCase().endsWith(".json")) {
              try {
                const parsed = JSON.parse(readFileSync(mejor.abs, "utf8")) as Record<string, unknown>
                const keys = project.keys ?? Object.keys(parsed).slice(0, 8)
                const candidatos: { prioridad: number; texto: string }[] = []
                for (const key of keys) {
                  if (!(key in parsed)) continue
                  const v = parsed[key]
                  const s = escalar(v)
                  if (s !== null) {
                    candidatos.push({ prioridad: 0, texto: `${key}=${s}` })
                    continue
                  }
                  if (Array.isArray(v)) {
                    candidatos.push({ prioridad: 1, texto: `${key}=${v.length}` })
                    continue
                  }
                  if (v && typeof v === "object") {
                    const subs = Object.entries(v as Record<string, unknown>)
                      .map(([sk, sv]) => ({ sk, s: escalar(sv) }))
                      .filter((x) => x.s !== null)
                      .slice(0, 2)
                    if (subs.length) {
                      candidatos.push({
                        prioridad: 2,
                        texto: subs.map((x) => `${key}.${x.sk}=${x.s}`).join(", "),
                      })
                    }
                  }
                }
                candidatos.sort((a, b) => a.prioridad - b.prioridad)
                const picked = candidatos.slice(0, 4).map((c) => c.texto)
                if (picked.length) detalle = " — " + picked.join(", ")
              } catch {
                /* sin detalle */
              }
            }
            out.push(`- ${project.name}: ${haceTxt(mejor.mtime)} (${basename(mejor.abs)})${detalle}`)
          }

          out.push("", "**Jarvis**")

          const logVoz = local("voz/jarvis-voz.log")
          if (!logVoz) {
            out.push("- Voz: 🚨 sin voz/jarvis-voz.log")
          } else {
            const edad = now - statSync(logVoz).mtimeMs
            if (edad <= 180_000) out.push(`- Voz: ✅ escribiendo hace ${Math.max(1, Math.round(edad / 1000))} s`)
            else if (edad <= 600_000) out.push(`- Voz: ⏳ log hace ${Math.round(edad / 60000)} min`)
            else out.push(`- Voz: 🚨 log sin escribir desde ${Math.round(edad / 60000)} min`)
          }

          let saludTxt = "sin datos (falta scripts/salud.log)"
          const saludLog = local("scripts/salud.log")
          if (saludLog) {
            const lineas = readFileSync(saludLog, "utf8").split(/\r?\n/).filter((l) => l.trim())
            const ult = lineas[lineas.length - 1] ?? ""
            saludTxt = ult.includes("FALLOS") ? `⚠️ ${ult}` : `✅ ${ult}`
          }
          out.push(`- Salud: ${saludTxt}`)

          let incHoy = 0
          const wdLog = local("voz/watchdog-voz.log")
          if (wdLog) {
            incHoy = readFileSync(wdLog, "utf8")
              .split(/\r?\n/)
              .filter(
                (l) =>
                  l.startsWith(`[${hoy}]`) &&
                  /(CAIDO|COLGADO|RELANZADO|ULTIMO RESULTADO)/.test(l),
              ).length
          }

          const conteo: Partial<Record<VigiliaEstado, number>> = {}
          for (const v of leerVigilias()) {
            if (!v.cuando.startsWith(hoy)) continue
            const est = estadoSegunLog(v).estado
            conteo[est] = (conteo[est] ?? 0) + 1
          }
          const uno: Record<string, [string, string]> = {
            ejecutada: ["ejecutada", "ejecutadas"],
            fallida: ["fallida", "fallidas"],
            en_curso: ["en curso", "en curso"],
            programada: ["programada", "programadas"],
            cancelada: ["cancelada", "canceladas"],
          }
          const partes = (Object.keys(uno) as VigiliaEstado[])
            .filter((k) => conteo[k])
            .map((k) => {
              const n = conteo[k]!
              return `${n} ${n === 1 ? uno[k][0] : uno[k][1]}`
            })
          const vigTxt = partes.length ? partes.join(", ") : "ninguna hoy"
          out.push(`- Watchdog hoy: ${incHoy} incidencia(s) · Vigilias hoy: ${vigTxt}`)

          return { content: out.join("\n") }
        },
      })

      editor.add({
        name: "alerta",
        description:
          "Envía una alerta corta a Telegram. Úsala cuando el usuario pida avisar de algo, o cuando detectes " +
          "una incidencia en un proyecto enlazado (posición sin stop, render caído, tarea pendiente urgente).",
        input: {
          type: "object",
          properties: {
            mensaje: { type: "string", description: "Texto del aviso. Nunca incluyas el signo $; escribe los importes como 55,80 USD." },
            nivel: { type: "string", enum: ["info", "aviso", "critico"], description: "Gravedad. Por defecto info." },
          },
          required: ["mensaje"],
          additionalProperties: false,
        },
        options: { namespace: "jarvis" },
        execute: async (input) => {
          const { mensaje, nivel = "info" } = input as { mensaje: string; nivel?: string }
          const cred = credentials()

          if (!cred) {
            return {
              content:
                "Telegram no está configurado. Faltan TELEGRAM_BOT_TOKEN y TELEGRAM_CHAT_ID " +
                "(en process.env o en un .env — ver docs/TELEGRAM.md). El mensaje NO se ha enviado.\n\n" +
                envDiagnostics(),
            }
          }

          const badge = LEVEL_BADGE[nivel] ?? LEVEL_BADGE.info
          const text = `${badge} *Jarvis*\n${mensaje.replace(/([_*[\]()~`>#+\-=|{}.!\\])/g, "\\$1")}`

          try {
            const response = await fetch(`https://api.telegram.org/bot${cred.token}/sendMessage`, {
              method: "POST",
              headers: { "content-type": "application/json" },
              body: JSON.stringify({
                chat_id: cred.chat,
                text,
                parse_mode: "MarkdownV2",
                disable_web_page_preview: true,
              }),
            })
            const body = (await response.json()) as { ok?: boolean; description?: string }
            if (!response.ok || !body.ok) {
              return { content: `Telegram rechazó el envío (${response.status}): ${body.description ?? "sin detalle"}` }
            }
            return { content: `Alerta enviada a Telegram (${nivel}).` }
          } catch (error) {
            return { content: `No se pudo enviar la alerta: ${(error as Error).message}` }
          }
        },
      })

      editor.add({
        name: "programar",
        description:
          "Programa una VIGILIA en el Programador de Tareas de Windows: despierta al Jarvis a una hora concreta " +
          "aunque el servidor de OpenCode se reinicie o el PC duerma (si la hora se pierde en suspensión, se " +
          "ejecuta al reanudar). Tipos: 'agente' (ejecuta una instrucción con el agente jarvis vía opencode run, " +
          "reintentando hasta 12 veces/3 h si la cuota gratis está agotada) o 'script' (ejecuta un .ps1 tuyo, sin " +
          "modelo, para pasos deterministas; debe terminar con exit 0/1). Úsala cuando el usuario pida 'despierta " +
          "a las X', 'programa que mañana hagas X', 'avísame en 30 min de X'. Todo queda registrado en " +
          "jarvis.vigilias.json.",
        input: {
          type: "object",
          properties: {
            cuando: {
              type: "string",
              description: "ISO local (2026-11-16T13:16) o retraso (+30m, +2h).",
            },
            tipo: {
              type: "string",
              enum: ["agente", "script"],
              description: "Por defecto 'agente'.",
            },
            instruccion: {
              type: "string",
              description: "Tipo agente: qué debe hacer el agente al despertar (una tarea concreta y autocontenida).",
            },
            script: {
              type: "string",
              description: "Tipo script: ruta del .ps1 a ejecutar (absoluta o relativa a la raíz del proyecto).",
            },
            etiqueta: {
              type: "string",
              description: "Nombre corto para el listado (p. ej. 'lunes sombra').",
            },
          },
          required: ["cuando"],
          additionalProperties: false,
        },
        options: { namespace: "jarvis" },
        execute: async (input, context) => {
          const { cuando, tipo = "agente", instruccion, script, etiqueta } = input as {
            cuando: string
            tipo?: VigiliaTipo
            instruccion?: string
            script?: string
            etiqueta?: string
          }

          const { when, error } = parseCuando(cuando)
          if (error || !when) return { content: error ?? "Fecha no válida." }
          if (when.getTime() < Date.now() - 60_000) {
            return { content: `Esa hora ya pasó (${localIso(when)}). Dime otra.` }
          }
          if (tipo === "agente" && !instruccion?.trim()) {
            return { content: "Falta `instruccion`: qué debe hacer el agente al despertar." }
          }
          if (tipo === "script" && !script?.trim()) {
            return { content: "Falta `script`: ruta del .ps1 a ejecutar (con exit 0 / exit 1 al final)." }
          }

          const cli = tipo === "agente" ? descubrirCliOpencode() : undefined
          if (tipo === "agente" && !cli) {
            return {
              content:
                "No encuentro opencode-cli.exe (ai.opencode.desktop). Sin él no puedo despertar al agente: " +
                "usa tipo 'script' o reinstala OpenCode.",
            }
          }

          let scriptAbs: string | undefined
          if (tipo === "script") {
            scriptAbs = resolve(locationDir, script!)
            if (!existsSync(scriptAbs)) return { content: `No existe el script: ${scriptAbs}` }
          }

          const dir = vigDir()
          const id = `vig-${localIso(when).replace(/[:T]/g, "-")}-${Math.random().toString(16).slice(2, 6)}`
          const tarea = `JarvisVigilia_${id}`
          const ps1 = resolve(dir, `${id}.ps1`)
          const log = resolve(dir, `${id}.log`)
          const xmlPath = resolve(dir, `${id}.xml`)
          const vbs = resolve(dir, "lanzar-oculto.vbs")
          const txt = resolve(dir, `${id}.txt`)
          const estadoFile = resolve(dir, `${id}.estado.json`)
          const nombre = etiqueta?.trim() || id
          const envFile =
            [resolve(locationDir, ".env"), resolve(HERE, "..", ".env")].find((f) => existsSync(f)) ??
            resolve(locationDir, ".env")

          await context.progress({ status: `Preparando vigilia ${id}` })

          if (tipo === "agente") {
            writeFileSync(
              txt,
              [
                `Vigilia programada (id: ${id}; etiqueta: ${nombre}; hora local: ${localIso(when)}).`,
                "",
                "Eres el agente jarvis despertado por el Programador de Tareas de Windows. Ejecuta esta instruccion:",
                "",
                instruccion!.trim(),
                "",
                "Al terminar, avisa del resultado con la herramienta jarvis_alerta (nivel info; aviso si algo fallo).",
                "No inventes datos: todo lo que afirmes debe salir de los archivos o de lo que hayas comprobado.",
                "",
              ].join("\r\n"),
              "utf8",
            )
            writeFileSync(
              ps1,
              ps1Agente({ id, etiqueta: nombre, cli: cli!, modelo: MODELO_POR_DEFECTO, workdir: locationDir, log, txt, envFile, estado: estadoFile }),
              "utf8",
            )
          } else {
            writeFileSync(
              ps1,
              ps1Script({ id, etiqueta: nombre, script: scriptAbs!, log, envFile }),
              "utf8",
            )
          }

          writeFileSync(vbs, vbsLanzador(), "utf8")

          writeFileSync(
            xmlPath,
            "\uFEFF" +
              taskXml({
                desc: `Jarvis: ${nombre}`,
                start: when,
                ps1,
                vbs,
                workdir: locationDir,
                ...(tipo === "agente"
                  ? { repiteMin: VIG_ESPERA_MIN, duraMin: VIG_ESPERA_MIN * VIG_INTENTOS }
                  : {}),
              }),
            "utf16le",
          )

          await context.progress({ status: "Creando la tarea en el Programador de Tareas" })
          try {
            await runCmd("schtasks.exe", ["/create", "/tn", tarea, "/xml", xmlPath, "/f"], {
              windowsHide: true,
            })
          } catch (err) {
            const detalle = (err as { stderr?: string; message?: string }).stderr || (err as Error).message
            return { content: `schtasks ha fallado al crear la tarea:\n\n${detalle}` }
          }

          const vigilia: Vigilia = {
            id,
            etiqueta: nombre,
            tipo,
            cuando: localIso(when),
            estado: "programada",
            tarea,
            creada: new Date().toISOString(),
            ps1,
            ...(tipo === "script" ? { script: scriptAbs } : { instruccion: instruccion!.trim(), modelo: MODELO_POR_DEFECTO }),
          }
          const lista = leerVigilias()
          lista.push(vigilia)
          guardarVigilias(lista)

          const rel = Math.round((when.getTime() - Date.now()) / 60000)
          return {
            content: [
              `✅ **Vigilia programada** — \`${id}\``,
              "",
              `- **Etiqueta:** ${nombre}`,
              `- **Cuándo:** ${localIso(when)} (local, en ${rel} min)`,
              `- **Tipo:** ${tipo === "agente" ? `agente — hasta ${VIG_INTENTOS} intentos, 1 cada ${VIG_ESPERA_MIN} min (tarea repetida; contador en .estado.json, sobrevive a suspensiones)` : "script — sin modelo, determinista"}`,
              `- **Tarea:** \`${tarea}\` (Programador de Tareas de Windows; sobrevive a reinicios y suspensión)`,
              `- **Log:** \`jarvis-vigilias/${id}.log\``,
              "",
              "Compruébala con `jarvis_vigilias`; bórrala con `jarvis_desprogramar` (id).",
            ].join("\n"),
          }
        },
      })

      editor.add({
        name: "vigilias",
        description:
          "Lista las VIGILIAS programadas (tareas de Windows) con su estado real según el log: programada / " +
          "en_curso / ejecutada / fallida / cancelada, más el estado del Programador y las últimas líneas de su " +
          "log. Úsala cuando pregunten por las vigilias o antes de programar otra para no duplicar.",
        input: {
          type: "object",
          properties: {},
          additionalProperties: false,
        },
        options: { namespace: "jarvis" },
        execute: async (_input, context) => {
          const lista = leerVigilias()
          if (!lista.length) {
            return {
              content:
                "No hay vigilias programadas.\n\nCrea una con `jarvis_programar` (tipo 'agente' o 'script').",
            }
          }

          await context.progress({ status: `Revisando ${lista.length} vigilia(s)` })

          let huboCambios = false
          const filas: string[] = []
          const detalle: string[] = []

          for (const v of lista) {
            const { estado, tail } = estadoSegunLog(v)
            if (estado !== v.estado) {
              v.estado = estado
              huboCambios = true
            }
            filas.push(
              `| \`${v.id}\` | ${v.etiqueta} | ${v.cuando} | ${v.tipo} | ${estadoEmoji(estado)} ${estado} |`,
            )
            const win = v.estado === "cancelada" ? "cancelada" : await estadoWindows(v.tarea)
            detalle.push(
              `### \`${v.id}\` — ${v.etiqueta} · ${estadoEmoji(estado)} ${estado}`,
              "",
              `- Programada: ${v.cuando} · tipo ${v.tipo} · creada ${v.creada}`,
              `- Tarea: \`${v.tarea}\` — Programador: ${win}`,
              tail
                ? "```text\n" + tail.split(/\r?\n/).slice(-8).join("\n") + "\n```"
                : "- sin log todavía (la tarea aún no ha corrido)",
              "",
            )
          }
          if (huboCambios) guardarVigilias(lista)

          return {
            content: [
              "# Vigilias — Jarvis",
              "",
              `_Generado: ${new Date().toISOString()}_`,
              "",
              "| id | etiqueta | cuándo | tipo | estado |",
              "|---|---|---|---|---|",
              ...filas,
              "",
              ...detalle.slice(0, 30),
            ].join("\n"),
          }
        },
      })

      editor.add({
        name: "desprogramar",
        description:
          "Cancela una vigilia programada: borra su tarea del Programador de Tareas de Windows y la marca " +
          "como cancelada en jarvis.vigilias.json. Acepta el id (vig-…) o la etiqueta. Úsala cuando el " +
          "usuario cancele algo que había programado.",
        input: {
          type: "object",
          properties: {
            id: { type: "string", description: "Id (vig-…) o etiqueta de la vigilia a cancelar." },
          },
          required: ["id"],
          additionalProperties: false,
        },
        options: { namespace: "jarvis" },
        execute: async (input) => {
          const { id } = input as { id: string }
          const lista = leerVigilias()
          const v = lista.find((x) => x.id === id || x.etiqueta.toLowerCase() === id.toLowerCase())
          if (!v) {
            return {
              content:
                `No hay ninguna vigilia con id o etiqueta "${id}".\n\n` +
                (lista.length ? "Existentes: " + lista.map((x) => `${x.id} (${x.etiqueta})`).join(", ") : ""),
            }
          }

          try {
            await runCmd("schtasks.exe", ["/delete", "/tn", v.tarea, "/f"], { windowsHide: true })
          } catch {
            // La tarea puede no existir ya; seguimos marcándola cancelada.
          }
          v.estado = "cancelada"
          guardarVigilias(lista)

          return { content: `🗑️ Vigilia \`${v.id}\` (${v.etiqueta}) cancelada: tarea ${v.tarea} eliminada.` }
        },
      })
    })

    // ── Comandos ────────────────────────────────────────────────────────────
    await ctx.command.transform((editor) => {
      editor.add({
        name: "jarvis",
        description: "Parte de estado unificado de todos los proyectos enlazados con el Jarvis",
        execute: async ({ sessionID, prompt, delivery }) => {
          await ctx.session.prompt({
            ...prompt,
            sessionID,
            delivery,
            text: [
              "Muestra el **parte de estado unificado** usando la herramienta `jarvis_estado`.",
              "",
              "Reglas:",
              "- **Solo lectura**: no modifiques, crees ni borres nada en ningún proyecto.",
              "- Estructura de la respuesta: (1) una línea por proyecto con su estado actual,",
              "  (2) alertas o desajustes detectados, (3) qué harías a continuación.",
              "- Si un archivo está desactualizado (>4 h) o falta, dilo explícitamente.",
              "",
              "--- Petición original del usuario ---",
              prompt.text || "(sin texto adicional)",
            ].join("\n"),
          })
        },
      })

      editor.add({
        name: "jarvis-salud",
        description: "Diagnóstico rápido de salud de todos los proyectos enlazados (solo lectura)",
        execute: async ({ sessionID, prompt, delivery }) => {
          await ctx.session.prompt({
            ...prompt,
            sessionID,
            delivery,
            text: [
              "Comprueba la salud de TODOS los proyectos enlazados con la herramienta `jarvis_salud` (sin filtro).",
              "",
              "Reglas:",
              "- **Solo lectura**: no modifiques, crees ni borres nada; la herramienta solo lee archivos de estado.",
              "- Estructura de la respuesta: (1) tabla resumen proyecto → veredicto (✅ sano / ⏳ obsoleto / 🚨 caído),",
              "  (2) detalle de lo que falla y por qué (ruta ausente, archivo con más de su maxAgeMinutes),",
              "  (3) si hay 🚨, sugiere `/alerta <texto>` pero NO envíes la alerta sin que el usuario lo pida.",
              "- Un archivo obsoleto NO es incidencia crítica si su proyecto puede estar fuera de su horario;",
              "  dilo con calma y no asumas fallo.",
              "",
              "--- Petición original del usuario ---",
              prompt.text || "(sin texto adicional)",
            ].join("\n"),
          })
        },
      })

      editor.add({
        name: "jarvis-resumen",
        description: "Resumen corto de una mirada: proyectos enlazados + voz/salud/vigilias del Jarvis (solo lectura)",
        execute: async ({ sessionID, prompt, delivery }) => {
          await ctx.session.prompt({
            ...prompt,
            sessionID,
            delivery,
            text: [
              "Resume en pocas líneas el estado general con la herramienta `jarvis_resumen`.",
              "",
              "Reglas:",
              "- **Solo lectura**: no modifiques, crees ni borres nada en ningún proyecto.",
              "- Devuelve un resumen MUY corto: una línea por proyecto y una línea de infraestructura",
              "  del Jarvis (voz, salud, watchdog y vigilias). Máximo 8 líneas; sin tablas ni bloques de código.",
              "- Si la salud reporta FALLOS, añade al final exactamente esos fallos en una línea",
              "  (NO envíes alertas ni toques nada: solo informa).",
              "",
              "--- Petición original del usuario ---",
              prompt.text || "(sin texto adicional)",
            ].join("\n"),
          })
        },
      })

      editor.add({
        name: "alerta",
        description: "Envía una alerta a Telegram — uso: /alerta <mensaje>",
        execute: async ({ sessionID, prompt, delivery }) => {
          await ctx.session.prompt({
            ...prompt,
            sessionID,
            delivery,
            text: [
              "Envía a Telegram el mensaje indicado por el usuario con la herramienta `jarvis_alerta`.",
              "Si el usuario no indicó texto, pídeselo antes de enviar nada.",
              "Usa nivel `critico` solo si hay riesgo real (dinero, seguridad, pérdida de datos).",
              "",
              "--- Petición original del usuario ---",
              prompt.text || "(sin texto adicional)",
            ].join("\n"),
          })
        },
      })
    })
  },
})
