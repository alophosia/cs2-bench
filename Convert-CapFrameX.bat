@echo off
rem CapFrameX conversion. Usage: Convert-CapFrameX.bat [results folder name or path] [-All] [-Combine] [-OutDir path] [-Force]
rem You can also drag and drop a results folder onto this file.
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0Convert-CapFrameX.ps1" %*
pause
