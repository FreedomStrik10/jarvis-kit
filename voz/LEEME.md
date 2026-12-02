# Jarvis Voz — el Jarvis de Tony Stark

Asistente por voz que escucha su nombre, piensa con el agente `jarvis` de
OpenCode y contesta en voz alta. Bucle conversacional continuo: dices
"Jarvis", te oye, responde y vuelve a escucharte. Todo local y gratis.

    oídos      -> faster-whisper (transcripcion a texto, en local)
    despertar  -> openwakeword, modelo "hey_jarvis" (solo reacciona a tu palabra)
    cerebro    -> opencode run --agent jarvis (sesion persistente = memoria)
    boca       -> edge-tts (voz neural gratis) + ffplay

## Requisitos

- Windows con altavoces y microfono (ya los tienes).
- `uv` (lo tienes en `C:\Users\adria\.local\bin\uv.exe`).
- `ffplay` de ffmpeg (ya instalado).
- OpenCode CLI (ya instalado).

## Arranque

    powershell -NoProfile -ExecutionPolicy Bypass -File voz\iniciar-jarvis.ps1

La primera vez descarga los modelos (whisper + wakeword), tarda un poco.
Luego di **"Jarvis"** y espera el tono: habla con normalidad. Al callarte
unos 0,7 s, procesa y te contesta.

### Probar que te oye (sin meterse en el bucle)

    powershell -NoProfile -ExecutionPolicy Bypass -File voz\iniciar-jarvis.ps1 -PruebaDespertar

Mide el ruido de la habitacion y te muestra en pantalla, en directo, la
puntuacion del despertador mientras dices "Jarvis" (10 s). Si no llega al
umbral, baja `umbral_despertar` en `config-voz.json` (prueba 0.35).

### Si despierta pero dice "no se ha oido nada" (fix 2026-11-15)

- `ganancia_micro` (config-voz.json): amplifica la entrada antes de todo
  (whisper necesita niveles normales; este array capta muy bajo). Prueba 8-14.
- `umbral_voz_mult` / `umbral_voz_min`: cuánto por encima del ruido de fondo
  hay que hablar para empezar a grabar (2,5 x base, minimo 500).

### Si el arranque muere con "Invalid device" (fix 2026-11-19)

La lista de micros **se renumera** al conectar auriculares BT (Nothing Ear /
JBL FREE II): el índice de `dispositivo_entrada` en `config-voz.json` dejó de
apuntar al micro de 16 kHz y PortAudio devolvía `-9996`, tumbo el cerebro al
arrancar. Arreglado en dos capas:

- `jarvis_voz.py` reintenta con el default de Windows si el índice no abre.
- Si vuelve a pasar: mira `voz/jarvis-voz.log` (`micro: usando el dispositivo
  [N] ...`), comprueba con `uv run --python 3.12` un `sd.query_devices()` y
  pon en el config el índice de «Conjunto de microfonos 3/4» a 16 kHz.

El cerebro vive en la tarea programada **JarvisVoz** (arranca al iniciar
sesión; `Start-ScheduledTask -TaskName JarvisVoz` para lanzarla a mano).

### Watchdog (fix 2026-11-20)

El cerebro puede morir o quedarse colgado **sin avisar** (el 20-11 a las
12:59 una tormenta de mantenimiento de Windows —Update + Office +Defender—
lo dejó bloqueado en la lectura de audio: proceso vivo, CPU 0, sin escribir).
Por eso corre la tarea **JarvisVozWatchdog** (cada **5 min** — fix
2026-11-27, antes 15 — + al iniciar sesión), que:

1. comprueba que hay un proceso `jarvis_voz` **y** que `jarvis-voz.log` se
   escribe (el cerebro anota `escuchando...` cada ~15 s);
2. si el log está viejo, espera 40 s y vuelve a mirar (**dos muestras**: así
   un PC que acaba de despertar de suspensión no provoca un relanzado en
   falso);
3. si está confirmado muerto/colgado, corta la tarea, mata los python
   huérfanos (`Stop-ScheduledTask` NO los mata — el 20-11 quedaron dos
   cerebros a la vez) y relanza por `JarvisVoz`, exigiendo una escritura
   **posterior** al relanzado.

Todo queda en `voz/watchdog-voz.log` (solo anota incidencias). Si la voz
está caída y el watchdog no la levanta en 5 min, mira ese log: dirá por
qué. Script: `voz/watchdog-voz.ps1` (prueba manual con `-File`).

### Micro que muere a mitad: fallback en caliente (fix 2026-11-30)

