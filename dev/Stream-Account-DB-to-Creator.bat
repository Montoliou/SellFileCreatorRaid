@echo off
setlocal ENABLEDELAYEDEXPANSION

REM Account-aware launcher for Sellfile Creator.
REM Keeps the existing single-DB launcher untouched and forwards all arguments
REM to run-account-watcher.ps1.

set "SCRIPT_DIR=%~dp0"
set "PS_SCRIPT=!SCRIPT_DIR!run-account-watcher.ps1"

if not exist "!PS_SCRIPT!" (
  echo [Stream-Account] Unable to find PowerShell script: !PS_SCRIPT!
  exit /b 1
)

where pwsh >nul 2>&1
if not errorlevel 1 (
  set "POWERSHELL_EXE=pwsh"
) else (
  echo [Stream-Account] PowerShell 7 ^(pwsh^) is required to run this helper.
  echo [Stream-Account] Download it from https://aka.ms/powershell and run this file again.
  choice /M "Open the PowerShell download page now"
  if errorlevel 2 (
    exit /b 1
  )
  start "" "https://aka.ms/powershell"
  exit /b 1
)

"!POWERSHELL_EXE!" -NoProfile -ExecutionPolicy Bypass -File "!PS_SCRIPT!" %*
set "EXIT_CODE=!ERRORLEVEL"
endlocal & exit /b !EXIT_CODE!
