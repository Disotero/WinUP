#requires -Version 5.1
<#
    WinUP management services:
    - persistent user preferences
    - named safety profiles and risk classification
    - append-only operation history
    - cooperative cancellation state shared with the UI thread
#>
Set-StrictMode -Version 2.0

$script:WinUPCancelRequested = $false

function Get-WinUPDataDirectory {
    if ($env:WINUP_DATA_DIR) { return $env:WINUP_DATA_DIR }
    $base = if ($env:LOCALAPPDATA) { $env:LOCALAPPDATA } else { [Environment]::GetFolderPath('LocalApplicationData') }
    return (Join-Path $base 'WinUP')
}

function Get-WinUPProfile {
    param([ValidateSet('safe','balanced','advanced')][string]$Name = 'safe')
    switch ($Name) {
        'safe' {
            return [pscustomobject]@{
                Name = 'safe'; Title = 'Безопасный'
                DisableDefender = $false; DisableUpdates = $false
                DisableServices = $false; RemoveBloat = $false
                Description = 'Защитник и обновления остаются включёнными. Службы и приложения Windows не отключаются и не удаляются.'
            }
        }
        'balanced' {
            return [pscustomobject]@{
                Name = 'balanced'; Title = 'Сбалансированный'
                DisableDefender = $false; DisableUpdates = $false
                DisableServices = $true; RemoveBloat = $false
                Description = 'Сохраняет Защитник и обновления. Отключает только список необязательных служб WinUP.'
            }
        }
        'advanced' {
            return [pscustomobject]@{
                Name = 'advanced'; Title = 'Расширенный'
                DisableDefender = $false; DisableUpdates = $true
                DisableServices = $true; RemoveBloat = $true
                Description = 'Отключает автообновления и выбранные службы, удаляет встроенные приложения. Каждое действие будет отдельно показано перед запуском.'
            }
        }
    }
}

function Get-WinUPSettings {
    $defaults = [pscustomobject]@{
        Profile = 'safe'
        SelectedAppIds = $null
        Theme = 'dark'
        SecurityOptions = @{}
        KeepTechAccount = $false
    }
    $file = Join-Path (Get-WinUPDataDirectory) 'settings.json'
    if (-not (Test-Path -LiteralPath $file)) { return $defaults }
    try {
        $saved = Get-Content -LiteralPath $file -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($saved.Profile -notin @('safe','balanced','advanced')) { $saved.Profile = 'safe' }
        if ($saved.Theme -notin @('dark','light')) { $saved.Theme = 'dark' }
        if ($null -eq $saved.SelectedAppIds) { $saved.SelectedAppIds = $null }
        if ($null -eq $saved.SecurityOptions) { $saved.SecurityOptions = @{} }
        # Миграция SchemaVersion 1 -> 2: настройки «Оставить техническую учётную запись»
        # раньше не было. Отсутствие значения = прежнее поведение (учётная запись
        # удаляется после первого входа нового владельца), а не «оставить».
        $keepProp = $saved.PSObject.Properties['KeepTechAccount']
        if ($null -eq $keepProp -or $null -eq $keepProp.Value) {
            $saved | Add-Member -NotePropertyName KeepTechAccount -NotePropertyValue $false -Force
        } else {
            $saved.KeepTechAccount = [bool]$keepProp.Value
        }
        return $saved
    } catch {
        return $defaults
    }
}

function Save-WinUPSettings {
    param(
        [ValidateSet('safe','balanced','advanced')][string]$Profile = 'safe',
        [AllowNull()][string[]]$SelectedAppIds = $null,
        [ValidateSet('dark','light')][string]$Theme = 'dark',
        [hashtable]$SecurityOptions = @{},
        # Явный opt-in: оставить техническую учётную запись после передачи ПК.
        # По умолчанию $false — удаление после первого входа нового владельца сохраняется.
        [bool]$KeepTechAccount = $false
    )
    $dir = Get-WinUPDataDirectory
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $file = Join-Path $dir 'settings.json'
    $temp = "$file.tmp"
    $payload = [pscustomobject]@{
        SchemaVersion = 2
        Profile = $Profile
        SelectedAppIds = $SelectedAppIds
        Theme = $Theme
        SecurityOptions = $SecurityOptions
        KeepTechAccount = $KeepTechAccount
        UpdatedAt = (Get-Date).ToString('o')
    } | ConvertTo-Json -Depth 8
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    [IO.File]::WriteAllText($temp, $payload, $utf8)
    Move-Item -LiteralPath $temp -Destination $file -Force
    return $file
}

