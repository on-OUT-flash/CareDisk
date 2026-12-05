@echo off
chcp 65001 >nul
setlocal
title CareDisk - Publish to GitHub

set "ROOT=%~dp0"
cd /d "%ROOT%"

echo ============================================================
echo   CareDisk  --  publish to GitHub
echo ============================================================
echo.
echo   Repository : CareDisk (change with publish.ps1 -Repo NAME)
echo   Tag        : v1.0.0
echo   Files      : README, LICENSE, source, dist\CareDisk.exe
echo.
echo   Token page : https://github.com/settings/tokens
echo   Scope      : classic PAT with [repo] checked
echo.

if not "%~1"=="" goto havetoken
set /p TOKEN=  Paste your GitHub token then press Enter:
goto run
:havetoken
set "TOKEN=%~1"

:run
if "%TOKEN%"=="" (
    echo   No token given, aborted.
    pause
    exit /b 1
)

echo.
echo   Publishing...
echo.
powershell -NoProfile -ExecutionPolicy Bypass -File "%ROOT%publish.ps1" -Token "%TOKEN%"
set "RC=%ERRORLEVEL%"

set "TOKEN="
echo.
if "%RC%"=="0" (
    echo   Done. The repository and the v1.0.0 release are live.
) else (
    echo   Failed with exit code %RC%. Read the message above.
)
echo.
pause
endlocal
exit /b %RC%
