@echo off
powershell.exe -NoProfile -ExecutionPolicy Bypass -STA -File "%~dp0popup.ps1" -Test
if errorlevel 1 (
  echo.
  echo Something went wrong. Send popup.log to Claude.
  pause
)