function Get-WinUPRiskItems {
    param([hashtable]$Flags = @{})
    $risks = New-Object System.Collections.Generic.List[object]
    $map = @(
        @{ Key='DisableDefender'; Text='Отключить Защитник Windows (а вместе с ним SmartScreen и запросы UAC)'; Severity='critical'; Reversible=$true }
        @{ Key='DisableUpdates'; Text='Отключить автоматические обновления Windows'; Severity='high'; Reversible=$true }
        @{ Key='DisableServices'; Text='Отключить выбранные системные службы'; Severity='high'; Reversible=$true }
        @{ Key='RemoveBloat'; Text='Удалить встроенные приложения Windows'; Severity='medium'; Reversible=$false }
        @{ Key='ExtraServices'; Text='Отключить дополнительные службы (включая биометрию)'; Severity='high'; Reversible=$true }
        @{ Key='OneDriveRemove'; Text='Удалить OneDrive'; Severity='medium'; Reversible=$false }
        @{ Key='OldDrivers'; Text='Удалить старые версии драйверов из DriverStore'; Severity='medium'; Reversible=$false }
        @{ Key='PrivacyHandover'; Text='Очистить недавние файлы, историю адресов и буфер обмена'; Severity='high'; Reversible=$false }
        @{ Key='KeepTechAccount'; Text='Оставить техническую учётную запись на ПК после передачи другому человеку'; Severity='high'; Reversible=$true }
        @{ Key='Hibernate'; Text='Отключить гибернацию'; Severity='medium'; Reversible=$true }
        @{ Key='ResetBase'; Text='Сжать WinSxS с ResetBase — удалить возможность отката обновлений'; Severity='critical'; Reversible=$false }
    )
    foreach ($item in $map) {
        if ($Flags.ContainsKey($item.Key) -and [bool]$Flags[$item.Key]) {
            $risks.Add([pscustomobject]$item)
        }
    }
    return $risks.ToArray()
}

function Add-WinUPHistoryEntry {
    param([Parameter(Mandatory=$true)][hashtable]$Entry)
    $dir = Get-WinUPDataDirectory
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $file = Join-Path $dir 'history.jsonl'
    $record = [ordered]@{
        Id = [guid]::NewGuid().ToString('N')
        StartedAt = if ($Entry.StartedAt) { [string]$Entry.StartedAt } else { (Get-Date).ToString('o') }
        FinishedAt = if ($Entry.FinishedAt) { [string]$Entry.FinishedAt } else { (Get-Date).ToString('o') }
        Status = if ($Entry.Status) { [string]$Entry.Status } else { 'Completed' }
        Profile = [string]$Entry.Profile
        Mode = [string]$Entry.Mode
        Summary = [string]$Entry.Summary
        LogPath = [string]$Entry.LogPath
        Counts = if ($Entry.ContainsKey('Counts')) { $Entry['Counts'] } else { $null }
        ReportPath = if ($Entry.ContainsKey('ReportPath')) { [string]$Entry['ReportPath'] } else { '' }
    }
    $line = ($record | ConvertTo-Json -Depth 8 -Compress) + [Environment]::NewLine
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    [IO.File]::AppendAllText($file, $line, $utf8)
    return [pscustomobject]$record
}

