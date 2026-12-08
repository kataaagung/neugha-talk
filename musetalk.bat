@echo off
setlocal
title Muse Talk Bridge
cd /d "%~dp0"

set "PORT=8400"
if not "%~1"=="" set "PORT=%~1"

where python >nul 2>&1
if %ERRORLEVEL% EQU 0 (
    set "PY_CMD=python"
) else (
    where py >nul 2>&1
    if %ERRORLEVEL% EQU 0 (
        set "PY_CMD=py -3"
    ) else (
        echo [ERROR] Python tidak ditemukan di PATH.
        pause
        exit /b 1
    )
)

echo ==================================================
echo   Muse Talk Bridge - Local Server
echo   URL : http://localhost:%PORT%
echo   Stop: Tekan Ctrl+C di jendela ini
echo ==================================================
echo.

start "" /b cmd /c "timeout /t 1 /nobreak >nul & start "" http://localhost:%PORT%"
%PY_CMD% -m http.server %PORT% --bind 127.0.0.1
set "EXIT_CODE=%ERRORLEVEL%"

if %EXIT_CODE% NEQ 0 (
    echo.
    echo [ERROR] Server berhenti dengan kode %EXIT_CODE% (cek apakah port %PORT% sedang dipakai).
    pause
)

exit /b %EXIT_CODE%
