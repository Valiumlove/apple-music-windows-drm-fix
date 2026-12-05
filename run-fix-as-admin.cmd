@echo off
rem ============================================================
rem  Apple Music DRM repair - one-click elevated runner
rem  Double-click, then click "Yes" on the UAC prompt.
rem  Everything is backed up and a rollback script is generated.
rem ============================================================
setlocal
set "SCRIPT=%~dp0Fix-AppleMusicDRM.ps1"
net session >nul 2>&1
if %errorlevel% neq 0 (
    echo Requesting administrator rights - please click "Yes" on the UAC prompt...
    powershell -NoProfile -Command "Start-Process -FilePath '%~f0' -Verb RunAs"
    exit /b
)
if not exist "%SCRIPT%" (
    echo Cannot find %SCRIPT%
    pause
    exit /b 1
)
powershell -NoProfile -ExecutionPolicy Bypass -File "%SCRIPT%"
echo.
pause