# Jarvis — cerebro unificador para OpenCode

Capa que mantiene coherentes tus proyectos: **lee** el estado de todos ellos,
lo resume en un solo parte y **avisa** cuando algo se desvía.

Hoy enlaza:

| id | Proyecto | Estado que lee |
|---|---|---|
| `trading` | Trading With IA | `trading/estado.json`, `guardian-estado.json`, `parametros.json` |
| `hogar` | Nuestro Hogar | notas de entrega del boceto + plan de rodaje |

## Qué obtienes

| Comando / herramienta | Qué hace |
|---|---|
| `/jarvis` | Parte de estado unificado de todos los proyectos (solo lectura) |
| `jarvis_estado` | La herramienta que lo alimenta — acepta `proyecto` para filtrar |
| `/alerta <texto>` → `jarvis_alerta` | Envía un aviso a Telegram (`info` · `aviso` · `critico`) |
| `/jarvis-salud` → `jarvis_salud` | Diagnóstico de salud (frescura de los archivos de estado) de todos los proyectos — ✅ / ⏳ / 🚨, solo lectura. Incluye **chequeo diario de modelos** (voz + sesión: que sigan en el catálogo de OpenCode, cache 24 h — caso `beam-free` del 02-12) |
| `jarvis_resumen` / `/jarvis-resumen` | Resumen de una mirada: una línea por proyecto + voz, salud, watchdog y vigilias de hoy (solo lectura) |
| `JarvisSalud` (tarea) | Cada 15 min: chequeo unificado (voz, MT5 en ventana, vigilias de hoy, disco) — Telegram **solo en fallo** |
| `JarvisHistorial` (tarea) | Cada día 17:40: snapshot a `historial/historial.jsonl` + **informe semanal por Telegram los domingos** |
| `jarvis_programar` | Programa una **vigilia** en el Programador de Tareas de Windows (tipo `agente` o `script`) — sobrevive a reinicios y suspensión del PC; las tipo `agente` reintentan 1× cada 15 min (3 h) con el contador en `.estado.json`, así que una suspensión no pierde el progreso |
| `jarvis_vigilias` | Lista las vigilias con su estado real (programada · en_curso · ejecutada · fallida —incluidas las interrumpidas por proceso muerto— · cancelada) + últimas líneas de su log |
| `jarvis_desprogramar` | Cancela una vigilia (borra la tarea de Windows) |
| Agente `jarvis` | Orquestador primario, permisos de solo lectura |
| Skill `jarvis` | Qué lee de cada proyecto y qué señales obligan a `⚠️` |

> **Sin ventanas**: todas las tareas (voz, watchdog, salud, historial y vigilias) arrancan por la **ruta VBS** (`wscript.exe //B …lanzar-oculto.vbs`), así que ningún PowerShell se asoma ni parpadea — mismo patrón que Trading With IA.

## Estado

Todo está **probado y funcionando** en local con OpenCode **v2.0.26**:

- ✅ Plugin carga desde directorio y registra `jarvis.estado` / `jarvis.alerta`
- ✅ Agente `jarvis` descubierto (`default_agent` activo)
- ✅ Skill `jarvis` descubierto
- ✅ `jarvis_estado` devuelve datos en vivo de los dos proyectos
- ✅ Catálogo HTTP de skills generado (`docs/skills/`)
- ✅ `sync.ps1 -DryRun` resuelve bien el destino
- ✅ **Publicado**: <https://github.com/FreedomStrik10/jarvis-kit> (rama `main`)
- ✅ **Pages activo**: `https://freedomstrik10.github.io/jarvis-kit/skills/` → HTTP 200 (`.md` incluido, con `.nojekyll`)
- ✅ **Trading With IA enlazado** — plugin por `github:`, skill por Pages, agente sincronizado, `jarvis_estado` probado en vivo (régimen BAJISTA, 0 posiciones)
- ✅ **Nuestro Hogar enlazado** — mismo camino, `opencode.json` creado desde cero, filtro `proyecto: "hogar"` probado
- ✅ **Telegram activo** — `jarvis.alerta` enviado y entregado al chat del bot de Trading
- ✅ **Agente `qa` habilitado** — el bot de Telegram de Trading consulta el estado unificado en solo lectura (`execute` + `jarvis*estado` en allow, `jarvis*alerta` en deny)
- ✅ **Micro revalidado (2026-11-24)** — la lista de micrófonos se renumera al conectar BT y el índice del config apuntaba a un endpoint muerto (abre pero no entrega bloques) → cerebro sordo y watchdog relanzando cada 15 min (44 ciclos). Ahora `Oidos` prueba una **cadena de candidatos** (nombre → índice → default → barrido de 16 kHz) y cada uno tiene que abrir **Y** entregar señal real (RMS ≥ 5 en crudo); si ninguno pasa, sale con error claro. Config con `"nombre_entrada": "microfones 3"` + `"dispositivo_entrada": 20`. Heartbeat de 15 s también en el camino sin bloques, y salida a los 30 s para que el watchdog revalide.
- ✅ **Fallback en caliente (2026-11-30)** — si el micro muere a mitad de sesión (BT que se cae solo), a los 5 s y 15 s sin bloques el cerebro re-pasa la cadena de candidatos **sin expulsarse**: si el endpoint BT desaparece, la validación lo descarta y toca el portátil, re-mide el ruido de la habitación y sigue (`micro RECUPERADO en caliente`). La salida a los 30 s queda como último recurso si la cadena entera falla 2×. Probado en vivo: reintento 0,2 s, RMS 1015 en el micro nuevo. Watchdog a **5 min** (fix 2026-11-27, antes 15) como red de seguridad.

## Estructura

```
opencode.json               → default_agent: jarvis + carga del plugin
package.json                → paquete instalable desde git
src/index.ts                → EL PLUGIN: herramientas + comandos
.opencode/agents/jarvis.md  → agente orquestador (puente local, ver docs/CLOUD.md)
.opencode/skills/jarvis/    → skill (fuente de verdad)
jarvis.projects.json        → registro de proyectos  ⚠ NO se sube (gitignored)
jarvis.projects.example.json→ plantilla del registro
config/                     → fragmentos copiables a otros proyectos
scripts/build-catalog.ps1   → genera docs/skills/ (catálogo HTTP)
scripts/sync.ps1            → baja los agents a otro proyecto
docs/                       → guías + catálogo servido por GitHub Pages
```

## Arranque rápido

```powershell
# 1. El registro de proyectos (una sola vez, no se sube a git)
Copy-Item jarvis.projects.example.json jarvis.projects.json
#    → ajusta las rutas a tu máquina

# 2. Abrir OpenCode aquí y preguntar
/jarvis
```

## Documentación

- **[docs/CLOUD.md](docs/CLOUD.md)** — qué vive en la nube, qué no, y **por qué** (tu pregunta original)
- **[docs/INSTALACION.md](docs/INSTALACION.md)** — cómo consumir el Jarvis desde otro proyecto
- **[docs/GITHUB.md](docs/GITHUB.md)** — autenticar y hacer push (esta máquina aún no está conectada)
- **[docs/TELEGRAM.md](docs/TELEGRAM.md)** — configurar las alertas

## Licencia

MIT
