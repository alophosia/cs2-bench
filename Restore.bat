@echo off
rem Restore your saved baseline cs2_video.txt (baseline\<account id>\cs2_video.mine.txt)
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0Run-CS2Bench.ps1" -Restore
pause