Antes, si el micro dejaba de entregar bloques (el caso real: el auricular
Bluetooth Nothing Ear que se desconecta solo), el cerebro aguantaba 30 s y
**se expulsaba** para que el watchdog lo relanzara y revalidara — medio
minuto sordo y un ciclo de muerte/relanzado en el log.

Ahora, a los **5 s** y a los **15 s** sin bloques, `Oidos.reintentar()`
vuelve a pasar la cadena de candidatos **en caliente** (nombre → índice →
default → barrido) con la misma validación de señal real: si el endpoint
BT desapareció o está en silencio digital, la validación lo descarta y
toca el siguiente — el micro del portátil suele estar ahí. Si algún
candidato pasa, el cerebro **sigue escuchando sin reiniciar** y re-mide el
ruido de la habitación (el piso del portátil y el del BT no son el mismo:
con el umbral viejo, «no se ha oído nada» o falsos).

La expulsión a los 30 s queda como **último recurso**: si la cadena
entera falla dos veces, sale con error y el watchdog revalide, igual que
antes. En el log verás `micro RECUPERADO en caliente` cuando funcione.

### Forensis del asesino (fix 2026-11-21)

El watchdog ahora deja rastro de la **causa** de cada muerte:

- `voz/watchdog-voz.codigo` — el `LastTaskResult` de la tarea `JarvisVoz`.
  Solo se reescribe si el código **cambia**, y los sanos (0, 267008,
  267009) no se registran en el log. Así la próxima vez que maten al
  cerebro tendremos **hora exacta y código** (p. ej. `0xC000013A`).
- Al detectar una muerte, `Dump-Forense` vuelca a `watchdog-voz.log` las
  últimas 30 min de `query session` + eventos de
  `TerminalServices-LocalSessionManager/Operational` y
  `RemoteConnectionManager` — es la correlación RDP→muerte que falta.

(La bitácora `Task Scheduler/Operational` sigue **apagada**: habilitarla
exige admin — `wevtutil sl ... /e:true` da Access Denied en esta máquina.)

### Rotación del log (fix 2026-11-21)

- **`jarvis-voz.log`** lo escribe el propio cerebro (`jarvis_voz.py`):
  líneas con timestamp `[YYYY-MM-DD HH:MM:SS]`, rotación automática a
  `jarvis-voz.log.1` al llegar a **5 MB**, UTF-8 sin BOM, bloqueado con
  lock entre escrituras. El antiguo volcado mixto (UTF-16 de PowerShell)
  está archivado en `.1` por si acaso.
- **`jarvis-voz.consola.log`** recibe lo que antes iba a `jarvis-voz.log`
  por redirección de la tarea (`*>>`): ruido de `uv` y tracebacks. Ese
  descriptor queda abierto toda la sesión, por eso **nadie puede rotarlo
  mientras corre**: se recorta en el arranque (`iniciar-jarvis.ps1`),
  cuando el de la sesión anterior ya está cerrado.

### Autochequeo (no usa microfono ni manda a Telegram)

    powershell -NoProfile -ExecutionPolicy Bypass -File voz\iniciar-jarvis.ps1 -SelfTest

## Modo repliegue (estilo Stark)

Di **"modo repliegue"** para que hable poco (frases curtas). Di **"modo
normal"** para volver a respuestas completas. El estado vive en
`voz/estado-voz.json`.

## Salir

Di **"jarvis, apagate"** o pulsa Ctrl+C en su ventana.

## Limits conocidos

- La transcripcion y el despertar corren en CPU: en maquinas justas hay un
  segundo de latencia. Es normal.
- `openwakeword` necesita red la PRIMERA vez (descarga el modelo). Luego es
  100% local.
- Si el microfono no va, Jarvis no oye: revisa el dispositivo de entrada.

### Unificacion voz + escrito (fix 2026-12-02)

La voz y el escritorio comparten UN solo hilo: `config-voz.json` tiene
`sesion_fija` apuntando a la sesion del escritorio, asi que:

- lo que dices **"Jarvis..."** se ve escrito en la conversacion del escritorio;
- las respuestas quedan en la misma memoria: si despues escribes aqui, se lo
  que hablaste por voz, y al revets (lo hablado y lo escrito son UN hilo);
- la voz sigue siendo de **SOLO LECTURA** (agente jarvis): consulta y decide,
  pero no escribe, no commitea ni programa nada por voz.

Si vacias `sesion_fija`, la voz vuelve a su sesion propia
(`estado-voz.json`) sin tocar nada mas. Cualquier cambio de config exige
reiniciar la tarea `JarvisVoz`.