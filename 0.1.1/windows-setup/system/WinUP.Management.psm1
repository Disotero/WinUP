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
    }
    $file = Join-Path (Get-WinUPDataDirectory) 'settings.json'
    if (-not (Test-Path -LiteralPath $file)) { return $defaults }
    try {
        $saved = Get-Content -LiteralPath $file -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($saved.Profile -notin @('safe','balanced','advanced')) { $saved.Profile = 'safe' }
        if ($saved.Theme -notin @('dark','light')) { $saved.Theme = 'dark' }
        if ($null -eq $saved.SelectedAppIds) { $saved.SelectedAppIds = $null }
        if ($null -eq $saved.SecurityOptions) { $saved.SecurityOptions = @{} }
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
        [hashtable]$SecurityOptions = @{}
    )
    $dir = Get-WinUPDataDirectory
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $file = Join-Path $dir 'settings.json'
    $temp = "$file.tmp"
    $payload = [pscustomobject]@{
        SchemaVersion = 1
        Profile = $Profile
        SelectedAppIds = $SelectedAppIds
        Theme = $Theme
        SecurityOptions = $SecurityOptions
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
        @{ Key='DisableDefender'; Text='Отключить Защитник Windows'; Severity='critical'; Reversible=$true }
        @{ Key='DisableUpdates'; Text='Отключить автоматические обновления Windows'; Severity='high'; Reversible=$true }
        @{ Key='DisableServices'; Text='Отключить выбранные системные службы'; Severity='high'; Reversible=$true }
        @{ Key='RemoveBloat'; Text='Удалить встроенные приложения Windows'; Severity='medium'; Reversible=$false }
        @{ Key='ExtraServices'; Text='Отключить дополнительные службы (включая биометрию)'; Severity='high'; Reversible=$true }
        @{ Key='OneDriveRemove'; Text='Удалить OneDrive'; Severity='medium'; Reversible=$false }
        @{ Key='OldDrivers'; Text='Удалить старые версии драйверов из DriverStore'; Severity='medium'; Reversible=$false }
        @{ Key='PrivacyHandover'; Text='Очистить недавние файлы, историю адресов и буфер обмена'; Severity='high'; Reversible=$false }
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
    }
    $line = ($record | ConvertTo-Json -Depth 8 -Compress) + [Environment]::NewLine
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    [IO.File]::AppendAllText($file, $line, $utf8)
    return [pscustomobject]$record
}

function Get-WinUPHistory {
    param([ValidateRange(1,500)][int]$Limit = 100)
    $file = Join-Path (Get-WinUPDataDirectory) 'history.jsonl'
    if (-not (Test-Path -LiteralPath $file)) { return @() }
    $items = New-Object System.Collections.Generic.List[object]
    foreach ($line in (Get-Content -LiteralPath $file -Encoding UTF8)) {
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        try { $items.Add(($line | ConvertFrom-Json)) } catch {}
    }
    return @($items | Sort-Object { try { [datetime]$_.FinishedAt } catch { [datetime]::MinValue } } -Descending | Select-Object -First $Limit)
}

function Reset-WinUPCancellation { $script:WinUPCancelRequested = $false }
function Request-WinUPCancellation { $script:WinUPCancelRequested = $true }
function Test-WinUPCancellationRequested { return [bool]$script:WinUPCancelRequested }

Export-ModuleMember -Function Get-WinUPDataDirectory,Get-WinUPProfile,Get-WinUPSettings,Save-WinUPSettings,Get-WinUPRiskItems,Add-WinUPHistoryEntry,Get-WinUPHistory,Reset-WinUPCancellation,Request-WinUPCancellation,Test-WinUPCancellationRequested
