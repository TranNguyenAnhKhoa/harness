@echo off
setlocal EnableDelayedExpansion
chcp 65001 >nul
set "ROOT=%~dp0"
if "%ROOT:~-1%"=="\" set "ROOT=%ROOT:~0,-1%"
cd /d "%ROOT%"
set "PYTHON=%ROOT%\.venv\Scripts\python.exe"
if not exist "%PYTHON%" (
  echo Thieu .venv: chay setup.bat >&2
  exit /b 2
)
if exist "%ROOT%\.env" (
  for /f "usebackq eol=# tokens=1,* delims==" %%A in ("%ROOT%\.env") do (
    set "K=%%A"
    if not "!K!"=="" set "%%A=%%B"
  )
)
if defined PYTHONPATH (set "PYTHONPATH=%ROOT%;%PYTHONPATH%") else (set "PYTHONPATH=%ROOT%")
set "PYTHONUTF8=1"
set "PYTHONIOENCODING=utf-8"
"%PYTHON%" -m harness doctor || echo (Mot so muc con thieu: dashboard van chay, pipeline co the loi o buoc can chung)
if "%~1"=="--check" exit /b 0
"%PYTHON%" -m harness serve %*
exit /b %ERRORLEVEL%
