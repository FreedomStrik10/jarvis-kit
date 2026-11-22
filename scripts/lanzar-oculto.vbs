' lanzar-oculto.vbs - Lanza un script de PowerShell TOTALMENTE oculto (sin ventana).
' Uso:  wscript.exe //B "C:\ruta\a\lanzar-oculto.vbs" "C:\ruta\al\script.ps1"
' WScript.Shell.Run con estilo 0 arranca el proceso con la ventana oculta: no asoma
' ni el tipico parpadeo de consola que a veces deja "-WindowStyle Hidden".
' Espera (True) a que termine y devuelve SU codigo de salida con WScript.Quit:
' asi el Programador de Tareas conserva el LastTaskResult (la forensia del
' asesino 0xC000013A en voz/watchdog-voz.ps1) y el estado Running sigue siendo
' honesto. Copia local de la ruta VBS que ya usa Trading With IA.
Option Explicit
Dim sh, script, cmd, code
If WScript.Arguments.Count < 1 Then WScript.Quit 2
script = WScript.Arguments(0)
Set sh = CreateObject("WScript.Shell")
cmd = "powershell.exe -NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File """ & script & """"
code = sh.Run(cmd, 0, True)
WScript.Quit code