function New-WinUPRunReport {
    param(
        [Parameter(Mandatory=$true)][hashtable]$Run,
        [object[]]$Results = @(),
        [string[]]$ManualActions = @()
    )
    $base = Join-Path (Get-WinUPDataDirectory) 'reports'
    if (-not (Test-Path -LiteralPath $base)) { New-Item -ItemType Directory -Path $base -Force | Out-Null }
    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $file = Join-Path $base "WinUP-report-$stamp.html"
    $encode = { param($value) [System.Net.WebUtility]::HtmlEncode([string]$value) }
    $rows = foreach ($item in $Results) {
        $status = [string]$item.Status
        $statusText = switch ($status) { 'OK' {'Успешно'} 'SKIP' {'Пропущено'} 'WARN' {'Предупреждение'} 'FAIL' {'Ошибка'} default {$status} }
        $statusClass = switch ($status) { 'OK' {'ok'} 'SKIP' {'skip'} 'WARN' {'warn'} 'FAIL' {'fail'} default {'skip'} }
        $text = & $encode $item.Text
        $details = & $encode $item.Details
        "<tr><td><span class=""$statusClass"">$statusText</span></td><td>$text</td><td>$details</td></tr>"
    }
    $manual = foreach ($action in $ManualActions) { "<li>$(& $encode $action)</li>" }
    if (-not $manual) { $manual = '<li>Нет дополнительных действий.</li>' }
    if (-not $rows) { $rows = '<tr><td colspan="3">Нет записанных шагов.</td></tr>' }
    $profile = & $encode $Run.Profile
    $mode = & $encode $Run.Mode
    $status = & $encode $Run.Status
    $summary = & $encode $Run.Summary
    $started = & $encode $Run.StartedAt
    $finished = & $encode $Run.FinishedAt
    $log = & $encode $Run.LogPath
    $html = @"
<!doctype html>
<html lang="ru">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>WinUP — отчёт о запуске</title>
<style>
:root{color-scheme:dark;font-family:Segoe UI,Arial,sans-serif;background:#101318;color:#e8edf4}
body{max-width:1100px;margin:36px auto;padding:0 22px}
header,.panel{background:#191f28;border:1px solid #2b3441;border-radius:14px;padding:22px;margin-bottom:16px}
h1{margin:0 0 8px;font-size:26px}p,small{color:#aab5c4}
.meta{display:grid;grid-template-columns:repeat(auto-fit,minmax(180px,1fr));gap:12px}
.meta div{background:#111720;border-radius:9px;padding:12px}.meta b{display:block;color:#aab5c4;font-size:12px;margin-bottom:5px}
table{width:100%;border-collapse:collapse}th,td{text-align:left;padding:11px;border-bottom:1px solid #2b3441;vertical-align:top}
th{color:#aab5c4;font-size:12px;text-transform:uppercase}.ok{color:#70d69b}.skip{color:#aab5c4}.warn{color:#ffd27a}.fail{color:#ff8585}
a{color:#8ab4ff;overflow-wrap:anywhere}
@media(max-width:640px){body{margin:16px auto;padding:0 12px}th,td{padding:8px;font-size:13px}}
</style>
</head>
<body>
<header>
<h1>WinUP — отчёт о запуске</h1>
<p>Локальный отчёт. Данные не отправляются на сервер.</p>
<div class="meta">
<div><b>Результат</b>$status</div>
<div><b>Профиль</b>$profile</div>
<div><b>Режим</b>$mode</div>
<div><b>Начало</b>$started</div>
<div><b>Завершение</b>$finished</div>
</div>
</header>
<section class="panel"><h2>Сводка</h2><p>$summary</p></section>
<section class="panel"><h2>Изменения и операции</h2>
<table><thead><tr><th>Статус</th><th>Операция</th><th>Подробности</th></tr></thead><tbody>
$($rows -join [Environment]::NewLine)
</tbody></table>
</section>
<section class="panel"><h2>Что сделать вручную</h2><ul>
$($manual -join [Environment]::NewLine)
</ul></section>
<section class="panel"><h2>Подробный лог</h2><p>$log</p></section>
</body></html>
"@
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    [IO.File]::WriteAllText($file, $html, $utf8)
    return $file
}

function Get-WinUPHistory {
    param([ValidateRange(1,500)][int]$Limit = 100)
    $file = Join-Path (Get-WinUPDataDirectory) 'history.jsonl'
    if (-not (Test-Path -LiteralPath $file)) { return @() }
    # Журнал append-only: события одного запуска (RunStart/Stage/RunEnd) — отдельные
    # строки с общим Id. Здесь они сливаются в одну запись: более поздние непустые
    # значения перезаписывают ранние. Старые записи без Type читаются как раньше.
    $merged = @{}
    $order = New-Object System.Collections.Generic.List[string]
    $n = 0
    foreach ($line in (Get-Content -LiteralPath $file -Encoding UTF8)) {
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        $obj = $null
        try { $obj = $line | ConvertFrom-Json } catch { continue }
        if ($null -eq $obj) { continue }
        $n++
        $idProp = $obj.PSObject.Properties['Id']
        $id = if ($idProp -and $idProp.Value) { [string]$idProp.Value } else { "legacy-$n" }
        if (-not $merged.ContainsKey($id)) {
            $merged[$id] = @{}
            $order.Add($id)
        }
        $target = $merged[$id]
        foreach ($prop in $obj.PSObject.Properties) {
            $value = $prop.Value
            if ($null -eq $value) { continue }
            if ($value -is [string] -and $value -eq '') {
                # пустые строки не затирают уже заполненные поля (этапы — исключение)
                if ($prop.Name -in 'CurrentStage','LastCompletedStage') { $target[$prop.Name] = '' }
                continue
            }
            if ($prop.Name -eq 'StartedAt' -and $target.ContainsKey('StartedAt')) { continue }
            $target[$prop.Name] = $value
        }
    }
    $items = New-Object System.Collections.Generic.List[object]
    foreach ($id in $order) {
        $rec = $merged[$id]
        # Запуск без финальной строки (сбой, отключение питания, убийство процесса)
        # остаётся 'Running' в файле и показывается в журнале как прерванный.
        if ($rec.ContainsKey('Status') -and [string]$rec['Status'] -eq 'Running') { $rec['Status'] = 'Interrupted' }
        $items.Add([pscustomobject]$rec)
    }
    # Сортировка: берём первое реально заполненное время из FinishedAt/UpdatedAt/StartedAt.
    # Прямой каст [datetime]$_.FinishedAt в try/catch не годится: [datetime]$null
    # не бросает исключение, а молча даёт MinValue — прерванный запуск (без
    # FinishedAt, но со свежим UpdatedAt) уходил бы в самый низ списка.
    $sorted = $items | Sort-Object -Property @{ Descending = $true; Expression = {
        $key = [datetime]::MinValue
        foreach ($name in 'FinishedAt', 'UpdatedAt', 'StartedAt') {
            $p = $_.PSObject.Properties[$name]
            if ($p -and $null -ne $p.Value -and [string]$p.Value -ne '') {
                try { $key = [datetime]$p.Value; break } catch { }
            }
        }
        $key
    } }
    return @($sorted | Select-Object -First $Limit)
}

# ---------------------------------------------------------------------------
#  Журнал запусков: старт ДО этапов, прогресс по этапам, финализация.
#  Все функции только ДОПИСЫВАЮТ строки в history.jsonl (append-only).
# ---------------------------------------------------------------------------

function Add-WinUPRunEvent {
    param([Parameter(Mandatory=$true)][hashtable]$Event)
    $dir = Get-WinUPDataDirectory
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $file = Join-Path $dir 'history.jsonl'
    # ConvertTo-Json в Windows PowerShell 5.1 добавляет свой перевод строки в
    # конец вывода — иначе в журнале появляются пустые строки между событиями.
    $json = ($Event | ConvertTo-Json -Depth 8 -Compress).TrimEnd()
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    [IO.File]::AppendAllText($file, $json + [Environment]::NewLine, $utf8)
}

function Start-WinUPRunRecord {
    param(
        [Parameter(Mandatory=$true)][string]$Mode,
        [string]$Profile = 'safe',
        [string]$LogPath = ''
    )
    $record = [ordered]@{
        Type = 'RunStart'
        Id = [guid]::NewGuid().ToString('N')
        StartedAt = (Get-Date).ToString('o')
        Status = 'Running'
        Profile = $Profile
        Mode = $Mode
        LogPath = $LogPath
        CurrentStage = ''
        LastCompletedStage = ''
    }
    Add-WinUPRunEvent $record
    return [pscustomobject]$record
}

function Update-WinUPRunProgress {
    param(
        [Parameter(Mandatory=$true)][string]$Id,
        [Parameter(Mandatory=$true)][string]$CurrentStage,
        [string]$LastCompletedStage = ''
    )
    $event = [ordered]@{
        Type = 'Stage'
        Id = $Id
        UpdatedAt = (Get-Date).ToString('o')
        CurrentStage = $CurrentStage
    }
    if ($LastCompletedStage) { $event.LastCompletedStage = $LastCompletedStage }
    Add-WinUPRunEvent $event
}

function Complete-WinUPRunRecord {
    param(
        [Parameter(Mandatory=$true)][string]$Id,
        [Parameter(Mandatory=$true)][string]$Status,
        [string]$Summary = '',
        [string]$FinishedAt = '',
        [string]$LastCompletedStage = '',
        [hashtable]$Counts = $null,
        [string]$ReportPath = ''
    )
    $event = [ordered]@{
        Type = 'RunEnd'
        Id = $Id
        FinishedAt = if ($FinishedAt) { $FinishedAt } else { (Get-Date).ToString('o') }
        Status = $Status
        Summary = $Summary
    }
    if ($LastCompletedStage) { $event.LastCompletedStage = $LastCompletedStage }
    if ($Counts) { $event.Counts = $Counts }
    if ($ReportPath) { $event.ReportPath = $ReportPath }
    Add-WinUPRunEvent $event
    return [pscustomobject]$event
}

function Get-WinUPRunSafeActions {
    <#
        Безопасные действия для записи журнала.
        «Продолжить» (resume) намеренно НЕдоступно: этапы WinUP (установщики
        winget/Office/драйверов, sysprep) не доказуемо возобновляемы с середины —
        возобновление могло бы повторно применить изменения. «Повторить» начинает
        НОВЫЙ запуск с обычным подтверждением перед стартом; уже установленные
        программы пропускаются самими установщиками.
    #>
    param([Parameter(Mandatory=$true)]$Entry)
    $actions = New-Object System.Collections.Generic.List[object]
    $actions.Add([pscustomobject]@{ Action='retry'; Label='Повторить'; Available=$true; Reason='Новый запуск с обычным подтверждением перед стартом.' })
    $reportProp = $Entry.PSObject.Properties['ReportPath']
    $hasReport = [bool]($reportProp -and $reportProp.Value)
    $actions.Add([pscustomobject]@{ Action='report'; Label='Открыть отчёт'; Available=$hasReport; Reason=$(if ($hasReport) { 'HTML-отчёт сохранён локально.' } else { 'Отчёт для этого запуска не создан.' }) })
    $actions.Add([pscustomobject]@{ Action='resume'; Label='Продолжить'; Available=$false; Reason='Этапы WinUP не доказуемо возобновляемы с середины; безопаснее новый запуск.' })
    return $actions.ToArray()
}

function Reset-WinUPCancellation { $script:WinUPCancelRequested = $false }
function Request-WinUPCancellation { $script:WinUPCancelRequested = $true }
function Test-WinUPCancellationRequested { return [bool]$script:WinUPCancelRequested }

function ConvertTo-WinUPDateTime {
    <#
        Get-ComputerRestorePoint отдаёт CreationTime строкой WMI/DMTF
        ('20261219120000.000000+000'); сравнивать её с DateTime нельзя.
        Уже готовый DateTime проходит как есть, пустое/битое значение — $null.
    #>
    param([AllowNull()]$Value)
    if ($null -eq $Value) { return $null }
    if ($Value -is [datetime]) { return $Value }
    $text = [string]$Value
    if ([string]::IsNullOrWhiteSpace($text)) { return $null }
    try {
        return [System.Management.ManagementDateTimeConverter]::ToDateTime($text)
    } catch {
        return $null
    }
}

function Select-WinUPFreshRestorePoint {
    <#
        Отбирает точки восстановления, созданные позже $Cutoff.
        Точки с некорректной датой не считаются свежими.
    #>
    param(
        [Parameter(Mandatory=$true)][datetime]$Cutoff,
        [AllowNull()][object[]]$Points
    )
    $fresh = New-Object System.Collections.Generic.List[object]
    foreach ($point in @($Points)) {
        if ($null -eq $point) { continue }
        $prop = $point.PSObject.Properties['CreationTime']
        if ($null -eq $prop) { continue }
        $created = ConvertTo-WinUPDateTime $prop.Value
        if ($null -ne $created -and $created -gt $Cutoff) { $fresh.Add($point) }
    }
    return $fresh.ToArray()
}

Export-ModuleMember -Function Get-WinUPDataDirectory,Get-WinUPProfile,Get-WinUPSettings,Save-WinUPSettings,Get-WinUPRiskItems,Add-WinUPHistoryEntry,New-WinUPRunReport,Get-WinUPHistory,Start-WinUPRunRecord,Update-WinUPRunProgress,Complete-WinUPRunRecord,Get-WinUPRunSafeActions,Reset-WinUPCancellation,Request-WinUPCancellation,Test-WinUPCancellationRequested,ConvertTo-WinUPDateTime,Select-WinUPFreshRestorePoint
