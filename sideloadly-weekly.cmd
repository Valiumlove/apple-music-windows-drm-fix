@echo off
rem ============================================================
rem  Weekly routine: sideload with Sideloadly, keep Apple Music healthy
rem    1. snapshot Apple Music identity state
rem    2. launch Sideloadly and wait for it to exit
rem    3. restore the snapshot and re-check
rem  First run Fix-AppleMusicDRM.ps1 (elevated) once so the identity
rem  folder is writable - that is what makes this work without admin.
rem ============================================================
setlocal
set "GUARD=%~dp0SideloadlyGuard.ps1"
set "SL=%LOCALAPPDATA%\Sideloadly\sideloadly.exe"
if not exist "%GUARD%" ( echo Cannot find %GUARD% & pause & exit /b 1 )
echo [1/3] snapshotting Apple Music identity state...
powershell -NoProfile -ExecutionPolicy Bypass -File "%GUARD%" -Mode before
if not exist "%SL%" (
    echo.
    echo Sideloadly not found at %SL%
    echo Run Sideloadly manually, then run: SideloadlyGuard.ps1 -Mode after
    pause
    exit /b 1
)
echo.
echo [2/3] launching Sideloadly - close it when you are done...
start /wait "" "%SL%"
echo.
echo [3/3] restoring snapshot and re-checking...
powershell -NoProfile -ExecutionPolicy Bypass -File "%GUARD%" -Mode after
echo.
pause