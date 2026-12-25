Option Explicit
Dim sh
Set sh = CreateObject("WScript.Shell")
sh.Run """C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe"" -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File ""C:\Users\wxy\Strata\tray\strata-tray.ps1""", 0, False
