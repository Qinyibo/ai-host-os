@echo off
setlocal EnableExtensions
chcp 65001 >nul
title AI Host OS DEMO

rem ---------------------------------------------------------------------------
rem  Double-click = start the demo VM through run-local.sh (same path as docs).
rem
rem  KEEP THIS FILE ASCII-ONLY.
rem  Chinese text inside .bat/.cmd files gets mangled by the cmd codepage
rem  (both UTF-8 and GBK were tried). All human-readable messages are printed
rem  by tools/qemu-ci/launcher-check.sh in UTF-8, with "chcp 65001" set above.
rem
rem  Optional env knobs:  AIHOST_DISTRO  /  AIHOST_KVM  /  AIHOST_IMG
rem  Optional argument:   --check   (preflight only, do not start the VM)
rem ---------------------------------------------------------------------------

if not defined AIHOST_DISTRO set "AIHOST_DISTRO=ai-host-build"
set "AIHOST_REPO=/mnt/d/AI-Host-OS"

rem 1) Is the WSL distro there?
rem    Use PowerShell: "wsl -l -q" prints UTF-16, and a missing -d target makes
rem    wsl.exe write a UTF-16 error straight to the console (garbled by chcp).
rem    This form answers quietly: exit 1 = not installed.
powershell -NoProfile -ExecutionPolicy Bypass -Command "$d = (wsl -l -q) -replace [char]0,''; if (-not ($d -match ('(?m)^\s*' + [regex]::Escape('%AIHOST_DISTRO%') + '\s*$'))) { exit 1 }"
if errorlevel 1 goto no_distro

rem 2) Hand KVM / image / startup over to bash
set "AIHOST_CHECK_ONLY=0"
if /I "%~1"=="--check" set "AIHOST_CHECK_ONLY=1"
wsl -d %AIHOST_DISTRO% -- env AIHOST_DISTRO="%AIHOST_DISTRO%" AIHOST_REPO="%AIHOST_REPO%" AIHOST_CHECK_ONLY="%AIHOST_CHECK_ONLY%" AIHOST_KVM="%AIHOST_KVM%" AIHOST_IMG="%AIHOST_IMG%" bash "%AIHOST_REPO%/tools/qemu-ci/launcher-check.sh" %*
set "RC=%ERRORLEVEL%"
if "%RC%"=="0" exit /b 0
goto fail_pause

:no_distro
echo.
echo  [X]  WSL distro "%AIHOST_DISTRO%" was not found on this machine.
echo.
echo        This demo must run inside that distro - do not switch to another one
echo        and do not create a fresh distro just for this.
echo        How to install it: README "Quick start" + docs/BUILD-ENV.md
echo        Then check:  wsl -l -v   (you should see %AIHOST_DISTRO%)
echo        After that, double-click this file again.
echo.
pause
exit /b 2

:fail_pause
echo.
pause
exit /b %RC%
