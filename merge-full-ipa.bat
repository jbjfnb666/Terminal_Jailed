@echo off
setlocal EnableExtensions

rem Merge the two Terminal_Jailed Full IPA release parts on Windows.
rem Usage: double-click, or run from cmd in the folder containing the parts.

set "SCRIPT_DIR=%~dp0"
set "WORK_DIR="
if exist "Terminal_Jailed-full.ipa.part1" if exist "Terminal_Jailed-full.ipa.part2" set "WORK_DIR=%CD%"
if not defined WORK_DIR if exist "%SCRIPT_DIR%Terminal_Jailed-full.ipa.part1" if exist "%SCRIPT_DIR%Terminal_Jailed-full.ipa.part2" set "WORK_DIR=%SCRIPT_DIR%"
if not defined WORK_DIR (
  echo Error: prerequisite parts not found.
  echo Expected Terminal_Jailed-full.ipa.part1 and Terminal_Jailed-full.ipa.part2 in the current folder or beside this script.
  pause
  exit /b 1
)
cd /d "%WORK_DIR%"

set "EXPECT1=d555a3cf28e1c00f8eec6309567b3d420a5ffcbad1c0978a3f610114501edfbd"
set "EXPECT2=a59274310ba40725d5edc7b30b76e66dd4dda19b9ad241f0a28131c8b23e6570"

where powershell >nul 2>&1
if not errorlevel 1 (
  echo Verifying SHA-256 checksums...
  powershell -NoProfile -ExecutionPolicy Bypass -Command "$ErrorActionPreference='Stop'; $h1=(Get-FileHash -Algorithm SHA256 -LiteralPath 'Terminal_Jailed-full.ipa.part1').Hash.ToLower(); if($h1 -ne '%EXPECT1%'){Write-Host ('Error: SHA-256 mismatch for part1. expected %EXPECT1%, actual ' + $h1); exit 1}; $h2=(Get-FileHash -Algorithm SHA256 -LiteralPath 'Terminal_Jailed-full.ipa.part2').Hash.ToLower(); if($h2 -ne '%EXPECT2%'){Write-Host ('Error: SHA-256 mismatch for part2. expected %EXPECT2%, actual ' + $h2); exit 1}; Write-Host 'SHA-256 verification passed for part1 and part2.'"
  if errorlevel 1 (
    echo Re-download the parts from the v1.0.0 Release and try again.
    pause
    exit /b 1
  )
) else (
  echo Warning: PowerShell not found; skipping SHA-256 verification.
)

echo Merging parts -^> Terminal_Jailed-full.ipa ...
copy /b "Terminal_Jailed-full.ipa.part1" + "Terminal_Jailed-full.ipa.part2" "Terminal_Jailed-full.ipa" >nul
if errorlevel 1 (
  echo Error: copy failed.
  pause
  exit /b 1
)

if exist "Terminal_Jailed-full.ipa" (
  echo Done: %WORK_DIR%Terminal_Jailed-full.ipa
) else (
  echo Error: output file was not created.
  pause
  exit /b 1
)
endlocal
exit /b 0
