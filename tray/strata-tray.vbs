' Strata launcher (ASCII only on purpose: this file must never fail to compile).
' All watchdog logic lives in strata-supervisor.py - it writes a log every tick,
' so a silent stall can never hide again. This launcher only hands over to it.
Option Explicit

Dim sh
Set sh = CreateObject("WScript.Shell")
sh.Run """C:\Users\wxy\AppData\Roaming\uv\python\cpython-3.11-windows-x86_64-none\pythonw.exe"" ""C:\Users\wxy\Strata\tray\strata-supervisor.py""", 0, False
