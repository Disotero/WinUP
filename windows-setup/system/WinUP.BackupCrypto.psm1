#requires -Version 5.1
<#
    WinUP BackupCrypto — парольная защита резервных копий «Переноса данных».

    Формат архива .wupbak (все целые числа — little-endian):
      magic          8 байт   ASCII 'WUPBAK01'
      version        uint32   = 1
      kdfIterations  uint32   по умолчанию 200000 (минимум 100000)
      saltLen        uint32   = 16, далее соль (случайная, RNGCryptoServiceProvider)
      ivLen          uint32   = 16, далее IV (случайный)
      cipherLen      int64    длина шифртекста в байтах
      ciphertext     AES-256-CBC (PKCS7) от ZIP-архива папки копии
      hmac           32 байта HMACSHA256 над ВСЕМИ предыдущими байтами файла

    Ключи: PBKDF2 (Rfc2898DeriveBytes; в .NET Framework 4.x это HMAC-SHA1 —
    стандартный KDF платформы), 64 байта: первые 32 — ключ AES, последние 32 —
    ключ HMAC. Схема encrypt-then-MAC: целостность и пароль проверяются ДО
    расшифровки и распаковки; неверный пароль или подмена любого байта
    обнаруживаются без обращения к данным.

    Пароль нигде не сохраняется и не передаётся на диск. БЕЗ ПАРОЛЯ ВОССТАНОВИТЬ
    КОПИЮ НЕВОЗМОЖНО — восстановление пароля не предусмотрено.
    Производные ключи затираются ([Array]::Clear) после использования; сама
    строка пароля в .NET неизменяема и не может быть затёрта полностью —
    это ограничение платформы.
#>
Set-StrictMode -Version 2.0

Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem

$script:WupMagicText = 'WUPBAK01'
$script:WupFormatVersion = [uint32]1
$script:WupDefaultIterations = 200000
$script:WupHeaderLength = 64   # 8 magic + 4 version + 4 iter + 4 saltLen + 16 salt + 4 ivLen + 16 iv + 8 cipherLen

function Assert-WinUPBackupPassword([string]$Password) {
    if ([string]::IsNullOrWhiteSpace($Password)) {
        throw 'Пароль пустой. Защита резервной копии требует непустой пароль.'
    }
}

# PBKDF2: 64 байта = 32 ключ AES + 32 ключ HMAC
function Get-WinUPBackupKeyBytes([string]$Password, [byte[]]$Salt, [int]$Iterations) {
    $kdf = New-Object System.Security.Cryptography.Rfc2898DeriveBytes($Password, $Salt, $Iterations)
    try { return $kdf.GetBytes(64) } finally { $kdf.Dispose() }
}

function Read-WinUPBackupHeader([IO.Stream]$Stream) {
    $br = New-Object IO.BinaryReader($Stream)
    $magic = $br.ReadBytes(8)
    if ($magic.Length -ne 8 -or [Text.Encoding]::ASCII.GetString($magic) -ne $script:WupMagicText) {
        throw 'Файл не является зашифрованным архивом WinUP (.wupbak) или повреждён.'
    }
    $version = $br.ReadUInt32()
    if ($version -ne $script:WupFormatVersion) { throw "Неподдерживаемая версия архива WinUP: $version." }
    $iterations = $br.ReadUInt32()
    if ($iterations -lt 100000) { throw 'Архив повреждён: недопустимые параметры KDF.' }
    $saltLen = $br.ReadUInt32()
    if ($saltLen -ne 16) { throw 'Архив повреждён: неверная длина соли.' }
    $salt = $br.ReadBytes(16)
    $ivLen = $br.ReadUInt32()
    if ($ivLen -ne 16) { throw 'Архив повреждён: неверная длина IV.' }
    $iv = $br.ReadBytes(16)
    $cipherLen = $br.ReadInt64()
    if ($cipherLen -lt 16 -or $Stream.Length -ne ($script:WupHeaderLength + $cipherLen + 32)) {
        throw 'Архив повреждён: длина файла не совпадает с заголовком.'
    }
    return @{ Iterations = [int]$iterations; Salt = $salt; Iv = $iv; CiphertextLength = $cipherLen }
}

