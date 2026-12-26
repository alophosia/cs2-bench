@echo off
rem Usage: Run.bat [-DryRun] [-ListKeys] [-Runs 2] [-ApplyBest] [-SkipCombine] [-SelectAccount]
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0Run-CS2Bench.ps1" %*
pause
