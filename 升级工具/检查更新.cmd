@echo off
chcp 65001 >nul
echo ==============================================
echo   Check and update the monitor program
echo ==============================================
echo.
pwsh -NoProfile -ExecutionPolicy Bypass -File "%~dp0update.ps1"
echo.
pause
