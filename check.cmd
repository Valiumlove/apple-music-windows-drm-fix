@echo off
rem ============================================================
rem  Apple Music DRM health check + playback verification
rem  Safe: reads state only, never starts or stops the player.
rem ============================================================
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0Test-AppleMusicDRM.ps1"
echo.
echo --- verifying actual playback (needs Apple Music playing) ---
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0Verify-Playback.ps1"
echo.
pause