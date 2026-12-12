@echo off
rem Neo Financials installer launcher - keep this file next to Install-NeoFinancials-v2.ps1
rem (put both inside the Neo folder, e.g. C:\Neo). Double-click it or run it from cmd.

net session >nul 2>&1
if %errorlevel% neq 0 (
    echo Asking for administrator rights...
    powershell -NoProfile -Command "Start-Process -FilePath '%~f0' -Verb RunAs"
    exit /b
)

cd /d "%~dp0"
if not exist "%~dp0Install-NeoFinancials-v2.ps1" (
    echo Install-NeoFinancials-v2.ps1 was not found next to this file.
    pause
    exit /b 1
)

powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0Install-NeoFinancials-v2.ps1"
echo.
pause
