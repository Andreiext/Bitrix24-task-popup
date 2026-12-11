@echo off
chcp 65001 >nul
set "PYW="
where pythonw >nul 2>&1 && set "PYW=pythonw"
if not defined PYW where pyw >nul 2>&1 && set "PYW=pyw"
if not defined PYW (
  echo.
  echo Python не найден на этом компьютере.
  echo Установите Python с python.org и при установке отметьте
  echo галочку "Add python.exe to PATH", затем запустите этот файл снова.
  echo.
  start "" https://www.python.org/downloads/
  pause
  exit /b
)
start "" %PYW% "%~dp0bitrix_task_popup.pyw" --stop
