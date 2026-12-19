#requires -Version 5.1
BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '..\windows-setup\system\WinUP.Management.psm1') -Force
}

Describe 'ConvertTo-WinUPDateTime (WMI/DMTF)' {
    It 'converts a valid DMTF timestamp to DateTime' {
        $d = ConvertTo-WinUPDateTime '20261219120000.000000+000'
        $d | Should -BeOfType [datetime]
        $d.ToUniversalTime().ToString('yyyyMMddHHmmss') | Should -Be '20261219120000'
    }

    It 'round-trips a local DateTime through the DMTF format' {
        $moment = [datetime]'2026-12-19T14:30:05'
        $dmtf = [System.Management.ManagementDateTimeConverter]::ToDmtfDateTime($moment)
        (ConvertTo-WinUPDateTime $dmtf) | Should -Be $moment
    }

    It 'passes an already converted DateTime through unchanged' {
        $now = Get-Date
        (ConvertTo-WinUPDateTime $now) | Should -Be $now
    }

    It 'returns null for an invalid value' {
        ConvertTo-WinUPDateTime 'not-a-date' | Should -BeNullOrEmpty
        ConvertTo-WinUPDateTime '2026-12-19 12:00' | Should -BeNullOrEmpty
    }

    It 'returns null for empty, whitespace and null values' {
        ConvertTo-WinUPDateTime '' | Should -BeNullOrEmpty
        ConvertTo-WinUPDateTime '   ' | Should -BeNullOrEmpty
        ConvertTo-WinUPDateTime $null | Should -BeNullOrEmpty
    }
}

Describe 'Select-WinUPFreshRestorePoint' {
    It 'finds a fresh restore point with a DMTF CreationTime' {
        $cutoff = [datetime]'2026-12-19T12:00:00'
        $oldDmtf = [System.Management.ManagementDateTimeConverter]::ToDmtfDateTime($cutoff.AddHours(-2))
        $freshDmtf = [System.Management.ManagementDateTimeConverter]::ToDmtfDateTime($cutoff.AddMinutes(5))
        $points = @(
            [pscustomobject]@{ Description = 'old';   CreationTime = $oldDmtf }
            [pscustomobject]@{ Description = 'fresh'; CreationTime = $freshDmtf }
        )
        $found = @(Select-WinUPFreshRestorePoint -Points $points -Cutoff $cutoff)
        $found.Count | Should -Be 1
        $found[0].Description | Should -Be 'fresh'
    }

    It 'finds no fresh point when every point is older than the cutoff' {
        $cutoff = [datetime]'2026-12-19T12:00:00'
        $oldDmtf = [System.Management.ManagementDateTimeConverter]::ToDmtfDateTime($cutoff.AddHours(-2))
        $points = @([pscustomobject]@{ Description = 'old'; CreationTime = $oldDmtf })
        @(Select-WinUPFreshRestorePoint -Points $points -Cutoff $cutoff).Count | Should -Be 0
    }

    It 'treats a point exactly at the cutoff as not fresh' {
        $cutoff = [datetime]'2026-12-19T12:00:00'
        $borderDmtf = [System.Management.ManagementDateTimeConverter]::ToDmtfDateTime($cutoff)
        $points = @([pscustomobject]@{ Description = 'border'; CreationTime = $borderDmtf })
        @(Select-WinUPFreshRestorePoint -Points $points -Cutoff $cutoff).Count | Should -Be 0
    }

    It 'ignores points with invalid, empty or missing CreationTime' {
        $cutoff = [datetime]'2026-12-19T12:00:00'
        $points = @(
            [pscustomobject]@{ Description = 'garbage'; CreationTime = 'not-a-date' }
            [pscustomobject]@{ Description = 'empty';   CreationTime = '' }
            [pscustomobject]@{ Description = 'missing' }
            $null
        )
        @(Select-WinUPFreshRestorePoint -Points $points -Cutoff $cutoff).Count | Should -Be 0
    }

    It 'accepts CreationTime already converted to DateTime' {
        $cutoff = [datetime]'2026-12-19T12:00:00'
        $points = @([pscustomobject]@{ Description = 'fresh'; CreationTime = $cutoff.AddMinutes(1) })
        $found = @(Select-WinUPFreshRestorePoint -Points $points -Cutoff $cutoff)
        $found.Count | Should -Be 1
    }

    It 'returns nothing for an empty or null list' {
        $cutoff = [datetime]'2026-12-19T12:00:00'
        @(Select-WinUPFreshRestorePoint -Points @() -Cutoff $cutoff).Count | Should -Be 0
        @(Select-WinUPFreshRestorePoint -Points $null -Cutoff $cutoff).Count | Should -Be 0
    }
}
