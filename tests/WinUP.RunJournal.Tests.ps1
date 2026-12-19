#requires -Version 5.1
BeforeAll {
    $env:WINUP_DATA_DIR = Join-Path $TestDrive 'winup-data'
    Import-Module (Join-Path $PSScriptRoot '..\windows-setup\system\WinUP.Management.psm1') -Force
}

Describe 'WinUP run journal: start / progress / finalize' {
    BeforeEach {
        $dir = Get-WinUPDataDirectory
        if (Test-Path -LiteralPath $dir) { Remove-Item -LiteralPath $dir -Recurse -Force }
    }

    It 'merges start, stage and final events into one completed entry' {
        $run = Start-WinUPRunRecord -Mode 'all' -Profile 'safe' -LogPath 'C:\logs\run.log'
        $run.Id | Should -Not -BeNullOrEmpty
        $run.Status | Should -Be 'Running'
        Update-WinUPRunProgress -Id $run.Id -CurrentStage 'Проверка системы'
        Update-WinUPRunProgress -Id $run.Id -CurrentStage 'Установка программ' -LastCompletedStage 'Проверка системы'
        Complete-WinUPRunRecord -Id $run.Id -Status 'Completed' -Summary 'Успешно: 5' -LastCompletedStage 'ИТОГ' -Counts @{ OK=5; SKIP=0; WARN=0; FAIL=0 } -ReportPath 'C:\reports\r.html' | Out-Null
        $history = @(Get-WinUPHistory)
        $history.Count | Should -Be 1
        $history[0].Status | Should -Be 'Completed'
        $history[0].Mode | Should -Be 'all'
        $history[0].CurrentStage | Should -Be 'Установка программ'
        $history[0].LastCompletedStage | Should -Be 'ИТОГ'
        $history[0].Summary | Should -Be 'Успешно: 5'
        $history[0].ReportPath | Should -Be 'C:\reports\r.html'
        $history[0].LogPath | Should -Be 'C:\logs\run.log'
        $history[0].Counts.OK | Should -Be 5
    }

    It 'marks a run without a final event as Interrupted and keeps its stages' {
        $run = Start-WinUPRunRecord -Mode 'optimize' -Profile 'balanced'
        Update-WinUPRunProgress -Id $run.Id -CurrentStage 'Службы'
        Update-WinUPRunProgress -Id $run.Id -CurrentStage 'Очистка' -LastCompletedStage 'Службы'
        # финализации нет — процесс «оборвался»
        $history = @(Get-WinUPHistory)
        $history.Count | Should -Be 1
        $history[0].Status | Should -Be 'Interrupted'
        $history[0].CurrentStage | Should -Be 'Очистка'
        $history[0].LastCompletedStage | Should -Be 'Службы'
        $history[0].Mode | Should -Be 'optimize'
    }

    It 'keeps the journal append-only: earlier lines are never rewritten' {
        $run = Start-WinUPRunRecord -Mode 'apps'
        $file = Join-Path (Get-WinUPDataDirectory) 'history.jsonl'
        # @() обязателен: Get-Content для файла из одной строки возвращает
        # скаляр, и [0] дал бы первый символ, а не первую строку.
        $firstLine = @(Get-Content -LiteralPath $file -Encoding UTF8)[0]
        Update-WinUPRunProgress -Id $run.Id -CurrentStage 'Установка программ'
        Complete-WinUPRunRecord -Id $run.Id -Status 'Completed' -Summary 'ok' | Out-Null
        $lines = @(Get-Content -LiteralPath $file -Encoding UTF8)
        $lines.Count | Should -Be 3
        $lines[0] | Should -Be $firstLine
        ($lines[0] | ConvertFrom-Json).Type | Should -Be 'RunStart'
        ($lines[1] | ConvertFrom-Json).Type | Should -Be 'Stage'
        ($lines[2] | ConvertFrom-Json).Type | Should -Be 'RunEnd'
    }

    It 'finalizes cancelled and failed runs with the corresponding status' {
        $r1 = Start-WinUPRunRecord -Mode 'all'
        Complete-WinUPRunRecord -Id $r1.Id -Status 'Cancelled' -Summary 'Отменено пользователем.' | Out-Null
        $r2 = Start-WinUPRunRecord -Mode 'all'
        Complete-WinUPRunRecord -Id $r2.Id -Status 'Failed' -Summary 'ОШИБКА' | Out-Null
        $history = @(Get-WinUPHistory)
        $history.Count | Should -Be 2
        @($history | Where-Object Status -eq 'Cancelled').Count | Should -Be 1
        @($history | Where-Object Status -eq 'Failed').Count | Should -Be 1
    }

    It 'still loads legacy history.jsonl entries unchanged' {
        Add-WinUPHistoryEntry @{ StartedAt='2026-01-01T10:00:00'; FinishedAt='2026-01-01T10:10:00'; Status='Completed'; Profile='safe'; Mode='apps'; Summary='legacy'; LogPath='legacy.log' } | Out-Null
        # строка самого старого формата — без Type и без Id
        $file = Join-Path (Get-WinUPDataDirectory) 'history.jsonl'
        $raw = '{"StartedAt":"2025-12-01T09:00:00","FinishedAt":"2025-12-01T09:05:00","Status":"CompletedWithWarnings","Profile":"safe","Mode":"all","Summary":"ancient","LogPath":"ancient.log"}'
        [IO.File]::AppendAllText($file, $raw + [Environment]::NewLine, (New-Object Text.UTF8Encoding($false)))
        $run = Start-WinUPRunRecord -Mode 'stress'
        Update-WinUPRunProgress -Id $run.Id -CurrentStage 'Стресс-тест'
        $history = @(Get-WinUPHistory)
        $history.Count | Should -Be 3
        $legacy = $history | Where-Object Summary -eq 'legacy'
        $legacy.Status | Should -Be 'Completed'
        $legacy.LogPath | Should -Be 'legacy.log'
        $ancient = $history | Where-Object Summary -eq 'ancient'
        $ancient.Status | Should -Be 'CompletedWithWarnings'
        $interrupted = $history | Where-Object Status -eq 'Interrupted'
        $interrupted.Mode | Should -Be 'stress'
        # новые записи сверху (по времени завершения/обновления)
        $history[0].Mode | Should -Be 'stress'
    }
}

