#requires -Version 5.1
BeforeAll {
    $env:WINUP_DATA_DIR = Join-Path $TestDrive 'winup-data'
    Import-Module (Join-Path $PSScriptRoot '..\windows-setup\system\WinUP.Management.psm1') -Force
    Import-Module (Join-Path $PSScriptRoot '..\windows-setup\system\WinUP.Catalog.psm1') -Force
}

Describe 'WinUP safety profiles' {
    It 'keeps security and Windows Update enabled in the safe profile' {
        $profile = Get-WinUPProfile -Name safe
        $profile.DisableDefender | Should -BeFalse
        $profile.DisableUpdates | Should -BeFalse
        $profile.DisableServices | Should -BeFalse
        $profile.RemoveBloat | Should -BeFalse
    }

    It 'does not disable Defender in any built-in profile' {
        foreach ($name in @('safe','balanced','advanced')) {
            (Get-WinUPProfile -Name $name).DisableDefender | Should -BeFalse
        }
    }

    It 'marks irreversible component cleanup as critical risk' {
        $risks = @(Get-WinUPRiskItems -Flags @{ ResetBase = $true; DisableUpdates = $true })
        ($risks | Where-Object Key -eq 'ResetBase').Severity | Should -Be 'critical'
        ($risks | Where-Object Key -eq 'ResetBase').Reversible | Should -BeFalse
    }
}

Describe 'WinUP settings persistence' {
    It 'round-trips profile, selected apps and theme' {
        Save-WinUPSettings -Profile balanced -SelectedAppIds @('Valve.Steam','Google.Chrome') -Theme light | Should -Exist
        $saved = Get-WinUPSettings
        $saved.Profile | Should -Be 'balanced'
        @($saved.SelectedAppIds).Count | Should -Be 2
        $saved.Theme | Should -Be 'light'
    }

    It 'falls back to safe defaults for invalid or missing settings' {
        Remove-Item -LiteralPath (Get-WinUPDataDirectory) -Recurse -Force
        $saved = Get-WinUPSettings
        $saved.Profile | Should -Be 'safe'
        $saved.Theme | Should -Be 'dark'
    }
}

Describe 'KeepTechAccount setting (handover account lifecycle)' {
    BeforeEach {
        $dir = Get-WinUPDataDirectory
        if (Test-Path -LiteralPath $dir) { Remove-Item -LiteralPath $dir -Recurse -Force }
    }

    It 'defaults to false when no settings file exists (delete after handover)' {
        $saved = Get-WinUPSettings
        $saved.KeepTechAccount | Should -BeFalse
    }

    It 'migrates SchemaVersion 1 settings without KeepTechAccount to false' {
        $dir = Get-WinUPDataDirectory
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        $legacy = '{"SchemaVersion":1,"Profile":"balanced","SelectedAppIds":null,"Theme":"dark","SecurityOptions":{},"UpdatedAt":"2026-01-01T00:00:00"}'
        [IO.File]::WriteAllText((Join-Path $dir 'settings.json'), $legacy, (New-Object Text.UTF8Encoding($false)))
        $saved = Get-WinUPSettings
        $saved.KeepTechAccount | Should -BeFalse
        $saved.Profile | Should -Be 'balanced'
    }

    It 'round-trips an explicit opt-in and writes SchemaVersion 2' {
        Save-WinUPSettings -Profile safe -KeepTechAccount $true | Out-Null
        $saved = Get-WinUPSettings
        $saved.KeepTechAccount | Should -BeTrue
        $raw = Get-Content -LiteralPath (Join-Path (Get-WinUPDataDirectory) 'settings.json') -Raw -Encoding UTF8 | ConvertFrom-Json
        $raw.SchemaVersion | Should -Be 2
        $raw.KeepTechAccount | Should -BeTrue
    }

    It 'keeps false when saving without the opt-in' {
        Save-WinUPSettings -Profile safe | Out-Null
        (Get-WinUPSettings).KeepTechAccount | Should -BeFalse
    }

    It 'flags keeping the technical account as a high, reversible risk' {
        $risks = @(Get-WinUPRiskItems -Flags @{ KeepTechAccount = $true })
        $item = $risks | Where-Object Key -eq 'KeepTechAccount'
        $item | Should -Not -BeNullOrEmpty
        $item.Severity | Should -Be 'high'
        $item.Reversible | Should -BeTrue
        @(Get-WinUPRiskItems -Flags @{ KeepTechAccount = $false }).Count | Should -Be 0
    }
}

Describe 'WinUP operation history' {
    It 'appends entries and returns newest first' {
        Add-WinUPHistoryEntry @{ StartedAt='2026-01-01T10:00:00'; FinishedAt='2026-01-01T10:10:00'; Status='Completed'; Profile='safe'; Mode='apps'; Summary='first'; LogPath='first.log' } | Out-Null
        Add-WinUPHistoryEntry @{ StartedAt='2026-01-02T10:00:00'; FinishedAt='2026-01-02T10:10:00'; Status='Cancelled'; Profile='safe'; Mode='all'; Summary='second'; LogPath='second.log' } | Out-Null
        $history = @(Get-WinUPHistory)
        $history.Count | Should -Be 2
        $history[0].Summary | Should -Be 'second'
        $history[1].Summary | Should -Be 'first'
    }
}

Describe 'WinUP cancellation state' {
    It 'can be reset and requested' {
        Reset-WinUPCancellation
        Test-WinUPCancellationRequested | Should -BeFalse
        Request-WinUPCancellation
        Test-WinUPCancellationRequested | Should -BeTrue
        Reset-WinUPCancellation
        Test-WinUPCancellationRequested | Should -BeFalse
    }
}

Describe 'WinUP software catalog' {
    It 'contains unique package IDs and display categories' {
        $catalog = @(Get-WinUPAppCatalog)
        $catalog.Count | Should -Be 12
        @($catalog.Id | Select-Object -Unique).Count | Should -Be $catalog.Count
        ($catalog | Where-Object { [string]::IsNullOrWhiteSpace($_.Category) }).Count | Should -Be 0
    }

    It 'contains default application associations with file types' {
        $defaults = @(Get-WinUPDefaultAppCatalog)
        $defaults.Count | Should -Be 4
        ($defaults | Where-Object { $_.Types.Count -eq 0 }).Count | Should -Be 0
    }
}

Describe 'WinUP HTML reports' {
    It 'creates a local report and HTML-encodes operation text' {
        $path = New-WinUPRunReport -Run @{
            Profile='safe'; Mode='all'; Status='CompletedWithErrors'
            Summary='Один шаг завершился ошибкой'; StartedAt='2026-12-13T10:00:00'
            FinishedAt='2026-12-13T10:05:00'; LogPath='C:\\logs\\winup.log'
        } -Results @([pscustomobject]@{ Status='FAIL'; Text='<script>alert(1)</script>'; Details='ошибка' })
        $path | Should -Exist
        $html = Get-Content -LiteralPath $path -Raw -Encoding UTF8
        $html | Should -Match '&lt;script&gt;'
        $html | Should -Match 'Один шаг завершился ошибкой'
    }
}