# Открывает архив, проверяет HMAC (пароль + целостность) и возвращает открытый
# поток с ключом AES. При неверном пароле/подмене — исключение ДО расшифровки.
# Вызывающий обязан закрыть Stream и затереть AesKey.
function Open-WinUPBackupVerified([string]$ArchiveFile, [string]$Password) {
    Assert-WinUPBackupPassword $Password
    if (-not (Test-Path -LiteralPath $ArchiveFile -PathType Leaf)) { throw "Архив не найден: $ArchiveFile" }
    $fs = [IO.File]::Open($ArchiveFile, 'Open', 'Read', 'Read')
    $ok = $false
    try {
        $h = Read-WinUPBackupHeader $fs
        $keys = Get-WinUPBackupKeyBytes $Password $h.Salt $h.Iterations
        $aesKey = New-Object byte[] 32
        $macKey = New-Object byte[] 32
        [Array]::Copy($keys, 0, $aesKey, 0, 32)
        [Array]::Copy($keys, 32, $macKey, 0, 32)
        [Array]::Clear($keys, 0, $keys.Length)
        $hmac = New-Object System.Security.Cryptography.HMACSHA256(, $macKey)
        try {
            $fs.Position = 0
            $buffer = New-Object byte[] 65536
            $remaining = $script:WupHeaderLength + $h.CiphertextLength
            while ($remaining -gt 0) {
                $toRead = [Math]::Min($buffer.Length, $remaining)
                $read = $fs.Read($buffer, 0, $toRead)
                if ($read -le 0) { throw 'Архив повреждён: файл короче заголовка.' }
                [void]$hmac.TransformBlock($buffer, 0, $read, $null, 0)
                $remaining -= $read
            }
            [void]$hmac.TransformFinalBlock($buffer, 0, 0)
            $stored = New-Object byte[] 32
            if ($fs.Read($stored, 0, 32) -ne 32) { throw 'Архив повреждён: нет подписи HMAC.' }
            $computed = $hmac.Hash
            $diff = 0
            for ($i = 0; $i -lt 32; $i++) { $diff = $diff -bor ($computed[$i] -bxor $stored[$i]) }
            if ($diff -ne 0) {
                throw 'Неверный пароль или архив повреждён (проверка целостности HMAC не пройдена). Данные не изменялись.'
            }
        } finally {
            $hmac.Dispose()
            [Array]::Clear($macKey, 0, $macKey.Length)
        }
        $ok = $true
        return @{ Stream = $fs; Header = $h; AesKey = $aesKey }
    } finally {
        if (-not $ok) { $fs.Dispose() }
    }
}

