@echo off
chcp 65001 >nul
rem WinUP data transfer: backup / restore files, bookmarks, game saves, Wi-Fi, Steam libraries.
rem The script asks for administrator rights itself.
rem goto instead of if-blocks: a path with brackets like "folder (1)" must not break cmd.
if exist "%~dp0system\data-transfer.ps1" goto run
echo.
echo  Рядом с этим файлом нет папки system с data-transfer.ps1.
echo  Скорее всего, архив не распакован: в окне архива нажмите
echo  «Извлечь всё» и запускайте файлы из распакованной папки.
echo  Запуск прямо из окна архива не работает.
echo.
pause
exit /b 1
:run
title Перенос данных
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0system\data-transfer.ps1"
if errorlevel 1 pause
