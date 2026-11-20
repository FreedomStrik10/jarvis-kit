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
Por eso corre la tarea **JarvisVozWatchdog** (cada 15 min + al iniciar
sesión), que:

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
está caída y el watchdog no la levanta en 15 min, mira ese log: dirá por
qué. Script: `voz/watchdog-voz.ps1` (prueba manual con `-File`).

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