function Protect-WinUPBackupArchive {
    <#
        Упаковывает папку копии в ZIP и шифрует в один архив .wupbak.
        Возвращает путь созданного архива. Пароль не сохраняется.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$SourceDirectory,
        [Parameter(Mandatory = $true)][string]$DestinationFile,
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Password,
        [ValidateRange(100000, 10000000)][int]$Iterations = $script:WupDefaultIterations
    )
    Assert-WinUPBackupPassword $Password
    if (-not (Test-Path -LiteralPath $SourceDirectory -PathType Container)) { throw "Папка копии не найдена: $SourceDirectory" }
    $srcFull = (Resolve-Path -LiteralPath $SourceDirectory).Path.TrimEnd('\')
    $dstFull = [IO.Path]::GetFullPath($DestinationFile)
    if ($dstFull.StartsWith($srcFull + '\', 'OrdinalIgnoreCase')) { throw 'Архив нельзя создавать внутри самой папки копии.' }

    $salt = New-Object byte[] 16
    $iv = New-Object byte[] 16
    $rng = New-Object System.Security.Cryptography.RNGCryptoServiceProvider
    try { $rng.GetBytes($salt); $rng.GetBytes($iv) } finally { $rng.Dispose() }
    $keys = Get-WinUPBackupKeyBytes $Password $salt $Iterations
    $aesKey = New-Object byte[] 32
    $macKey = New-Object byte[] 32
    [Array]::Copy($keys, 0, $aesKey, 0, 32)
    [Array]::Copy($keys, 32, $macKey, 0, 32)
    [Array]::Clear($keys, 0, $keys.Length)

    $zipTemp = Join-Path $env:TEMP ('winup-bak-' + [guid]::NewGuid().ToString('N') + '.zip')
    $aes = [System.Security.Cryptography.Aes]::Create()
    try {
        [IO.Compression.ZipFile]::CreateFromDirectory($srcFull, $zipTemp, [IO.Compression.CompressionLevel]::Optimal, $false)
        $aes.KeySize = 256; $aes.BlockSize = 128; $aes.Mode = 'CBC'; $aes.Padding = 'PKCS7'
        $aes.Key = $aesKey; $aes.IV = $iv
        $out = [IO.File]::Create($dstFull)
        $cs = $null
        try {
            $bw = New-Object IO.BinaryWriter($out)
            $bw.Write([Text.Encoding]::ASCII.GetBytes($script:WupMagicText))
            $bw.Write($script:WupFormatVersion)
            $bw.Write([uint32]$Iterations)
            $bw.Write([uint32]16); $bw.Write($salt)
            $bw.Write([uint32]16); $bw.Write($iv)
            $cipherLenPos = $out.Position
            $bw.Write([int64]0)   # место под длину шифртекста, заполняется ниже
            $bw.Flush()
            $cs = New-Object System.Security.Cryptography.CryptoStream($out, $aes.CreateEncryptor(), 'Write')
            $zipIn = [IO.File]::OpenRead($zipTemp)
            # FlushFinalBlock вместо Dispose: Dispose закрыл бы файловый поток до записи длины
            try { $zipIn.CopyTo($cs); $cs.FlushFinalBlock() } finally { $zipIn.Dispose() }
            $cipherLen = $out.Position - $cipherLenPos - 8
            $out.Position = $cipherLenPos
            $bw.Write([int64]$cipherLen)
            $bw.Flush()
        } finally { $out.Dispose(); if ($cs) { $cs.Dispose() } }
        # HMAC над заголовком и шифртекстом (весь текущий файл), подпись дописывается в конец
        $hmac = New-Object System.Security.Cryptography.HMACSHA256(, $macKey)
        $mac = $null
        $in = [IO.File]::OpenRead($dstFull)
        try {
            $buffer = New-Object byte[] 65536
            $read = 0
            while (($read = $in.Read($buffer, 0, $buffer.Length)) -gt 0) {
                [void]$hmac.TransformBlock($buffer, 0, $read, $null, 0)
            }
            [void]$hmac.TransformFinalBlock($buffer, 0, 0)
            $mac = $hmac.Hash
        } finally { $in.Dispose(); $hmac.Dispose() }
        $app = [IO.File]::Open($dstFull, 'Append', 'Write')
        try { $app.Write($mac, 0, $mac.Length) } finally { $app.Dispose() }
        return $dstFull
    } finally {
        $aes.Dispose()
        [Array]::Clear($aesKey, 0, $aesKey.Length)
        [Array]::Clear($macKey, 0, $macKey.Length)
        if (Test-Path -LiteralPath $zipTemp) { Remove-Item -LiteralPath $zipTemp -Force -ErrorAction SilentlyContinue }
    }
}

function Test-WinUPBackupArchive {
    <#
        Проверяет пароль и целостность архива (HMAC) БЕЗ расшифровки и распаковки.
        Возвращает $true; при неверном пароле/повреждении — понятное исключение.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$ArchiveFile,
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Password
    )
    $v = Open-WinUPBackupVerified $ArchiveFile $Password
    try { return $true } finally {
        $v.Stream.Dispose()
        [Array]::Clear($v.AesKey, 0, $v.AesKey.Length)
    }
}

function Expand-WinUPBackupArchive {
    <#
        Расшифровывает архив в папку. Сначала проверяются пароль и целостность
        (HMAC): при неверном пароле ничего не распаковывается и данные не меняются.
        Папка назначения должна быть пустой или отсутствовать.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$ArchiveFile,
        [Parameter(Mandatory = $true)][string]$DestinationDirectory,
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Password
    )
    $v = Open-WinUPBackupVerified $ArchiveFile $Password
    $zipTemp = Join-Path $env:TEMP ('winup-bak-' + [guid]::NewGuid().ToString('N') + '.zip')
    try {
        $aes = [System.Security.Cryptography.Aes]::Create()
        try {
            $aes.KeySize = 256; $aes.BlockSize = 128; $aes.Mode = 'CBC'; $aes.Padding = 'PKCS7'
            $aes.Key = $v.AesKey; $aes.IV = $v.Header.Iv
            # Читаем ровно cipherLen байт (в конце файла лежит HMAC — его расшифровывать нельзя).
            # CryptoStream в режиме Write с дешифратором преобразует только записанные байты.
            $v.Stream.Position = $script:WupHeaderLength
            $zipOut = [IO.File]::Create($zipTemp)
            try {
                $cs = New-Object System.Security.Cryptography.CryptoStream($zipOut, $aes.CreateDecryptor(), 'Write')
                try {
                    $buffer = New-Object byte[] 65536
                    $remaining = $v.Header.CiphertextLength
                    while ($remaining -gt 0) {
                        $toRead = [Math]::Min($buffer.Length, $remaining)
                        $read = $v.Stream.Read($buffer, 0, $toRead)
                        if ($read -le 0) { throw 'Архив повреждён: шифртекст короче заголовка.' }
                        $cs.Write($buffer, 0, $read)
                        $remaining -= $read
                    }
                } finally { $cs.Dispose() }
            } finally { $zipOut.Dispose() }
        } finally { $aes.Dispose() }
        # Защита от zip-slip: записи не должны выходить за папку назначения
        $zip = [IO.Compression.ZipFile]::OpenRead($zipTemp)
        try {
            foreach ($entry in $zip.Entries) {
                $name = $entry.FullName
                if ($name -match '(^|[\\/])\.\.([\\/]|$)' -or [IO.Path]::IsPathRooted($name)) {
                    throw 'Архив повреждён: небезопасные пути записей.'
                }
            }
        } finally { $zip.Dispose() }
        if (-not (Test-Path -LiteralPath $DestinationDirectory)) {
            New-Item -ItemType Directory -Path $DestinationDirectory -Force | Out-Null
        }
        [IO.Compression.ZipFile]::ExtractToDirectory($zipTemp, $DestinationDirectory)
        return $DestinationDirectory
    } finally {
        $v.Stream.Dispose()
        [Array]::Clear($v.AesKey, 0, $v.AesKey.Length)
        if (Test-Path -LiteralPath $zipTemp) { Remove-Item -LiteralPath $zipTemp -Force -ErrorAction SilentlyContinue }
    }
}

Export-ModuleMember -Function Protect-WinUPBackupArchive, Test-WinUPBackupArchive, Expand-WinUPBackupArchive
