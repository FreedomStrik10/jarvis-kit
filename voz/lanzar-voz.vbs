' lanzar-voz.vbs - Arranca el cerebro de voz SIN ventana (tarea JarvisVoz).
' El redireccion a consola.log (ruido de uv + tracebacks) va aqui: el descriptor
' lo abre este proceso oculto y nadie necesita rotarlo mientras corre. El log
' REAL (jarvis-voz.log) lo escribe el cerebro con rotacion propia.
' Espera (True) para conservar el LastTaskResult de la tarea (forensia).
Option Explicit
Dim sh, cmd, code
Set sh = CreateObject("WScript.Shell")
cmd = "powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -Command ""& 'C:\Users\adria\Downloads\Posible Jarvis\voz\iniciar-jarvis.ps1' *>> 'C:\Users\adria\Downloads\Posible Jarvis\voz\jarvis-voz.consola.log'"""
code = sh.Run(cmd, 0, True)
WScript.Quit code
