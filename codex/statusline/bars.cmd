@echo off
if /i "%~1"=="once" (
  powershell.exe -NoProfile -ExecutionPolicy RemoteSigned -File "%~dp0usage.ps1" -Once
  exit /b
)
wt.exe -w new new-tab -d "%CD%\." codex.exe ; split-pane -H -s 0.20 powershell.exe -NoProfile -ExecutionPolicy RemoteSigned -File "%~dp0usage.ps1" ; move-focus up
