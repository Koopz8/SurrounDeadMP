@echo off
REM Double-click once and leave it open. Write a test name (e.g. "door",
REM "loot stay", "suite", "deploy", "kill") into research\stage\run_next.txt and
REM it runs; the result lands in research\stage\last_result.txt.
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0sdmp.ps1" watch
pause