Describe 'WinUP run journal: safe actions' {
    It 'offers retry and report for an interrupted run, never resume' {
        $entry = [pscustomobject]@{ Status='Interrupted'; Mode='all'; ReportPath='C:\reports\r.html' }
        $actions = @(Get-WinUPRunSafeActions -Entry $entry)
        ($actions | Where-Object Action -eq 'retry').Available | Should -BeTrue
        ($actions | Where-Object Action -eq 'report').Available | Should -BeTrue
        ($actions | Where-Object Action -eq 'resume').Available | Should -BeFalse
        ($actions | Where-Object Action -eq 'resume').Reason | Should -Not -BeNullOrEmpty
    }

    It 'hides report when the entry has no report path' {
        $entry = [pscustomobject]@{ Status='Interrupted'; Mode='apps' }
        $actions = @(Get-WinUPRunSafeActions -Entry $entry)
        ($actions | Where-Object Action -eq 'report').Available | Should -BeFalse
        ($actions | Where-Object Action -eq 'retry').Available | Should -BeTrue
    }

    It 'applies the same rules to legacy completed entries' {
        $entry = [pscustomobject]@{ Status='Completed'; Mode='all'; ReportPath='' }
        $actions = @(Get-WinUPRunSafeActions -Entry $entry)
        ($actions | Where-Object Action -eq 'resume').Available | Should -BeFalse
        ($actions | Where-Object Action -eq 'report').Available | Should -BeFalse
    }
}
