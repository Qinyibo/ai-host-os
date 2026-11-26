@echo off
chcp 65001 >nul
title AI Host OS DEMO
echo.
echo  Starting AI Host OS demo in a QEMU window...
echo  (first run builds the demo image, ~3 minutes)
echo.
wsl -d ai-host-build -- bash /mnt/d/AI-Host-OS/tools/qemu-ci/run-local.sh --gtk %*
if errorlevel 1 (
  echo.
  echo  QEMU exited with an error. If no window appeared, try:
  echo    wsl -d ai-host-build -- bash /mnt/d/AI-Host-OS/tools/qemu-ci/run-local.sh --vnc
  pause
)
