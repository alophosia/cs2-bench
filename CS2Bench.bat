@echo off
rem cs2-bench easy window (no commands needed)
start "" powershell -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -STA -File "%~dp0CS2Bench.ps1"
