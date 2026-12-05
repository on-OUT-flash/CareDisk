@echo off
rem CareDisk launcher - double click to open the cleaner
start "" powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0CareDisk.ps1"
exit
