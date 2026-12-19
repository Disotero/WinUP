#requires -Version 5.1
BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '..\windows-setup\system\WinUP.BackupCrypto.psm1') -Force

    function New-BackupSource([string]$Root) {
        New-Item -ItemType Directory -Path $Root -Force | Out-Null
        New-Item -ItemType Directory -Path (Join-Path $Root 'Документы') -Force | Out-Null
        [IO.File]::WriteAllText((Join-Path $Root 'manifest.json'), '{"User":"Теймур","Computer":"TEST-PC","Categories":[{"Key":"Documents","Folder":"Документы"}]}', (New-Object Text.UTF8Encoding($false)))
        [IO.File]::WriteAllText((Join-Path $Root 'Документы\заметка.txt'), 'Привет, мир! Секретные данные.', (New-Object Text.UTF8Encoding($false)))
        [IO.File]::WriteAllBytes((Join-Path $Root 'бинарный.bin'), [byte[]](0..255))
    }
}

Describe 'WinUP backup encryption: roundtrip and integrity' {
    BeforeEach {
        $work = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $src = Join-Path $work 'src'
        New-BackupSource $src
        $arc = Join-Path $work 'copy.wupbak'
        $pw = 'Сильный-пароль-123'
        Protect-WinUPBackupArchive -SourceDirectory $src -DestinationFile $arc -Password $pw | Out-Null
    }

    It 'encrypts a backup folder and restores byte-identical files (incl. Cyrillic names)' {
        $dst = Join-Path $work 'dst'
        Expand-WinUPBackupArchive -ArchiveFile $arc -DestinationDirectory $dst -Password $pw | Out-Null
        foreach ($rel in @('manifest.json', 'Документы\заметка.txt', 'бинарный.bin')) {
            $a = (Get-FileHash -LiteralPath (Join-Path $src $rel) -Algorithm SHA256).Hash
            $b = (Get-FileHash -LiteralPath (Join-Path $dst $rel) -Algorithm SHA256).Hash
            $b | Should -Be $a
        }
        $m = Get-Content -LiteralPath (Join-Path $dst 'manifest.json') -Raw -Encoding UTF8 | ConvertFrom-Json
        $m.User | Should -Be 'Теймур'
        $m.Categories[0].Key | Should -Be 'Documents'
    }

    It 'verifies password and integrity without extracting anything' {
        Test-WinUPBackupArchive -ArchiveFile $arc -Password $pw | Should -BeTrue
        $dst = Join-Path $work 'dst'
        Test-Path -LiteralPath $dst | Should -BeFalse
    }

    It 'rejects a wrong password BEFORE touching any data' {
        $dst = Join-Path $work 'dst-wrong'
        { Expand-WinUPBackupArchive -ArchiveFile $arc -DestinationDirectory $dst -Password 'Неверный-пароль' } | Should -Throw '*Неверный пароль*'
        Test-Path -LiteralPath $dst | Should -BeFalse
        { Test-WinUPBackupArchive -ArchiveFile $arc -Password 'Неверный-пароль' } | Should -Throw '*HMAC*'
    }

    It 'detects tampered ciphertext and refuses to extract' {
        $bytes = [IO.File]::ReadAllBytes($arc)
        $bytes[64] = $bytes[64] -bxor 0xFF   # первый байт шифртекста (заголовок = 64 байта)
        [IO.File]::WriteAllBytes($arc, $bytes)
        $dst = Join-Path $work 'dst-tampered'
        { Expand-WinUPBackupArchive -ArchiveFile $arc -DestinationDirectory $dst -Password $pw } | Should -Throw '*HMAC*'
        Test-Path -LiteralPath $dst | Should -BeFalse
    }

    It 'detects a tampered HMAC signature' {
        $bytes = [IO.File]::ReadAllBytes($arc)
        $bytes[$bytes.Length - 1] = $bytes[$bytes.Length - 1] -bxor 0xFF
        [IO.File]::WriteAllBytes($arc, $bytes)
        { Test-WinUPBackupArchive -ArchiveFile $arc -Password $pw } | Should -Throw '*HMAC*'
    }

    It 'detects a truncated archive' {
        $bytes = [IO.File]::ReadAllBytes($arc)
        [IO.File]::WriteAllBytes($arc, $bytes[0..($bytes.Length - 10)])
        { Test-WinUPBackupArchive -ArchiveFile $arc -Password $pw } | Should -Throw '*повреждён*'
    }

    It 'uses a random salt and IV: same password produces different archives' {
        $arc2 = Join-Path $work 'copy2.wupbak'
        Protect-WinUPBackupArchive -SourceDirectory $src -DestinationFile $arc2 -Password $pw | Out-Null
        $h1 = (Get-FileHash -LiteralPath $arc -Algorithm SHA256).Hash
        $h2 = (Get-FileHash -LiteralPath $arc2 -Algorithm SHA256).Hash
        $h2 | Should -Not -Be $h1
        Test-WinUPBackupArchive -ArchiveFile $arc2 -Password $pw | Should -BeTrue
    }
}

