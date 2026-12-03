@echo off
setlocal
chcp 65001 >nul
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0service.ps1" %*
exit /b %ERRORLEVEL%
