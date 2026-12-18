#Requires -Version 5.1
<#
    Сборка .exe-лаунчеров — запускать на Windows.

    Делает из system\launcher-src\Launcher.cs два файла:
        windows-setup\Настройка Windows.exe   (запускает system\win11-setup.ps1)
        windows-setup\Перенос данных.exe      (запускает system\data-transfer.ps1)

    Компилятор — csc.exe из .NET Framework 4 (он уже есть в любой Windows,
    ничего скачивать не нужно). PS2EXE больше не используется: он выдавал
    крупные exe, которые молча умирали и часто помечались антивирусом.

    Перед сборкой пересобирает иконку «Переноса данных» (system\icon-transfer.ps1).

    Как запустить: ПКМ по этому файлу -> «Выполнить с помощью PowerShell».

    Параметр -NoPause убирает паузы «Нажмите Enter» — для CI и автоматических запусков.
#>
param(
    [switch]$NoPause
)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [Text.Encoding]::UTF8

# Пауза только в интерактивном режиме; в CI (-NoPause) просто выходим.
function Wait-Enter {
    if (-not $NoPause) { Read-Host 'Нажмите Enter, чтобы закрыть' | Out-Null }
}

$here = Split-Path $MyInvocation.MyCommand.Path -Parent   # ...\windows-setup\system
$root = Split-Path $here -Parent                           # ...\windows-setup

# Иконка «Переноса данных» собирается из исходника (base64) — всегда актуальная.
& (Join-Path $here 'icon-transfer.ps1') -SystemDir $here

$icon       = Join-Path $here 'icon.ico'
$iconDb     = Join-Path $here 'icon-db.ico'
$manifest   = Join-Path $here 'launcher-src\app.manifest'
$launcherCs = Join-Path $here 'launcher-src\Launcher.cs'

foreach ($f in @($icon, $iconDb, $manifest, $launcherCs)) {
    if (-not (Test-Path -LiteralPath $f)) { Write-Host "Нет файла: $f" -ForegroundColor Red; Wait-Enter; exit 1 }
}

# Версия .exe — единый источник: system\version.txt (его же использует CI). Формат файла — X.Y.Z,
# в свойствах .exe — X.Y.Z.0.
$verFile = Join-Path $here 'version.txt'
$ver     = if (Test-Path -LiteralPath $verFile) { (Get-Content -LiteralPath $verFile -TotalCount 1).Trim() } else { '0.0.0' }
$fileVer = "$ver.0"

# csc.exe из .NET Framework 4
$csc = Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
if (-not (Test-Path -LiteralPath $csc)) { $csc = Join-Path $env:WINDIR 'Microsoft.NET\Framework\v4.0.30319\csc.exe' }
if (-not (Test-Path -LiteralPath $csc)) {
    Write-Host 'Не найден csc.exe (.NET Framework 4). Он есть в Windows по умолчанию — проверьте путь.' -ForegroundColor Red
    Wait-Enter; exit 1
}

# VERSIONINFO для свойств файла
$common = "using System.Reflection;`r`n[assembly: AssemblyProduct(`"WinUP`")]`r`n[assembly: AssemblyCompany(`"DISOTERO`")]`r`n"
$verSetup    = $common + "[assembly: AssemblyTitle(`"WinUP Setup`")]`r`n[assembly: AssemblyVersion(`"$fileVer`")]`r`n[assembly: AssemblyFileVersion(`"$fileVer`")]`r`n"
$verTransfer = $common + "[assembly: AssemblyTitle(`"WinUP Data Transfer`")]`r`n[assembly: AssemblyVersion(`"$fileVer`")]`r`n[assembly: AssemblyFileVersion(`"$fileVer`")]`r`n"
$verSetupCs    = Join-Path $here 'launcher-src\Version.Setup.cs'
$verTransferCs = Join-Path $here 'launcher-src\Version.Transfer.cs'
[IO.File]::WriteAllText($verSetupCs, $verSetup, (New-Object Text.UTF8Encoding($true)))
[IO.File]::WriteAllText($verTransferCs, $verTransfer, (New-Object Text.UTF8Encoding($true)))

$targets = @(
    @{ Define = 'WINUP_SETUP';    Out = 'Настройка Windows.exe'; Icon = $icon;   VerCs = $verSetupCs }
    @{ Define = 'WINUP_TRANSFER'; Out = 'Перенос данных.exe';    Icon = $iconDb; VerCs = $verTransferCs }
)

$ok = 0
foreach ($t in $targets) {
    $out = Join-Path $root $t.Out
    Write-Host "Собираю: $($t.Out)" -ForegroundColor Cyan
    & $csc -nologo -target:winexe -platform:anycpu -codepage:65001 `
        -define:$t.Define -out:"$out" `
        -win32icon:"$($t.Icon)" -win32manifest:"$manifest" `
        "$launcherCs" "$($t.VerCs)"
    if ($LASTEXITCODE -ne 0) {
        Write-Host "  ошибка компиляции: $($t.Out)" -ForegroundColor Red
        continue
    }
    if (Test-Path -LiteralPath $out) {
        $size = [Math]::Round((Get-Item -LiteralPath $out).Length / 1KB)
        Write-Host "  готово: $out ($size КБ)" -ForegroundColor Green
        $ok++
    } else {
        Write-Host "  НЕ собралось: $($t.Out)" -ForegroundColor Red
    }
}

Write-Host ''
Write-Host "Собрано: $ok из $($targets.Count). Файлы .exe лежат в папке windows-setup рядом с .bat." -ForegroundColor Green
Wait-Enter
if ($ok -ne $targets.Count) { exit 1 }
