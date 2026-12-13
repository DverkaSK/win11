@echo off
rem Starts setup.ps1 elevated. The folder path must not contain spaces (Desktop\Migration of a no-space user name is fine).
powershell -NoProfile -ExecutionPolicy Bypass -Command "Start-Process powershell -Verb RunAs -ArgumentList '-NoProfile -ExecutionPolicy Bypass -NoExit -File %~dp0setup.ps1'"