Describe 'WinUP backup encryption: data-transfer operations (Protect-BackupCopy / Unlock-BackupArchive)' {
    BeforeAll {
        # Извлекаем $OpsCode из data-transfer.ps1 через AST и подключаем функции операций
        # без запуска GUI. $Shared подменяется обычной hashtable — как в фоновом runspace.
        $dtPath = Join-Path $PSScriptRoot '..\windows-setup\system\data-transfer.ps1'
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($dtPath, [ref]$null, [ref]$null)
        $assign = @($ast.FindAll({ param($a) $a -is [System.Management.Automation.Language.AssignmentStatementAst] -and $a.Left.Extent.Text -eq '$OpsCode' }, $true))[0]
        $sbExpr = $assign.Right.Expression   # CommandExpressionAst -> ScriptBlockExpressionAst
        $script:OpsScriptBlock = $sbExpr.ScriptBlock.GetScriptBlock()
        . $script:OpsScriptBlock
    }

    BeforeEach {
        $work = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $src = Join-Path $work 'src'
        New-BackupSource $src
        $Shared = @{
            Log = [Collections.ArrayList]::Synchronized((New-Object Collections.ArrayList))
            State = ''; UnlockError = $null; RestoreTempRoot = $null
        }
        $pw = 'Пароль-копии-1'
    }

    It 'encrypts the fresh backup folder, verifies it and removes the plaintext copy' {
        Protect-BackupCopy $src $pw
        $archive = "$src.wupbak"
        Test-Path -LiteralPath $archive | Should -BeTrue
        Test-Path -LiteralPath $src | Should -BeFalse
        ($Shared.Log -join "`n") | Should -Match 'Копия зашифрована'
        ($Shared.Log -join "`n") | Should -Not -Match '\[?FAIL'
        Test-WinUPBackupArchive -ArchiveFile $archive -Password $pw | Should -BeTrue
    }

    It 'keeps the plaintext copy when encryption fails (archive path blocked by a directory)' {
        $archive = "$src.wupbak"
        New-Item -ItemType Directory -Path $archive -Force | Out-Null   # создать файл здесь нельзя
        Protect-BackupCopy $src $pw
        Test-Path -LiteralPath $src | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $src 'manifest.json') | Should -BeTrue
        ($Shared.Log -join "`n") | Should -Match 'FAIL'
        ($Shared.Log -join "`n") | Should -Match 'БЕЗ шифрования'
    }

    It 'unlocks an encrypted copy into a temp folder with the manifest intact' {
        $archive = "$src.wupbak"
        Protect-WinUPBackupArchive -SourceDirectory $src -DestinationFile $archive -Password $pw | Out-Null
        Unlock-BackupArchive $archive $pw
        $Shared.UnlockError | Should -BeNullOrEmpty
        $Shared.RestoreTempRoot | Should -Not -BeNullOrEmpty
        Test-Path -LiteralPath (Join-Path $Shared.RestoreTempRoot 'manifest.json') | Should -BeTrue
        $m = Get-Content -LiteralPath (Join-Path $Shared.RestoreTempRoot 'manifest.json') -Raw -Encoding UTF8 | ConvertFrom-Json
        $m.User | Should -Be 'Теймур'
        # уборка временной папки, как это делает GUI после восстановления
        Remove-TreeNoJunction $Shared.RestoreTempRoot
        [IO.Directory]::Delete($Shared.RestoreTempRoot, $false)
    }

    It 'reports a wrong password without creating any temp data' {
        $archive = "$src.wupbak"
        Protect-WinUPBackupArchive -SourceDirectory $src -DestinationFile $archive -Password $pw | Out-Null
        Unlock-BackupArchive $archive 'Другой-пароль'
        $Shared.UnlockError | Should -Match 'Неверный пароль'
        $Shared.RestoreTempRoot | Should -BeNullOrEmpty
        ($Shared.Log -join "`n") | Should -Match 'FAIL'
    }
}

Describe 'WinUP backup encryption: password and format validation' {
    BeforeEach {
        $work = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $src = Join-Path $work 'src'
        New-BackupSource $src
        $arc = Join-Path $work 'copy.wupbak'
    }

    It 'rejects an empty or whitespace password on protect' {
        { Protect-WinUPBackupArchive -SourceDirectory $src -DestinationFile $arc -Password '' } | Should -Throw '*Пароль пустой*'
        { Protect-WinUPBackupArchive -SourceDirectory $src -DestinationFile $arc -Password '   ' } | Should -Throw '*Пароль пустой*'
        Test-Path -LiteralPath $arc | Should -BeFalse
    }

    It 'rejects an empty password on expand and verify' {
        Protect-WinUPBackupArchive -SourceDirectory $src -DestinationFile $arc -Password 'Пароль-1' | Out-Null
        $dst = Join-Path $work 'dst'
        { Expand-WinUPBackupArchive -ArchiveFile $arc -DestinationDirectory $dst -Password '' } | Should -Throw '*Пароль пустой*'
        { Test-WinUPBackupArchive -ArchiveFile $arc -Password '' } | Should -Throw '*Пароль пустой*'
        Test-Path -LiteralPath $dst | Should -BeFalse
    }

    It 'rejects KDF iterations below 100000' {
        { Protect-WinUPBackupArchive -SourceDirectory $src -DestinationFile $arc -Password 'Пароль-1' -Iterations 1000 } | Should -Throw
    }

    It 'refuses to create the archive inside the source folder' {
        { Protect-WinUPBackupArchive -SourceDirectory $src -DestinationFile (Join-Path $src 'a.wupbak') -Password 'Пароль-1' } | Should -Throw '*внутри*'
    }

    It 'rejects a file that is not a WinUP archive' {
        $fake = Join-Path $work 'fake.wupbak'
        [IO.File]::WriteAllText($fake, 'это не архив', (New-Object Text.UTF8Encoding($false)))
        { Test-WinUPBackupArchive -ArchiveFile $fake -Password 'Пароль-1' } | Should -Throw '*не является зашифрованным архивом*'
    }

    It 'fails clearly when the archive does not exist' {
        { Test-WinUPBackupArchive -ArchiveFile (Join-Path $work 'missing.wupbak') -Password 'Пароль-1' } | Should -Throw '*не найден*'
    }
}
