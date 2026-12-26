@echo off
rem First-time setup: Steam account, benchmark map, PresentMon, permission. Safe to run again.
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0Run-CS2Bench.ps1" -Setup %*
pause
