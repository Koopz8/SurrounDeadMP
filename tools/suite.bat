@echo off
REM Double-click: deploy + run every automated test back to back, then show the report.
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0sdmp.ps1" suite %*
pause
