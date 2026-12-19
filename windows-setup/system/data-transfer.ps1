#Requires -Version 5.1
<#
    Перенос данных — отдельная программа (запуск: «Перенос данных.bat»).

    Вкладки:
      1. Сохранить      — личные файлы, закладки браузеров, сохранения игр, Telegram, Wi-Fi,
                          сетевые диски и принтеры и т.д. Копия проверяется, пишется отчёт;
                          можно докопировать только новое в прошлую копию.
                          на флешку или другой диск. Структура:
                          <папка>\Перенос данных\<Имя пользователя>\<дата_время>\<Категория>\...
                          Опционально копия шифруется паролем (AES-256, архив .wupbak):
                          без пароля восстановление невозможно, пароль не сохраняется.
      2. Восстановить   — вернуть сохранённое на этот (например, переустановленный) компьютер.
      3. Игры Steam     — найти библиотеки Steam на других дисках и подключить их к Steam,
                          чтобы после переустановки ничего не перекачивать.
      4. Папки на другой диск — перенести Рабочий стол, Документы, Загрузки и т.д. на D:\,
                          чтобы при следующей переустановке ничего не терялось.
#>
param([string]$OrigUser = '')   # кто запустил программу до повышения прав (для проверки профиля)

$ErrorActionPreference = 'Stop'
$ProgressPreference    = 'SilentlyContinue'

# ---------------------------------------------------------------------------
#  Права администратора (нужны для Wi-Fi-профилей и копирования системных папок)
# ---------------------------------------------------------------------------
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).
    IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) {
    try {
        # Передаём имя текущего (непривилегированного) пользователя: если UAC одобрит ДРУГОЙ
        # админ, повышенный процесс пойдёт под его профилем — ниже предупредим о несовпадении.
        Start-Process powershell.exe -Verb RunAs -ArgumentList '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$PSCommandPath`"", '-OrigUser', "`"$env:USERNAME`""
    } catch {
        Write-Host 'Нужны права администратора: в окне Windows нажмите «Да».' -ForegroundColor Red
        Read-Host 'Нажмите Enter, чтобы закрыть' | Out-Null
    }
    exit
}

# Прячем консольное окно — это графическая программа, консоль пользователю не нужна
if (-not ('ConHideDT' -as [type])) {
    Add-Type -Namespace '' -Name 'ConHideDT' -MemberDefinition @'
[DllImport("kernel32.dll")] public static extern System.IntPtr GetConsoleWindow();
[DllImport("user32.dll")]   public static extern bool ShowWindow(System.IntPtr hWnd, int nCmdShow);
'@
}
try { [void][ConHideDT]::ShowWindow([ConHideDT]::GetConsoleWindow(), 0) } catch {}

Add-Type -AssemblyName System.Windows.Forms, System.Drawing

# Если программу запустил один пользователь, а права дал ДРУГОЙ админ (своими данными для UAC),
# то все HKCU, Wi-Fi-профили и перенос папок пойдут по профилю админа — это «не тот» человек,
# и в «бэкап» попали бы чужие данные. Предупреждаем и даём отменить.
if ($OrigUser -and $OrigUser -ne $env:USERNAME) {
    $m = "Программу запустил пользователь «$OrigUser», а права администратора выданы под «$env:USERNAME».`n`n" +
         "Данные (файлы, закладки, Wi-Fi, папки профиля) будут браться у «$env:USERNAME», а не у «$OrigUser».`n`n" +
         'Продолжить всё равно?'
    if ([Windows.Forms.MessageBox]::Show($m, 'Перенос данных — внимание', 'YesNo', 'Warning') -ne [Windows.Forms.DialogResult]::Yes) { exit }
}
[Windows.Forms.Application]::EnableVisualStyles()

# Шифрование резервных копий (AES-256-CBC + HMACSHA256, PBKDF2). Пароль нигде не сохраняется.
$script:CryptoModulePath = Join-Path $PSScriptRoot 'WinUP.BackupCrypto.psm1'
if (-not (Test-Path -LiteralPath $script:CryptoModulePath)) {
    [Windows.Forms.MessageBox]::Show("Не найден модуль шифрования: $script:CryptoModulePath", 'Перенос данных', 'OK', 'Error') | Out-Null
    exit
}
Import-Module $script:CryptoModulePath -Force -ErrorAction Stop

# ---------------------------------------------------------------------------
#  Операции. Этот код выполняется в фоновом потоке (чтобы окно не зависало),
#  поэтому он оформлен текстом и подключается туда целиком.
#  Сообщения в окно: Say 'OK'|'SKIP'|'WARN'|'FAIL'|'INFO' 'текст'
# ---------------------------------------------------------------------------
$OpsCode = {
    # =======================================================================
    #  НАСТРОЙКИ — меняйте здесь
    # =======================================================================
    # Сохранения игр вне «Документов». Base: USERPROFILE, APPDATA (Roaming), LOCALAPPDATA (Local),
    # LOCALLOW (AppData\LocalLow), DOCUMENTS, PROGRAMFILESX86. Копируется только то, что есть на ПК.
    # Многие игры Steam, Epic и др. и так хранят сохранения в облаке.
    $GameSaves = @(
        @{ Game = 'Все игры с папкой Saved Games';      Base = 'USERPROFILE';  Rel = 'Saved Games' }
        @{ Game = 'Игры в Документах\My Games';        Base = 'DOCUMENTS';    Rel = 'My Games' }
        @{ Game = 'Игры в Документах\Saved Games';     Base = 'DOCUMENTS';    Rel = 'Saved Games' }
        @{ Game = 'GTA V';                              Base = 'DOCUMENTS';    Rel = 'Rockstar Games\GTA V\Profiles' }
        @{ Game = 'Red Dead Redemption 2';              Base = 'DOCUMENTS';    Rel = 'Rockstar Games\Red Dead Redemption 2\Profiles' }
        @{ Game = 'The Witcher 3';                      Base = 'DOCUMENTS';    Rel = 'The Witcher 3\gamesaves' }
        @{ Game = 'Paradox (EU4, HoI4, CK3, Stellaris)'; Base = 'DOCUMENTS';   Rel = 'Paradox Interactive' }
        @{ Game = 'Elden Ring';                         Base = 'APPDATA';      Rel = 'EldenRing' }
        @{ Game = 'Dark Souls III';                     Base = 'APPDATA';      Rel = 'DarkSoulsIII' }
        @{ Game = 'Sekiro';                             Base = 'APPDATA';      Rel = 'Sekiro' }
        @{ Game = 'Stardew Valley';                     Base = 'APPDATA';      Rel = 'StardewValley\Saves' }
        @{ Game = 'Minecraft (миры)';                   Base = 'APPDATA';      Rel = '.minecraft\saves' }
        @{ Game = 'Factorio';                           Base = 'APPDATA';      Rel = 'Factorio\saves' }
        @{ Game = "Baldur's Gate 3";                    Base = 'LOCALAPPDATA'; Rel = 'Larian Studios' }
        @{ Game = 'Satisfactory';                       Base = 'LOCALAPPDATA'; Rel = 'FactoryGame\Saved\SaveGames' }
        @{ Game = 'Palworld';                           Base = 'LOCALAPPDATA'; Rel = 'Pal\Saved\SaveGames' }
        @{ Game = 'Hollow Knight';                      Base = 'LOCALLOW';     Rel = 'Team Cherry' }
        @{ Game = 'Valheim';                            Base = 'LOCALLOW';     Rel = 'IronGate' }
        @{ Game = 'Subnautica';                         Base = 'LOCALLOW';     Rel = 'Unknown Worlds' }
        @{ Game = 'Игры Ubisoft Connect';               Base = 'PROGRAMFILESX86'; Rel = 'Ubisoft\Ubisoft Game Launcher\savegames' }
    )

    # Что не копировать при сохранении: кэши, временные и восстановимые папки (по имени, на любой глубине)
    $ExcludeDirs  = @('node_modules', '__pycache__', '.cache', 'Cache', 'Code Cache', 'GPUCache', 'cache2',
                      'Temp', 'tmp', '.venv', 'venv', '$RECYCLE.BIN', 'System Volume Information')
    $ExcludeFiles = @('*.tmp', '~$*', 'Thumbs.db', '*.crdownload', '*.part', '*.partial')
    # =======================================================================

    function Say([string]$Status, [string]$Text) { [void]$Shared.Log.Add("$Status|$Text") }
    # Внешняя программа без исключений из-за вывода в stderr (особенность PowerShell 5.1)
    function Invoke-Native([string]$Exe) { $ErrorActionPreference = 'Continue'; & $Exe @args 2>&1 | Out-Null }
    function Set-State([string]$Text) { $Shared.State = $Text }

    # Что сохраняем. Kind: Folder — папка целиком; Items — отдельные файлы/папки; Special — своя логика.
    function Get-Categories {
        $home_ = $env:USERPROFILE
        $docs  = [Environment]::GetFolderPath('MyDocuments')
        @(
            [pscustomobject]@{ Key = 'Desktop';   Name = 'Рабочий стол'; Kind = 'Folder'; Path = [Environment]::GetFolderPath('Desktop'); Default = $true }
            [pscustomobject]@{ Key = 'Documents'; Name = 'Документы';    Kind = 'Folder'; Path = $docs; Default = $true }
            [pscustomobject]@{ Key = 'Pictures';  Name = 'Изображения';  Kind = 'Folder'; Path = [Environment]::GetFolderPath('MyPictures'); Default = $true }
            [pscustomobject]@{ Key = 'Videos';    Name = 'Видео';        Kind = 'Folder'; Path = [Environment]::GetFolderPath('MyVideos'); Default = $true }
            [pscustomobject]@{ Key = 'Music';     Name = 'Музыка';       Kind = 'Folder'; Path = [Environment]::GetFolderPath('MyMusic'); Default = $true }
            [pscustomobject]@{ Key = 'Downloads'; Name = 'Загрузки';     Kind = 'Folder'; Path = (Get-DownloadsPath); Default = $false }
            [pscustomobject]@{ Key = 'Browsers';  Name = 'Закладки браузеров (Chrome, Edge, Яндекс, Opera) и Firefox целиком'; Kind = 'Items'; Items = (Get-BrowserItems); Default = $true }
            [pscustomobject]@{ Key = 'Games';     Name = 'Сохранения игр'; Kind = 'Items'; Default = $true; Items = $GameSaves }
            [pscustomobject]@{ Key = 'Telegram';  Name = 'Telegram (вход без кода, без кэша)'; Kind = 'Items'; Default = $true; Items = @(
                @{ Base = 'APPDATA'; Rel = 'Telegram Desktop\tdata'; Exclude = @('user_data', 'user_data#*', 'emoji', 'dumps', 'temp') }
            ) }
            [pscustomobject]@{ Key = 'Ssh';       Name = 'Ключи SSH (.ssh)'; Kind = 'Items'; Default = $true; Items = @(@{ Base = 'USERPROFILE'; Rel = '.ssh' }) }
            [pscustomobject]@{ Key = 'Wifi';      Name = 'Сети Wi-Fi с паролями'; Kind = 'Special'; Default = $true }
            [pscustomobject]@{ Key = 'Network';   Name = 'Сетевые диски и принтеры'; Kind = 'Special'; Default = $true }
            [pscustomobject]@{ Key = 'Apps';      Name = 'Список установленных программ'; Kind = 'Special'; Default = $true }
        )
    }

    function Get-DownloadsPath {
        $p = (Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\User Shell Folders' -ErrorAction SilentlyContinue).'{374DE290-123F-4565-9164-39C4925E467B}'
        if ($p) { [Environment]::ExpandEnvironmentVariables($p) } else { Join-Path $env:USERPROFILE 'Downloads' }
    }

    function Resolve-Base([string]$Base) {
        switch ($Base) {
            'USERPROFILE'  { $env:USERPROFILE }
            'APPDATA'      { $env:APPDATA }
            'LOCALAPPDATA' { $env:LOCALAPPDATA }
            'DOCUMENTS'    { [Environment]::GetFolderPath('MyDocuments') }
            'LOCALLOW'     { Join-Path $env:USERPROFILE 'AppData\LocalLow' }
            'PROGRAMFILESX86' { ${env:ProgramFiles(x86)} }
        }
    }

    # Закладки Chromium-браузеров (каждый профиль) и профиль Firefox целиком.
    # Пароли Chrome/Edge/Яндекса привязаны к Windows и на новой системе не расшифруются —
    # их переносят через синхронизацию аккаунта браузера или экспорт паролей в самом браузере.
    function Get-BrowserItems {
        $items = @()
        $chromium = @(
            @{ Base = 'LOCALAPPDATA'; Rel = 'Google\Chrome\User Data' }
            @{ Base = 'LOCALAPPDATA'; Rel = 'Microsoft\Edge\User Data' }
            @{ Base = 'LOCALAPPDATA'; Rel = 'Yandex\YandexBrowser\User Data' }
        )
        foreach ($b in $chromium) {
            $root = Join-Path (Resolve-Base $b.Base) $b.Rel
            foreach ($bm in Get-ChildItem $root -Filter 'Bookmarks' -Recurse -Depth 1 -File -ErrorAction SilentlyContinue) {
                $items += @{ Base = $b.Base; Rel = $bm.FullName.Substring((Resolve-Base $b.Base).Length + 1) }
            }
        }
        # Opera, Opera GX и будущие профили: Opera GX живёт в «Opera GX Stable», а не «Opera Stable» —
        # перебираем все профили *Stable*, иначе у пользователей Opera GX закладки не сохранялись.
        $operaRoot = Join-Path $env:APPDATA 'Opera Software'
        foreach ($bm in (Get-ChildItem $operaRoot -Filter 'Bookmarks' -Recurse -Depth 1 -File -ErrorAction SilentlyContinue |
                         Where-Object { $_.Directory.Name -like '*Stable*' })) {
            $items += @{ Base = 'APPDATA'; Rel = $bm.FullName.Substring((Resolve-Base 'APPDATA').Length + 1) }
        }
        if (Test-Path (Join-Path $env:APPDATA 'Mozilla\Firefox')) {
            $items += @{ Base = 'APPDATA'; Rel = 'Mozilla\Firefox' }
        }
        return $items
    }

    function Get-SizeBytes([string]$Path) {
        if (-not (Test-Path -LiteralPath $Path)) { return 0 }
        $i = Get-Item -LiteralPath $Path -Force
        if (-not $i.PSIsContainer) { return $i.Length }
        $s = (Get-ChildItem -LiteralPath $Path -Recurse -File -Force -ErrorAction SilentlyContinue | Measure-Object Length -Sum).Sum
        if ($s) { $s } else { 0 }
    }

    # Полный путь элемента или $null, если базовой папки на этом ПК нет
    function Resolve-Item($It) {
        $b = Resolve-Base $It.Base
        if ($b) { Join-Path $b $It.Rel }
    }

    function Get-CategorySize($c) {
        switch ($c.Kind) {
            'Folder' { if ($c.Path) { Get-SizeBytes $c.Path } else { 0 } }
            'Items'  { ($c.Items | ForEach-Object { $p = Resolve-Item $_; if ($p) { Get-SizeBytes $p } } | Measure-Object -Sum).Sum }
            default  { 0 }
        }
    }

    # Аргументы robocopy с исключениями: $Skip — дополнительные папки (например, кэш Telegram).
    # $UseExcludes — применять общие исключения (при сохранении — да, при восстановлении не нужно)
    # $Quote: $true — пути в кавычках, для Start-Process -ArgumentList (Copy-Tree);
    #         $false — сырые строки, для прямого вызова & robocopy. PS 5.1 закавычивает
    #         аргументы со пробелами сам (ровно один раз); если передать уже закавыченные,
    #         получается ""путь"" — robocopy разбирает его в мусорный путь + маску, и пробный
    #         прогон проверки копии (Test-TreeCopy) ничего не находит → ложное «всё проверено».
    function Get-RoboArgs([string]$From, [string]$To, [string[]]$Skip, [bool]$UseExcludes, [bool]$Quote = $true) {
        $a = if ($Quote) { @("`"$From`"", "`"$To`"") } else { @($From, $To) }
        $a += @('/E', '/R:1', '/W:1', '/XJ', '/NP', '/NJH', '/NJS')
        $dirs = @($Skip | Where-Object { $_ })
        if ($UseExcludes) { $dirs += $ExcludeDirs }
        if ($dirs) { $a += '/XD'; $a += $dirs | ForEach-Object { if ($Quote) { "`"$_`"" } else { $_ } } }
        if ($UseExcludes -and $ExcludeFiles) { $a += '/XF'; $a += $ExcludeFiles | ForEach-Object { if ($Quote) { "`"$_`"" } else { $_ } } }
        return $a
    }

    # Копирование папки через встроенный robocopy (быстро, надёжно, с повтором при ошибках).
    # Уже скопированные и не изменившиеся файлы пропускаются — так работает докопирование.
    function Copy-Tree([string]$From, [string]$To, [string[]]$Skip = @(), [switch]$KeepNewer, [switch]$NoExcludes) {
        $a = (Get-RoboArgs $From $To $Skip (-not $NoExcludes)) + @('/MT:8', '/NFL', '/NDL', '/COPY:DAT', '/DCOPY:T')
        if ($KeepNewer) { $a += '/XO' }
        $p = Start-Process "$env:SystemRoot\System32\robocopy.exe" -ArgumentList $a -WindowStyle Hidden -Wait -PassThru
        return ($p.ExitCode -lt 8)   # robocopy: 0-7 — успех, 8 и выше — ошибки
    }

    # Проверка копии: сколько файлов из источника отсутствует в копии или отличается от неё
    # (пробный прогон robocopy без копирования). Возвращает список таких файлов.
    function Test-TreeCopy([string]$From, [string]$To, [string[]]$Skip = @()) {
        # /XX — не учитывать файлы, которые есть только в копии (например, удалённые с ПК после прошлого сохранения)
        # Сырые пути ($Quote=$false): при прямом вызове & robocopy кавычит сам
        $a = (Get-RoboArgs $From $To $Skip $true $false) + @('/L', '/XX', '/NDL', '/NC', '/NS', '/FP')
        $ErrorActionPreference = 'Continue'
        @(& "$env:SystemRoot\System32\robocopy.exe" @a 2>&1 | ForEach-Object { "$_".Trim() } | Where-Object { $_ })
    }

    function Get-FileCount([string]$Path) {
        if (-not (Test-Path -LiteralPath $Path)) { return 0 }
        if (-not (Get-Item -LiteralPath $Path -Force).PSIsContainer) { return 1 }
        @(Get-ChildItem -LiteralPath $Path -Recurse -File -Force -ErrorAction SilentlyContinue).Count
    }

    function Copy-Item1([string]$From, [string]$To, [string[]]$Skip = @(), [switch]$KeepNewer, [switch]$NoExcludes) {
        if ((Get-Item -LiteralPath $From -Force).PSIsContainer) { return (Copy-Tree $From $To $Skip -KeepNewer:$KeepNewer -NoExcludes:$NoExcludes) }
        New-Item -ItemType Directory -Path (Split-Path $To) -Force | Out-Null
        if ($KeepNewer -and (Test-Path -LiteralPath $To) -and (Get-Item -LiteralPath $To).LastWriteTime -gt (Get-Item -LiteralPath $From).LastWriteTime) { return $true }
        Copy-Item -LiteralPath $From -Destination $To -Force
        return $true
    }

    # Удаление содержимого папки БЕЗ захода внутрь junction/символических ссылок.
    # PS 5.1 Remove-Item -Recurse рекурсирует сквозь reparse point (исправлено только в PS 6.1)
    # и стирает содержимое ЦЕЛИ ссылки — вне переносимой папки. Здесь точки соединения удаляются
    # как ссылки (цель не трогаем), в обычные папки заходим рекурсией. Саму $Path не удаляем.
    function Remove-TreeNoJunction([string]$Path) {
        foreach ($item in @(Get-ChildItem -LiteralPath $Path -Force -ErrorAction SilentlyContinue)) {
            try {
                if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) {
                    if ($item.PSIsContainer) { [IO.Directory]::Delete($item.FullName, $false) }
                    else { [IO.File]::Delete($item.FullName) }
                } elseif ($item.PSIsContainer) {
                    Remove-TreeNoJunction $item.FullName
                    [IO.Directory]::Delete($item.FullName, $false)
                } else {
                    if ($item.IsReadOnly) { $item.IsReadOnly = $false }
                    [IO.File]::Delete($item.FullName)
                }
            } catch { }   # остатки в старой папке некритичны: перенос уже состоялся (SHSetKnownFolderPath)
        }
    }

    function Format-Size($b) { if ($b -ge 1GB) { '{0:N1} ГБ' -f ($b / 1GB) } else { '{0:N0} МБ' -f ($b / 1MB) } }

    # ---------------- Защита копии паролем ----------------
    # Шифрует только что созданную папку копии в один архив .wupbak, проверяет его
    # целостность тем же паролем и лишь затем удаляет открытую папку. При любой
    # ошибке открытая папка остаётся — данные не теряются. Пароль не сохраняется.
    function Protect-BackupCopy([string]$Root, [string]$Password) {
        if (-not $Root -or -not (Test-Path -LiteralPath $Root)) { Say 'FAIL' 'Нечего шифровать: папка копии не найдена'; return }
        $archive = "$Root.wupbak"
        Set-State 'Шифрую копию (AES-256)...'
        try {
            Protect-WinUPBackupArchive -SourceDirectory $Root -DestinationFile $archive -Password $Password | Out-Null
            Set-State 'Проверяю зашифрованный архив...'
            if (-not (Test-WinUPBackupArchive -ArchiveFile $archive -Password $Password)) { throw 'проверка целостности не пройдена' }
        } catch {
            Say 'FAIL' "Копия сохранена БЕЗ шифрования: $($_.Exception.Message). Открытая папка оставлена — зашифруйте её повторно."
            if (Test-Path -LiteralPath $archive) { Remove-Item -LiteralPath $archive -Force -ErrorAction SilentlyContinue }
            return
        }
        # Открытая папка больше не нужна: данные теперь в зашифрованном архиве.
        # Через Remove-TreeNoJunction — чтобы не пройти сквозь junction, если он вдруг появился.
        Remove-TreeNoJunction $Root
        try { [IO.Directory]::Delete($Root, $false) } catch {}
        Say 'OK' "Копия зашифрована: $(Split-Path $archive -Leaf). БЕЗ ПАРОЛЯ ВОССТАНОВИТЬ ЕЁ НЕВОЗМОЖНО — пароль не сохранён."
        Set-State 'Копия зашифрована'
    }

    # Разблокировка архива для восстановления: сначала проверка пароля и целостности
    # (HMAC, без распаковки), затем расшифровка во временную папку. Неверный пароль
    # не трогает данные. Временная папка удаляется после восстановления/при выходе.
    function Unlock-BackupArchive([string]$Archive, [string]$Password) {
        Set-State 'Проверяю пароль и целостность архива...'
        try {
            Test-WinUPBackupArchive -ArchiveFile $Archive -Password $Password | Out-Null
        } catch {
            $Shared.UnlockError = $_.Exception.Message
            Say 'FAIL' $_.Exception.Message
            return
        }
        $temp = Join-Path $env:TEMP ('WinUP-restore-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        Set-State 'Расшифровываю копию во временную папку...'
        try {
            Expand-WinUPBackupArchive -ArchiveFile $Archive -DestinationDirectory $temp -Password $Password | Out-Null
        } catch {
            $Shared.UnlockError = $_.Exception.Message
            Say 'FAIL' "Не удалось расшифровать архив: $($_.Exception.Message)"
            if (Test-Path -LiteralPath $temp) {
                Remove-TreeNoJunction $temp
                try { [IO.Directory]::Delete($temp, $false) } catch {}
            }
            return
        }
        $Shared.RestoreTempRoot = $temp
        Say 'OK' 'Пароль верный, архив цел. Копия расшифрована во временную папку — она будет удалена после восстановления.'
    }

    # ---------------- Сохранение ----------------
    # $Update — докопировать в последнюю копию этого пользователя (только новое и изменённое)
    function Invoke-Backup([string]$Target, [string[]]$Keys, [bool]$Update) {
        $stamp  = Get-Date -Format 'yyyy-MM-dd_HH-mm'
        $userDir = Join-Path $Target "Перенос данных\$env:USERNAME"
        $root = Join-Path $userDir $stamp
        $old = $null
        if ($Update) {
            $old = Get-ChildItem $userDir -Directory -ErrorAction SilentlyContinue |
                Where-Object { Test-Path (Join-Path $_.FullName 'manifest.json') } | Sort-Object Name -Descending | Select-Object -First 1
        }
        if ($old) {
            # Папку прошлой копии переименовываем в текущую дату и докопируем в неё
            if ($old.Name -ne $stamp) { Rename-Item $old.FullName $stamp }
            Say 'INFO' "Докопирую в прошлую копию от $($old.Name) — только новое и изменённое"
        } else {
            if ($Update) { Say 'INFO' 'Прошлой копии нет — делаю полную' }
            New-Item -ItemType Directory -Path $root -Force | Out-Null
        }
        Say 'INFO' "Сохраняю в: $root"
        $Shared.LastBackupRoot = $root   # для последующего шифрования (Protect-BackupCopy)
        $manifest = [ordered]@{ User = $env:USERNAME; Computer = $env:COMPUTERNAME; Date = (Get-Date -Format 's'); Categories = @() }
        $prevCats = @()
        if ($old) {
            try { $prevCats = @((Get-Content (Join-Path $root 'manifest.json') -Raw -Encoding UTF8 | ConvertFrom-Json).Categories) } catch {}
        }
        $report = New-Object System.Collections.Generic.List[string]
        $report.Add("Сохранение: $env:USERNAME, компьютер $env:COMPUTERNAME, $(Get-Date -Format 'dd.MM.yyyy HH:mm')")
        $report.Add("Папка: $root"); $report.Add('')

        $cats = Get-Categories | Where-Object { $_.Key -in $Keys }
        $i = 0
        foreach ($c in $cats) {
            $i++
            Set-State "Сохраняю ($i из $($cats.Count)): $($c.Name)"
            $dest = Join-Path $root $c.Name.Split('(')[0].Trim()
            $entry = [ordered]@{ Key = $c.Key; Folder = (Split-Path $dest -Leaf); Items = @() }
            try {
                $missing = @()
                $saved = $true
                if ($c.Kind -eq 'Folder') {
                    if (-not $c.Path -or -not (Test-Path -LiteralPath $c.Path)) { Say 'SKIP' "$($c.Name) — папки нет"; continue }
                    # Папка перенаправлена в OneDrive: /COPY:DAT читает каждый «только в облаке»
                    # placeholder и тянет его на (обычно маленькую) флешку — часы «зависания» и
                    # переполнение. Эти файлы и так в облаке — пропускаем (как в Move-UserFolders).
                    if ($c.Path -match 'OneDrive') { Say 'SKIP' "$($c.Name) — папка в OneDrive, файлы уже в облаке (на флешку не копирую)"; continue }
                    [void](Copy-Tree $c.Path $dest)
                    Set-State "Проверяю копию: $($c.Name)"
                    $missing = Test-TreeCopy $c.Path $dest
                } elseif ($c.Kind -eq 'Items') {
                    $n = 0
                    foreach ($it in $c.Items) {
                        $src = Resolve-Item $it
                        if (-not $src -or -not (Test-Path -LiteralPath $src)) { continue }
                        $to = Join-Path $dest (Join-Path $it.Base $it.Rel)
                        [void](Copy-Item1 $src $to $it.Exclude)
                        $n++; $entry.Items += @{ Base = $it.Base; Rel = $it.Rel }
                        if ((Get-Item -LiteralPath $src -Force).PSIsContainer) { $missing += Test-TreeCopy $src $to $it.Exclude }
                        elseif (-not (Test-Path -LiteralPath $to)) { $missing += $src }
                    }
                    if (-not $n) { Say 'SKIP' "$($c.Name) — нечего сохранять"; $saved = $false }
                } else {
                    New-Item -ItemType Directory -Path $dest -Force | Out-Null
                    switch ($c.Key) {
                        'Wifi' {
                            Invoke-Native "$env:SystemRoot\System32\netsh.exe" wlan export profile key=clear "folder=$dest"
                            $cnt = @(Get-ChildItem $dest -Filter '*.xml' -ErrorAction SilentlyContinue).Count
                            if ($cnt) { Say 'OK' "Сети Wi-Fi — сохранено $cnt (пароли внутри открытым текстом — храните копию бережно)"; $report.Add("[ OK ] Сети Wi-Fi: $cnt") }
                            else { Say 'SKIP' 'Сети Wi-Fi — сохранённых сетей нет'; $saved = $false }
                        }
                        'Network' {
                            # Сетевые диски пользователя (постоянные подключения) и сетевые принтеры
                            $drives = @(Get-ChildItem 'HKCU:\Network' -ErrorAction SilentlyContinue | ForEach-Object {
                                [pscustomobject]@{ Letter = $_.PSChildName; Path = (Get-ItemProperty $_.PSPath).RemotePath }
                            } | Where-Object { $_.Path })
                            $printers = @()
                            try { $printers = @(Get-Printer -ErrorAction Stop | Select-Object Name, Type, DriverName, PortName) } catch {}
                            [pscustomobject]@{ Drives = $drives; Printers = $printers } | ConvertTo-Json -Depth 4 |
                                Set-Content (Join-Path $dest 'сеть.json') -Encoding UTF8
                            $net = @($printers | Where-Object { $_.Type -eq 'Connection' })
                            $loc = @($printers | Where-Object { $_.Type -ne 'Connection' -and $_.Name -notmatch 'Microsoft|OneNote|Fax|PDF|XPS' })
                            if ($drives -or $net -or $loc) {
                                Say 'OK' "Сетевые диски: $($drives.Count), сетевые принтеры: $($net.Count), локальные принтеры (только список): $($loc.Count)"
                                $report.Add("[ OK ] Сетевые диски: $(($drives | ForEach-Object { "$($_.Letter): $($_.Path)" }) -join ', ')")
                                $report.Add("[ OK ] Принтеры: $(($printers | ForEach-Object { $_.Name }) -join ', ')")
                            } else { Say 'SKIP' 'Сетевых дисков и принтеров нет'; $saved = $false }
                        }
                        'Apps' {
                            $keys = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
                                    'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*',
                                    'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*'
                            Get-ItemProperty $keys -ErrorAction SilentlyContinue |
                                Where-Object { $_.DisplayName -and -not $_.SystemComponent -and -not $_.ParentKeyName } |
                                Sort-Object DisplayName -Unique |
                                ForEach-Object { "$($_.DisplayName)`t$($_.DisplayVersion)`t$($_.Publisher)" } |
                                Set-Content (Join-Path $dest 'программы.txt') -Encoding UTF8
                            if (Get-Command winget -ErrorAction SilentlyContinue) {
                                Invoke-Native 'winget' export -o (Join-Path $dest 'winget.json') --accept-source-agreements
                            }
                            Say 'OK' 'Список программ сохранён (программы.txt; winget.json — для установки одной командой)'
                            $report.Add('[ OK ] Список программ')
                        }
                    }
                }
                if ($c.Kind -in 'Folder', 'Items' -and $saved) {
                    $files = Get-FileCount $dest; $size = Format-Size (Get-SizeBytes $dest)
                    if ($missing) {
                        Say 'WARN' "$($c.Name) — сохранено $files файлов ($size), но $($missing.Count) не скопировано (заняты другой программой?) — список в отчёте"
                        $report.Add("[ !! ] $($c.Name): $files файлов, $size; НЕ скопировано: $($missing.Count)")
                        $missing | Select-Object -First 200 | ForEach-Object { $report.Add("         $_") }
                    } else {
                        Say 'OK' "$($c.Name) — сохранено и проверено: $files файлов, $size"
                        $report.Add("[ OK ] $($c.Name): $files файлов, $size — проверено")
                    }
                }
                if ($saved) { $manifest.Categories += $entry }
            } catch { Say 'FAIL' "$($c.Name) — ошибка: $($_.Exception.Message)"; $report.Add("[FAIL] $($c.Name): $($_.Exception.Message)") }
        }
        # Категории из прошлой копии, которые в этот раз не выбирали, остаются в ней
        foreach ($pc in $prevCats) {
            if ($pc.Key -notin @($manifest.Categories | ForEach-Object { $_.Key })) { $manifest.Categories += $pc }
        }
        $manifest | ConvertTo-Json -Depth 6 | Set-Content (Join-Path $root 'manifest.json') -Encoding UTF8
        $report.Add(''); $report.Add("Всего в копии: $(Format-Size (Get-SizeBytes $root))")
        $report | Set-Content (Join-Path $root 'отчёт.txt') -Encoding UTF8
        Say 'OK' "Готово. Всего в копии: $(Format-Size (Get-SizeBytes $root)). Отчёт: отчёт.txt в папке копии"
        Set-State 'Сохранение завершено'
    }

    # ---------------- Восстановление ----------------
    function Invoke-Restore([string]$Root, [string[]]$Keys) {
        $m = Get-Content (Join-Path $Root 'manifest.json') -Raw -Encoding UTF8 | ConvertFrom-Json
        $cats = Get-Categories
        # Браузеры и Telegram перезапишут свои файлы при закрытии — закрываем их
        foreach ($p in 'chrome', 'msedge', 'browser', 'opera', 'firefox', 'Telegram') {
            Get-Process $p -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
        }
        $sel = @($m.Categories | Where-Object { $_.Key -in $Keys })
        $i = 0
        foreach ($e in $sel) {
            $i++
            $c = $cats | Where-Object { $_.Key -eq $e.Key } | Select-Object -First 1
            $name = if ($c) { $c.Name } else { $e.Key }
            Set-State "Восстанавливаю ($i из $($sel.Count)): $name"
            $src = Join-Path $Root $e.Folder
            try {
                if (-not (Test-Path -LiteralPath $src)) { Say 'SKIP' "$name — в копии нет"; continue }
                if ($c.Kind -eq 'Folder') {
                    $ok = Copy-Tree $src $c.Path -KeepNewer -NoExcludes
                    if ($ok) { Say 'OK' "$name — восстановлено в $($c.Path)" } else { Say 'WARN' "$name — часть файлов не восстановлена" }
                } elseif ($e.Key -eq 'Wifi') {
                    $n = 0
                    foreach ($x in Get-ChildItem $src -Filter '*.xml') {
                        Invoke-Native "$env:SystemRoot\System32\netsh.exe" wlan add profile "filename=$($x.FullName)" user=all
                        if ($LASTEXITCODE -eq 0) { $n++ }
                    }
                    if ($n) { Say 'OK' "Сети Wi-Fi — добавлено $n" } else { Say 'WARN' 'Сети Wi-Fi не добавлены (нет Wi-Fi-адаптера?)' }
                } elseif ($e.Key -eq 'Network') {
                    $net = Get-Content (Join-Path $src 'сеть.json') -Raw -Encoding UTF8 | ConvertFrom-Json
                    foreach ($d in @($net.Drives)) {
                        # Постоянное подключение пользователя: Windows подключит диск при следующем входе
                        $k = "HKCU:\Network\$($d.Letter)"
                        if (Test-Path $k) { Say 'SKIP' "Диск $($d.Letter): уже подключён"; continue }
                        New-Item $k -Force | Out-Null
                        New-ItemProperty $k -Name RemotePath     -Value $d.Path -PropertyType String -Force | Out-Null
                        New-ItemProperty $k -Name UserName       -Value 0 -PropertyType DWord -Force | Out-Null
                        New-ItemProperty $k -Name ProviderName   -Value 'Microsoft Windows Network' -PropertyType String -Force | Out-Null
                        New-ItemProperty $k -Name ProviderType   -Value 0x20000 -PropertyType DWord -Force | Out-Null
                        New-ItemProperty $k -Name ConnectionType -Value 1 -PropertyType DWord -Force | Out-Null
                        New-ItemProperty $k -Name DeferFlags     -Value 4 -PropertyType DWord -Force | Out-Null
                        Say 'OK' "Сетевой диск $($d.Letter): $($d.Path) — подключится при следующем входе в Windows"
                    }
                    foreach ($pr in @($net.Printers | Where-Object { $_.Type -eq 'Connection' })) {
                        try { Add-Printer -ConnectionName $pr.Name -ErrorAction Stop; Say 'OK' "Принтер $($pr.Name) подключён" }
                        catch { Say 'WARN' "Принтер $($pr.Name) не подключён (сервер недоступен?)" }
                    }
                    $loc = @($net.Printers | Where-Object { $_.Type -ne 'Connection' -and $_.Name -notmatch 'Microsoft|OneNote|Fax|PDF|XPS' })
                    if ($loc) { Say 'INFO' ('Локальные принтеры (подключите и поставьте драйвер вручную): ' + (($loc | ForEach-Object { $_.Name }) -join ', ')) }
                } elseif ($e.Key -eq 'Apps') {
                    Say 'INFO' "Список программ: $(Join-Path $src 'программы.txt')"
                    if ((Test-Path (Join-Path $src 'winget.json')) -and $Shared.InstallApps) {
                        Set-State 'Устанавливаю программы из списка (winget), это может быть долго'
                        Invoke-Native 'winget' import -i (Join-Path $src 'winget.json') --accept-package-agreements --accept-source-agreements --ignore-unavailable
                        Say 'OK' 'Программы из списка установлены (те, что нашлись в winget)'
                    }
                } else {
                    $n = 0
                    foreach ($it in $e.Items) {
                        $from = Join-Path $src (Join-Path $it.Base $it.Rel)
                        $to   = Resolve-Item $it
                        if ($to -and (Test-Path -LiteralPath $from)) { if (Copy-Item1 $from $to -KeepNewer -NoExcludes) { $n++ } }
                    }
                    if ($n) { Say 'OK' "$name — восстановлено" } else { Say 'SKIP' "$name — нечего восстанавливать" }
                    if ($e.Key -eq 'Browsers') { Say 'INFO' 'Пароли Chrome/Edge/Яндекса переносятся через вход в аккаунт браузера или его экспорт паролей' }
                }
            } catch { Say 'FAIL' "$name — ошибка: $($_.Exception.Message)" }
        }
        Say 'OK' 'Восстановление завершено'
        Set-State 'Восстановление завершено'
    }

    # ---------------- Игры Steam ----------------
    function Get-SteamPath {
        $p = (Get-ItemProperty 'HKCU:\Software\Valve\Steam' -ErrorAction SilentlyContinue).SteamPath
        if ($p) { return ($p -replace '/', '\') }
        foreach ($c in "${env:ProgramFiles(x86)}\Steam", "$env:ProgramFiles\Steam") { if (Test-Path $c) { return $c } }
    }

    # Ищет на всех дисках папки с играми Steam (в корне диска и на уровень глубже)
    function Find-SteamLibraries {
        $steam = Get-SteamPath
        $found = @()
        # DriveType 3 — фиксированные, 2 — съёмные (USB HDD/SSD): библиотеки Steam бывают и на них,
        # а комментарий выше обещает «все диски» (как в Get-DefaultTarget).
        foreach ($d in Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=2 OR DriveType=3') {
            $roots = @("$($d.DeviceID)\") + @(Get-ChildItem "$($d.DeviceID)\" -Directory -Force -ErrorAction SilentlyContinue |
                Where-Object { $_.Name -notin 'Windows', '$Recycle.Bin', 'System Volume Information', 'Users', 'ProgramData', 'Recovery' } |
                ForEach-Object { $_.FullName })
            foreach ($r in $roots) {
                foreach ($cand in @($r) + @(Get-ChildItem $r -Directory -Force -ErrorAction SilentlyContinue | ForEach-Object { $_.FullName })) {
                    $apps = Join-Path $cand 'steamapps'
                    if ((Test-Path $apps) -and (Get-ChildItem $apps -Filter 'appmanifest_*.acf' -ErrorAction SilentlyContinue | Select-Object -First 1)) {
                        $full = (Resolve-Path $cand).Path.TrimEnd('\')
                        if ($steam -and $full -eq $steam.TrimEnd('\')) { continue }
                        $found += $full
                    }
                }
            }
        }
        $found | Select-Object -Unique
    }

    function Add-SteamLibraries {
        $steam = Get-SteamPath
        if (-not $steam) { Say 'FAIL' 'Steam не установлен'; return }
        $vdf = Join-Path $steam 'steamapps\libraryfolders.vdf'
        if (-not (Test-Path $vdf)) { Say 'FAIL' 'Steam ещё ни разу не запускался: запустите его, войдите в аккаунт, закройте и повторите'; return }
        Set-State 'Ищу игры Steam на дисках'
        $libs = @(Find-SteamLibraries)
        if (-not $libs) { Say 'SKIP' 'Папок с играми Steam на других дисках не найдено'; return }

        $text = Get-Content $vdf -Raw -Encoding UTF8
        $known = @([regex]::Matches($text, '"path"\s+"([^"]+)"') | ForEach-Object { $_.Groups[1].Value -replace '\\\\', '\' })
        $new = @($libs | Where-Object { $_ -notin $known })
        foreach ($l in $libs | Where-Object { $_ -in $known }) { Say 'SKIP' "$l — уже подключена" }
        if (-not $new) { return }

        Get-Process steam -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
        Start-Sleep -Seconds 2
        Copy-Item $vdf "$vdf.backup-$(Get-Date -Format 'yyyyMMdd-HHmmss')" -Force
        $idx = @([regex]::Matches($text, '(?m)^\t"(\d+)"\s*$') | ForEach-Object { [int]$_.Groups[1].Value })
        $next = if ($idx) { ($idx | Measure-Object -Maximum).Maximum + 1 } else { 1 }
        $blocks = ''
        foreach ($l in $new) {
            $apps = Get-ChildItem (Join-Path $l 'steamapps') -Filter 'appmanifest_*.acf'
            $appLines = ($apps | ForEach-Object {
                $id = $_.BaseName -replace '^appmanifest_', ''
                $size = if ((Get-Content $_.FullName -Raw) -match '"SizeOnDisk"\s+"(\d+)"') { $Matches[1] } else { '0' }
                "`t`t`t`"$id`"`t`t`"$size`""
            }) -join "`n"
            $cid = '0'
            $own = Join-Path $l 'libraryfolder.vdf'
            if ((Test-Path $own) -and ((Get-Content $own -Raw) -match '"contentid"\s+"(\d+)"')) { $cid = $Matches[1] }
            $blocks += "`t`"$next`"`n`t{`n`t`t`"path`"`t`t`"$($l -replace '\\', '\\')`"`n`t`t`"label`"`t`t`"`"`n" +
                       "`t`t`"contentid`"`t`t`"$cid`"`n`t`t`"totalsize`"`t`t`"0`"`n`t`t`"update_clean_bytes_tally`"`t`t`"0`"`n" +
                       "`t`t`"time_last_update_verified`"`t`t`"0`"`n`t`t`"apps`"`n`t`t{`n$appLines`n`t`t}`n`t}`n"
            Say 'OK' "$l — подключена ($(@($apps).Count) игр)"
            $next++
        }
        # Вставляем новые библиотеки перед последней закрывающей скобкой файла
        $pos = $text.LastIndexOf('}')
        $text = $text.Substring(0, $pos) + $blocks + $text.Substring($pos)
        [IO.File]::WriteAllText($vdf, $text, (New-Object Text.UTF8Encoding $false))
        Say 'INFO' 'Запустите Steam: игры появятся в библиотеке, Steam только проверит файлы, без скачивания'
        Set-State 'Игры Steam подключены'
    }

    # ---------------- Папки пользователя на другой диск ----------------
    function Move-UserFolders([string]$Drive, [string[]]$Keys) {
        $ids = @{
            Desktop   = 'B4BFCC3A-DB2C-424C-B029-7FE99A87C641'
            Documents = 'FDD39AD0-238F-46AF-ADB4-6C85480369C7'
            Downloads = '374DE290-123F-4565-9164-39C4925E467B'
            Pictures  = '33E28130-4E1E-4676-835A-98395C3BC3BB'
            Videos    = '18989B1D-99B5-455B-841C-AB7C74E4DDFC'
            Music     = '4BD8D571-6D19-48D3-BE97-422220080E43'
        }
        if (-not ('KnownFolders' -as [type])) {
            Add-Type -Namespace '' -Name 'KnownFolders' -MemberDefinition @'
[DllImport("shell32.dll")] public static extern int SHSetKnownFolderPath(ref Guid rfid, uint dwFlags, IntPtr hToken, [MarshalAs(UnmanagedType.LPWStr)] string pszPath);
'@
        }
        $cats = Get-Categories | Where-Object { $_.Key -in $Keys }
        $i = 0
        foreach ($c in $cats) {
            $i++
            Set-State "Переношу ($i из $($cats.Count)): $($c.Name)"
            $leaf = Split-Path $c.Path -Leaf
            $to = Join-Path "$($Drive.TrimEnd('\'))\" "Users\$env:USERNAME\$leaf"
            try {
                if ($c.Path -like "$($Drive.TrimEnd('\'))*") { Say 'SKIP' "$($c.Name) — уже на диске $Drive"; continue }
                if ($c.Path -match 'OneDrive') { Say 'SKIP' "$($c.Name) — в OneDrive, не трогаю"; continue }
                New-Item -ItemType Directory -Path $to -Force | Out-Null
                # -NoExcludes: перенос обязан быть полным. С общими исключениями (Cache, Temp,
                # node_modules, *.tmp…) часть файлов не копировалась, а старая папка ниже удаляется
                # целиком — так пропущенные копией файлы терялись безвозвратно.
                if (-not (Copy-Tree $c.Path $to -NoExcludes)) { Say 'FAIL' "$($c.Name) — не все файлы скопировались, папка не перенесена"; continue }
                $g = [Guid]$ids[$c.Key]
                $hr = [KnownFolders]::SHSetKnownFolderPath([ref]$g, 0, [IntPtr]::Zero, $to)
                if ($hr -ne 0) { Say 'FAIL' ("$($c.Name) — Windows не приняла новый путь (0x{0:X8}), файлы скопированы в $to" -f $hr); continue }
                # Старую папку чистим только после успешного копирования и переключения.
                # Через Remove-TreeNoJunction — чтобы Remove-Item не прошёл сквозь junction и
                # не стёр содержимое цели вне переносимой папки.
                Remove-TreeNoJunction $c.Path
                Say 'OK' "$($c.Name) — теперь в $to"
            } catch { Say 'FAIL' "$($c.Name) — ошибка: $($_.Exception.Message)" }
        }
        Get-Process explorer -ErrorAction SilentlyContinue | Stop-Process -Force
        Say 'INFO' 'Проводник перезапущен. Если что-то не обновилось — выйдите из системы и войдите снова.'
        Set-State 'Перенос папок завершён'
    }
}
. $OpsCode

# ---------------------------------------------------------------------------
#  Фоновое выполнение с выводом в окно
# ---------------------------------------------------------------------------
$Shared = [hashtable]::Synchronized(@{ Log = [Collections.ArrayList]::Synchronized((New-Object Collections.ArrayList)); State = ''; Busy = $false; InstallApps = $false; CryptoModule = $script:CryptoModulePath })

# $Command использует аргументы как $A и $B
function Start-Op([string]$Command, [object[]]$ArgumentList = @()) {
    if ($Shared.Busy) { return }
    $Shared.Busy = $true
    $rs = [runspacefactory]::CreateRunspace(); $rs.ApartmentState = 'STA'; $rs.Open()
    $rs.SessionStateProxy.SetVariable('Shared', $Shared)
    $ps = [powershell]::Create(); $ps.Runspace = $rs
    [void]$ps.AddScript("param(`$A, `$B)`nImport-Module '$($Shared.CryptoModule)' -Force -ErrorAction Stop`n. { $OpsCode }`n`$ErrorActionPreference = 'Stop'`n$Command")
    foreach ($a in $ArgumentList) { [void]$ps.AddArgument($a) }
    $script:Op = @{ PS = $ps; Handle = $ps.BeginInvoke() }
}

# ---------------------------------------------------------------------------
#  Окно
# ---------------------------------------------------------------------------
$font = New-Object Drawing.Font('Segoe UI', 10)

# -------- Тема (Windows 11 Fluent: светлая / тёмная) --------
function Get-ThemeDT([string]$Name) {
    if ($Name -eq 'dark') {
        @{ Bg=[Drawing.Color]::FromArgb(32,32,32); Fg=[Drawing.Color]::FromArgb(240,240,240); SubFg=[Drawing.Color]::FromArgb(169,169,169)
           Accent=[Drawing.Color]::FromArgb(96,205,255); AccentFg=[Drawing.Color]::FromArgb(6,32,46); AccentHover=[Drawing.Color]::FromArgb(120,215,255)
           Card=[Drawing.Color]::FromArgb(43,43,43); Border2=[Drawing.Color]::FromArgb(58,58,58); Hover=[Drawing.Color]::FromArgb(50,50,50) }
    } else {
        @{ Bg=[Drawing.Color]::FromArgb(243,243,243); Fg=[Drawing.Color]::FromArgb(26,26,26); SubFg=[Drawing.Color]::FromArgb(94,94,94)
           Accent=[Drawing.Color]::FromArgb(0,103,192); AccentFg=[Drawing.Color]::White; AccentHover=[Drawing.Color]::FromArgb(16,110,190)
           Card=[Drawing.Color]::White; Border2=[Drawing.Color]::FromArgb(214,214,216); Hover=[Drawing.Color]::FromArgb(237,237,237) }
    }
}
$script:tfName    = 'dark'
$script:tfTheme   = Get-ThemeDT $script:tfName
$script:dtPrimary = @()   # акцентные кнопки действий
$script:dtGhost   = @()   # вторичные кнопки («Выбрать…»)

# Пометить кнопку как акцентную/вторичную (цвета назначит Apply-ThemeDT)
function Style-Btn($b, [bool]$primary) {
    $b.FlatStyle='Flat'; $b.Cursor='Hand'
    if ($primary) { $b.Font=New-Object Drawing.Font('Segoe UI',10,[Drawing.FontStyle]::Bold); $script:dtPrimary += $b }
    else          { $b.Font=New-Object Drawing.Font('Segoe UI',10);                            $script:dtGhost   += $b }
    $b.FlatAppearance.BorderSize=0
    $b.FlatAppearance.MouseDownBackColor=[Drawing.Color]::FromArgb(34,56,69)
}
# Рекурсивная перекраска контролов под тему
function Recolor-DT($parent,$t) {
    foreach ($c in $parent.Controls) {
        switch ($c.GetType().Name) {
            'Label'          { $c.BackColor=[Drawing.Color]::Transparent; $c.ForeColor=$t.Fg }
            'CheckBox'       { $c.BackColor=[Drawing.Color]::Transparent; $c.ForeColor=$t.Fg; $c.FlatStyle='Flat' }
            'CheckedListBox' { $c.BackColor=$t.Card; $c.ForeColor=$t.Fg; $c.BorderStyle='FixedSingle' }
            'TextBox'        { $c.BackColor=$t.Card; $c.ForeColor=$t.Fg; $c.BorderStyle='FixedSingle' }
            'ComboBox'       { $c.BackColor=$t.Card; $c.ForeColor=$t.Fg; $c.FlatStyle='Flat' }
            'RichTextBox'    { $c.BackColor=$t.Card; $c.ForeColor=$t.Fg }
            'TabPage'        { $c.BackColor=$t.Bg }
            'Panel'          { $c.BackColor=$t.Bg }
            default          { }
        }
        if ($c.Controls.Count) { Recolor-DT $c $t }
    }
}
function Apply-ThemeDT {
    $t=$script:tfTheme
    $form.BackColor=$t.Bg
    if ($tabs) { $tabs.BackColor=$t.Bg }
    Recolor-DT $form $t
    foreach ($b in $script:dtPrimary) { $b.BackColor=$t.Accent; $b.ForeColor=$t.AccentFg; $b.FlatAppearance.BorderSize=0; $b.FlatAppearance.MouseOverBackColor=$t.AccentHover; $b.FlatAppearance.MouseDownBackColor=$t.AccentWeak }
    foreach ($b in $script:dtGhost)   { $b.BackColor=$t.Card;  $b.ForeColor=$t.Fg;       $b.FlatAppearance.BorderSize=1; $b.FlatAppearance.BorderColor=$t.Border2; $b.FlatAppearance.MouseOverBackColor=$t.Hover; $b.FlatAppearance.MouseDownBackColor=$t.Border2 }
    if ($state)      { $state.BackColor=$t.Bg; $state.ForeColor=$t.SubFg }
    if ($logBox)     { $logBox.BackColor=$t.Card; $logBox.ForeColor=$t.Fg }
    if ($btnThemeDT) { $btnThemeDT.BackColor=$t.Card; $btnThemeDT.ForeColor=$t.Fg; $btnThemeDT.FlatAppearance.BorderColor=$t.Border2; $btnThemeDT.FlatAppearance.MouseOverBackColor=$t.Hover; $btnThemeDT.FlatAppearance.MouseDownBackColor=$t.Border2 }
    if ($tabs) { $tabs.Invalidate() }
}

$form = New-Object Windows.Forms.Form
$form.Text = 'Перенос данных'
$form.StartPosition = 'CenterScreen'
$form.Size = New-Object Drawing.Size(760, 720)
$form.MinimumSize = New-Object Drawing.Size(640, 600)
$form.Font = $font
try {
    $dbIcon = Join-Path $PSScriptRoot 'icon-db.ico'
    if (Test-Path $dbIcon) { $form.Icon = New-Object System.Drawing.Icon($dbIcon) }
} catch {}

$tabs = New-Object Windows.Forms.TabControl
$tabs.Dock = 'Top'; $tabs.Height = 410
$tabs.DrawMode = 'OwnerDrawFixed'; $tabs.SizeMode = 'Fixed'; $tabs.HotTrack=$true; $tabs.ItemSize = New-Object Drawing.Size(178, 34)
$tabs.Add_DrawItem({
    param($s,$e)
    try {
        $t=$script:tfTheme; $g=$e.Graphics; $g.SmoothingMode='AntiAlias'; $g.TextRenderingHint='ClearTypeGridFit'
        $idx=$e.Index; $rect=$s.GetTabRect($idx); $sel=($idx -eq $s.SelectedIndex)
        $hot = (($e.State -band [Windows.Forms.DrawItemState]::HotLight) -ne 0)
        $tabFill = if ($sel) { $t.Card } elseif ($hot) { $t.Hover } else { $t.Bg }
        $bb=New-Object Drawing.SolidBrush $tabFill; $g.FillRectangle($bb,$rect); $bb.Dispose()
        if ($sel) { $ab=New-Object Drawing.SolidBrush $t.Accent; $g.FillRectangle($ab,($rect.Left+12),($rect.Bottom-3),($rect.Width-24),3); $ab.Dispose() }
        $sf=New-Object Drawing.StringFormat; $sf.Alignment='Center'; $sf.LineAlignment='Center'
        $fb=New-Object Drawing.SolidBrush ($(if($sel){$t.Fg}else{$t.SubFg}))
        $rf=New-Object Drawing.RectangleF ([single]$rect.X),([single]$rect.Y),([single]$rect.Width),([single]$rect.Height)
        $g.DrawString($s.TabPages[$idx].Text,$s.Font,$fb,$rf,$sf); $fb.Dispose(); $sf.Dispose()
    } catch {}
})
$form.Controls.Add($tabs)

$logBox = New-Object Windows.Forms.RichTextBox
$logBox.Dock = 'Fill'; $logBox.ReadOnly = $true; $logBox.Font = New-Object Drawing.Font('Consolas', 10); $logBox.BackColor = [Drawing.Color]::White
$state = New-Object Windows.Forms.Label
$state.Dock = 'Bottom'; $state.Height = 28; $state.TextAlign = 'MiddleLeft'; $state.Text = 'Готово к работе'
$bar = New-Object Windows.Forms.ProgressBar
$bar.Dock = 'Bottom'; $bar.Height = 14; $bar.Style = 'Continuous'
$form.Controls.Add($logBox); $form.Controls.Add($state); $form.Controls.Add($bar)
$logBox.BringToFront()

# Кнопка переключения темы (правый нижний угол, над статус-строкой)
$btnThemeDT = New-Object Windows.Forms.Button
$btnThemeDT.Text = [string][char]0x263E; $btnThemeDT.Size = New-Object Drawing.Size(32,22)
$btnThemeDT.FlatStyle='Flat'; $btnThemeDT.FlatAppearance.BorderSize=1; $btnThemeDT.Cursor='Hand'
$btnThemeDT.Anchor='Bottom,Right'
$btnThemeDT.Location = New-Object Drawing.Point(($form.ClientSize.Width-40),($form.ClientSize.Height-25))
$form.Controls.Add($btnThemeDT); $btnThemeDT.BringToFront()
$btnThemeDT.Add_Click({
    $script:tfName  = if ($script:tfName -eq 'dark') { 'light' } else { 'dark' }
    $script:tfTheme = Get-ThemeDT $script:tfName
    $btnThemeDT.Text = [string]$(if ($script:tfName -eq 'dark') { [char]0x263E } else { [char]0x263C })
    Apply-ThemeDT
})

function New-Tab([string]$Title) { $t = New-Object Windows.Forms.TabPage; $t.Text = $Title; $t.Padding = '10,10,10,10'; $t.AutoScroll=$true; $tabs.TabPages.Add($t); $t }
function New-Button($Parent, [string]$Text, [int]$X, [int]$Y, [int]$W = 200) {
    $b = New-Object Windows.Forms.Button; $b.Text = $Text; $b.Location = "$X,$Y"; $b.Size = "$W,36"; $Parent.Controls.Add($b); $b
}
function New-Label($Parent, [string]$Text, [int]$X, [int]$Y, [int]$W = 700) {
    $l = New-Object Windows.Forms.Label; $l.Text = $Text; $l.Location = "$X,$Y"; $l.AutoSize = $true; $l.MaximumSize = "$W,0"; $Parent.Controls.Add($l); $l
}
function Pick-Folder([string]$Desc) {
    $d = New-Object Windows.Forms.FolderBrowserDialog; $d.Description = $Desc; $d.ShowNewFolderButton = $true
    if ($d.ShowDialog($form) -eq 'OK') { $d.SelectedPath }
}
function Get-DefaultTarget {
    $d = Get-CimInstance Win32_LogicalDisk | Where-Object { $_.DeviceID -ne $env:SystemDrive -and $_.DriveType -in 2, 3 -and $_.FreeSpace } |
        Sort-Object @{ E = { $_.DriveType -ne 2 } }, DeviceID | Select-Object -First 1
    if ($d) { "$($d.DeviceID)\" } else { '' }
}

# --- 1. Сохранить ---
$tSave = New-Tab 'Сохранить'
New-Label $tSave 'Что сохранить (размеры считаются в фоне):' 10 10 | Out-Null
$saveList = New-Object Windows.Forms.CheckedListBox
$saveList.Location = '10,36'; $saveList.Size = '710,200'; $saveList.Anchor='Top,Left,Right'; $saveList.CheckOnClick = $true
$tSave.Controls.Add($saveList)
$Cats = Get-Categories
foreach ($c in $Cats) { [void]$saveList.Items.Add($c.Name, $c.Default) }
New-Label $tSave 'Куда:' 10 250 | Out-Null
$saveTarget = New-Object Windows.Forms.TextBox; $saveTarget.Location = '60,247'; $saveTarget.Size = '460,26'; $saveTarget.Anchor='Top,Left,Right'; $saveTarget.Text = (Get-DefaultTarget)
$tSave.Controls.Add($saveTarget)
$bBrowse = New-Button $tSave 'Выбрать...' 530 244 120; $bBrowse.Anchor='Top,Right'; Style-Btn $bBrowse $false
$bBrowse.Add_Click({ $p = Pick-Folder 'Куда сохранить (флешка или другой диск)'; if ($p) { $saveTarget.Text = $p } })
$chkUpdate = New-Object Windows.Forms.CheckBox
$chkUpdate.Text = 'Докопировать в прошлую копию (только новое и изменённое — быстрее)'
$chkUpdate.Location = '10,290'; $chkUpdate.AutoSize = $true; $chkUpdate.Checked = $true
$tSave.Controls.Add($chkUpdate)
$chkEncrypt = New-Object Windows.Forms.CheckBox
$chkEncrypt.Text = 'Защитить копию паролем (шифрование AES-256)'
$chkEncrypt.Location = '10,316'; $chkEncrypt.AutoSize = $true
$tSave.Controls.Add($chkEncrypt)
New-Label $tSave 'Пароль:' 10 346 60 | Out-Null
$txtBackupPwd = New-Object Windows.Forms.TextBox
$txtBackupPwd.Location = '70,342'; $txtBackupPwd.Size = '300,26'; $txtBackupPwd.UseSystemPasswordChar = $true; $txtBackupPwd.Enabled = $false
$tSave.Controls.Add($txtBackupPwd)
$lblPwdWarn = New-Label $tSave 'БЕЗ ПАРОЛЯ ВОССТАНОВИТЬ КОПИЮ БУДЕТ НЕВОЗМОЖНО. Пароль нигде не сохраняется и не восстанавливается. С шифрованием копия создаётся заново целиком (докопирование недоступно).' 380 340 340
$chkEncrypt.Add_CheckedChanged({
    $txtBackupPwd.Enabled = $chkEncrypt.Checked
    if ($chkEncrypt.Checked) { $chkUpdate.Checked = $false; $chkUpdate.Enabled = $false }
    else { $chkUpdate.Enabled = $true }
})
$bSave = New-Button $tSave 'Сохранить' 10 380 200; Style-Btn $bSave $true
$bSave.Add_Click({
    $keys = @(for ($i = 0; $i -lt $saveList.Items.Count; $i++) { if ($saveList.GetItemChecked($i)) { $Cats[$i].Key } })
    if (-not $keys) { return }
    if (-not $saveTarget.Text -or -not (Test-Path -LiteralPath $saveTarget.Text)) { [Windows.Forms.MessageBox]::Show($form, 'Выберите, куда сохранить.', 'Перенос данных') | Out-Null; return }
    if ($saveTarget.Text.StartsWith($env:SystemDrive, 'OrdinalIgnoreCase')) {
        if ([Windows.Forms.MessageBox]::Show($form, "Вы сохраняете на системный диск $env:SystemDrive. При переустановке Windows он обычно форматируется. Всё равно продолжить?", 'Перенос данных', 'YesNo', 'Warning') -ne 'Yes') { return }
    }
    if ($chkEncrypt.Checked) {
        if ([string]::IsNullOrWhiteSpace($txtBackupPwd.Text)) {
            [Windows.Forms.MessageBox]::Show($form, 'Введите пароль для шифрования копии — пустой пароль не принимается.', 'Перенос данных', 'OK', 'Warning') | Out-Null
            return
        }
        $m = "Копия будет зашифрована вашим паролем (AES-256 + проверка целостности).`n`nБЕЗ ПАРОЛЯ ВОССТАНОВИТЬ КОПИЮ БУДЕТ НЕВОЗМОЖНО. Пароль нигде не сохраняется: запомните его или храните отдельно от копии.`n`nКопия создаётся заново целиком; после проверки архива открытая папка копии удаляется.`n`nПродолжить?"
        if ([Windows.Forms.MessageBox]::Show($form, $m, 'Шифрование копии', 'YesNo', 'Warning') -ne 'Yes') { return }
    }
    $Shared.Update = $chkUpdate.Checked -and -not $chkEncrypt.Checked
    $Shared.Password = $txtBackupPwd.Text   # только в памяти на время операции; не сохраняется
    $Shared.LastBackupRoot = $null
    if ($chkEncrypt.Checked) { Start-Op 'Invoke-Backup $A $B $false; Protect-BackupCopy $Shared.LastBackupRoot $Shared.Password' @($saveTarget.Text, $keys) }
    else { Start-Op 'Invoke-Backup $A $B $Shared.Update' @($saveTarget.Text, $keys) }
    $txtBackupPwd.Text = ''   # поле пароля очищается сразу после запуска операции
})

# --- 2. Восстановить ---
$tRest = New-Tab 'Восстановить'
New-Label $tRest 'Выберите папку сохранения: «Перенос данных\<Имя>\<дата>» (или папку с именем — возьмётся последняя дата). Зашифрованные копии (.wupbak) распознаются автоматически — потребуется пароль.' 10 10 | Out-Null
$restPath = New-Object Windows.Forms.TextBox; $restPath.Location = '10,56'; $restPath.Size = '510,26'; $restPath.Anchor='Top,Left,Right'
$tRest.Controls.Add($restPath)
$bPick = New-Button $tRest 'Выбрать...' 530 53 120; $bPick.Anchor='Top,Right'; Style-Btn $bPick $false
$restList = New-Object Windows.Forms.CheckedListBox
$restList.Location = '10,94'; $restList.Size = '710,150'; $restList.Anchor='Top,Left,Right'; $restList.CheckOnClick = $true
$tRest.Controls.Add($restList)
$chkApps = New-Object Windows.Forms.CheckBox; $chkApps.Text = 'Также установить программы из сохранённого списка (нужен интернет, долго)'
$chkApps.Location = '10,252'; $chkApps.AutoSize = $true; $tRest.Controls.Add($chkApps)
$script:RestRoot = $null; $script:RestKeys = @()
$script:RestTempDir = $null          # временная расшифрованная папка (удаляется после восстановления)
$script:PendingTempCleanup = $false

# Диалог ввода пароля (поле скрыто; пароль не сохраняется и не логируется)
function Show-BackupPasswordDialog([string]$Title, [string]$Warning) {
    $dlg = New-Object Windows.Forms.Form
    $dlg.Text = $Title; $dlg.FormBorderStyle = 'FixedDialog'; $dlg.StartPosition = 'CenterParent'
    $dlg.MaximizeBox = $false; $dlg.MinimizeBox = $false; $dlg.ClientSize = New-Object Drawing.Size(470, 200); $dlg.Font = $font
    $lbl = New-Object Windows.Forms.Label; $lbl.Text = $Warning; $lbl.Location = '12,12'; $lbl.AutoSize = $true; $lbl.MaximumSize = '446,0'
    $dlg.Controls.Add($lbl)
    $tb = New-Object Windows.Forms.TextBox; $tb.Location = '12,118'; $tb.Size = '446,26'; $tb.UseSystemPasswordChar = $true
    $dlg.Controls.Add($tb)
    $ok = New-Object Windows.Forms.Button; $ok.Text = 'ОК'; $ok.DialogResult = 'OK'; $ok.Location = '282,156'; $ok.Size = '85,30'
    $cancel = New-Object Windows.Forms.Button; $cancel.Text = 'Отмена'; $cancel.DialogResult = 'Cancel'; $cancel.Location = '373,156'; $cancel.Size = '85,30'
    $dlg.Controls.Add($ok); $dlg.Controls.Add($cancel)
    $dlg.AcceptButton = $ok; $dlg.CancelButton = $cancel
    $t = $script:tfTheme
    $dlg.BackColor = $t.Bg; $lbl.ForeColor = $t.Fg; $tb.BackColor = $t.Card; $tb.ForeColor = $t.Fg; $tb.BorderStyle = 'FixedSingle'
    foreach ($b in @($ok, $cancel)) {
        $b.FlatStyle = 'Flat'; $b.Cursor = 'Hand'; $b.BackColor = $t.Card; $b.ForeColor = $t.Fg
        $b.FlatAppearance.BorderColor = $t.Border2; $b.FlatAppearance.MouseOverBackColor = $t.Hover
    }
    $pw = $null
    if ($dlg.ShowDialog($form) -eq 'OK') { $pw = $tb.Text }
    $dlg.Dispose()
    return $pw
}

# Зашифрованная копия: пароль проверяется в фоне (HMAC, без распаковки),
# затем архив расшифровывается во временную папку и загружается как обычная копия.
function Request-EncryptedRestore([string]$Archive) {
    $pw = Show-BackupPasswordDialog 'Зашифрованная копия' "Копия зашифрована. Введите пароль.`nБез пароля восстановление невозможно — пароль не сохраняется и не восстанавливается.`nСначала проверяются пароль и целостность архива; пока проверка не пройдена, данные не изменяются."
    if ($null -eq $pw) { return }
    if ([string]::IsNullOrWhiteSpace($pw)) {
        [Windows.Forms.MessageBox]::Show($form, 'Пароль пустой.', 'Перенос данных', 'OK', 'Warning') | Out-Null
        return
    }
    Write-LogLine 'INFO' "Зашифрованная копия: $(Split-Path $Archive -Leaf). Проверяю пароль и целостность..."
    $Shared.UnlockError = $null
    Start-Op 'Unlock-BackupArchive $A $B' @($Archive, $pw)
}

function Load-Backup([string]$Path) {
    $restList.Items.Clear(); $script:RestRoot = $null; $script:RestKeys = @()
    if (-not (Test-Path -LiteralPath (Join-Path $Path 'manifest.json'))) {
        $latest = Get-ChildItem -LiteralPath $Path -Recurse -Filter 'manifest.json' -Depth 3 -ErrorAction SilentlyContinue | Sort-Object { $_.Directory.Name } -Descending | Select-Object -First 1
        if (-not $latest) {
            # Обычных копий нет — ищем зашифрованный архив .wupbak
            $enc = Get-ChildItem -LiteralPath $Path -Recurse -Filter '*.wupbak' -Depth 3 -ErrorAction SilentlyContinue | Sort-Object { $_.Directory.Name } -Descending | Select-Object -First 1
            if ($enc) { Request-EncryptedRestore $enc.FullName; return }
            [Windows.Forms.MessageBox]::Show($form, 'В этой папке нет сохранённых данных.', 'Перенос данных') | Out-Null; return
        }
        $Path = $latest.DirectoryName
    }
    $restPath.Text = $Path
    $m = Get-Content -LiteralPath (Join-Path $Path 'manifest.json') -Raw -Encoding UTF8 | ConvertFrom-Json
    foreach ($e in $m.Categories) {
        $c = $Cats | Where-Object { $_.Key -eq $e.Key } | Select-Object -First 1
        [void]$restList.Items.Add($(if ($c) { $c.Name } else { $e.Key }), $true)
        $script:RestKeys += $e.Key
    }
    $script:RestRoot = $Path
    Write-LogLine 'INFO' "Сохранение: пользователь $($m.User), компьютер $($m.Computer), дата $($m.Date)"
}
$bPick.Add_Click({ $p = Pick-Folder 'Папка «Перенос данных» на флешке или диске'; if ($p) { Load-Backup $p } })
$bRestore = New-Button $tRest 'Восстановить' 10 290 200; Style-Btn $bRestore $true
$bRestore.Add_Click({
    if (-not $script:RestRoot) { return }
    $keys = @(for ($i = 0; $i -lt $restList.Items.Count; $i++) { if ($restList.GetItemChecked($i)) { $script:RestKeys[$i] } })
    if (-not $keys) { return }
    if ([Windows.Forms.MessageBox]::Show($form, 'Браузеры и Telegram будут закрыты. Файлы, которые на этом компьютере новее сохранённых, не заменяются. Продолжить?', 'Перенос данных', 'YesNo', 'Question') -ne 'Yes') { return }
    $Shared.InstallApps = $chkApps.Checked
    $script:PendingTempCleanup = [bool]$script:RestTempDir   # после восстановления удалить расшифрованную временную папку
    Start-Op 'Invoke-Restore $A $B' @($script:RestRoot, $keys)
})

# --- 3. Игры Steam ---
$tSteam = New-Tab 'Игры Steam'
New-Label $tSteam ("После переустановки Windows игры Steam на других дисках (например, D:\SteamLibrary) остаются на месте, " +
    "но Steam о них не знает. Здесь можно найти их и подключить обратно — ничего не придётся перекачивать.`n`n" +
    "Перед этим Steam должен быть установлен и хотя бы раз запущен с входом в аккаунт. Steam будет закрыт.") 10 10 | Out-Null
$bSteam = New-Button $tSteam 'Найти и подключить игры' 10 130 260; Style-Btn $bSteam $true
$bSteam.Add_Click({ Start-Op 'Add-SteamLibraries' })

# --- 4. Папки на другой диск ---
$tMove = New-Tab 'Папки на другой диск'
New-Label $tMove ("Рабочий стол, Документы, Загрузки и т.д. переедут на другой диск (например, D:\Users\$env:USERNAME\...). " +
    'Windows будет открывать их там же, где обычно, а при переустановке системы они не пропадут.') 10 10 | Out-Null
$moveList = New-Object Windows.Forms.CheckedListBox
$moveList.Location = '10,70'; $moveList.Size = '300,140'; $moveList.CheckOnClick = $true
$tMove.Controls.Add($moveList)
$MoveCats = @($Cats | Where-Object { $_.Kind -eq 'Folder' })
foreach ($c in $MoveCats) { [void]$moveList.Items.Add($c.Name, $true) }
New-Label $tMove 'На диск:' 330 72 | Out-Null
$driveBox = New-Object Windows.Forms.ComboBox; $driveBox.DropDownStyle = 'DropDownList'; $driveBox.Location = '400,68'; $driveBox.Size = '200,26'
foreach ($d in Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=3' | Where-Object { $_.DeviceID -ne $env:SystemDrive }) {
    [void]$driveBox.Items.Add(('{0}  (свободно {1:N0} ГБ)' -f $d.DeviceID, ($d.FreeSpace / 1GB)))
}
if ($driveBox.Items.Count) { $driveBox.SelectedIndex = 0 }
$tMove.Controls.Add($driveBox)
$bMove = New-Button $tMove 'Перенести' 10 225 200; Style-Btn $bMove $true
$bMove.Add_Click({
    if (-not $driveBox.SelectedItem) { [Windows.Forms.MessageBox]::Show($form, 'Второго диска нет.', 'Перенос данных') | Out-Null; return }
    $drive = ("$($driveBox.SelectedItem)" -split '\s+')[0]
    $keys = @(for ($i = 0; $i -lt $moveList.Items.Count; $i++) { if ($moveList.GetItemChecked($i)) { $MoveCats[$i].Key } })
    if (-not $keys) { return }
    if ([Windows.Forms.MessageBox]::Show($form, "Перенести выбранные папки на диск $drive? Закройте открытые файлы из этих папок.", 'Перенос данных', 'YesNo', 'Question') -ne 'Yes') { return }
    Start-Op 'Move-UserFolders $A $B' @($drive, $keys)
})

# --- Вывод в окно ---
function Write-LogLine([string]$Status, [string]$Text) {
    $tag, $color = switch ($Status) {
        'OK'   { '[ OK ]', [Drawing.Color]::ForestGreen }
        'SKIP' { '[ -- ]', [Drawing.Color]::Gray }
        'WARN' { '[ !! ]', [Drawing.Color]::DarkOrange }
        'FAIL' { '[FAIL]', [Drawing.Color]::Firebrick }
        default { '      ', $script:tfTheme.Fg }
    }
    $logBox.SelectionStart = $logBox.TextLength
    $logBox.SelectionColor = $color
    $logBox.AppendText("$tag $Text`r`n")
    $logBox.ScrollToCaret()
}

# Размеры категорий — в фоне, чтобы окно открылось сразу
$Sizes = [hashtable]::Synchronized(@{})
$sizeRs = [runspacefactory]::CreateRunspace(); $sizeRs.Open(); $sizeRs.SessionStateProxy.SetVariable('Sizes', $Sizes)
$sizePs = [powershell]::Create(); $sizePs.Runspace = $sizeRs
[void]$sizePs.AddScript(". { $OpsCode }`nforeach (`$c in Get-Categories) { try { `$Sizes[`$c.Key] = Get-CategorySize `$c } catch { `$Sizes[`$c.Key] = -1 } }")
[void]$sizePs.BeginInvoke()

$timer = New-Object Windows.Forms.Timer
$timer.Interval = 300
$timer.Add_Tick({
    while ($Shared.Log.Count) {
        $l = $Shared.Log[0]; $Shared.Log.RemoveAt(0)
        $st, $tx = $l -split '\|', 2
        Write-LogLine $st $tx
    }
    for ($i = 0; $i -lt $Cats.Count; $i++) {
        $c = $Cats[$i]
        if ($Sizes.ContainsKey($c.Key) -and $Sizes[$c.Key] -gt 0 -and $saveList.Items[$i] -eq $c.Name) {
            $was = $saveList.GetItemChecked($i)
            $saveList.Items[$i] = "$($c.Name)  —  $(Format-Size $Sizes[$c.Key])"
            $saveList.SetItemChecked($i, $was)
        }
    }
    if ($Shared.Busy) {
        $bar.Style = 'Marquee'; $state.Text = $Shared.State
        foreach ($b in $bSave, $bRestore, $bSteam, $bMove) { $b.Enabled = $false }
        if ($script:Op -and $script:Op.Handle.IsCompleted) {
            try { $script:Op.PS.EndInvoke($script:Op.Handle) | Out-Null } catch { Write-LogLine 'FAIL' $_.Exception.InnerException.Message }
            foreach ($e in $script:Op.PS.Streams.Error) { Write-LogLine 'FAIL' $e.Exception.Message }
            $script:Op.PS.Runspace.Dispose(); $script:Op.PS.Dispose(); $script:Op = $null
            $Shared.Busy = $false
            $bar.Style = 'Continuous'; $bar.Value = 0; $state.Text = $Shared.State
            foreach ($b in $bSave, $bRestore, $bSteam, $bMove) { $b.Enabled = $true }
            # Зашифрованная копия: после расшифровки загружаем категории из временной папки
            if ($Shared.RestoreTempRoot) {
                $script:RestTempDir = $Shared.RestoreTempRoot
                $Shared.RestoreTempRoot = $null
                Load-Backup $script:RestTempDir
            }
            if ($Shared.UnlockError) {
                [Windows.Forms.MessageBox]::Show($form, $Shared.UnlockError, 'Перенос данных — зашифрованная копия', 'OK', 'Warning') | Out-Null
                $Shared.UnlockError = $null
            }
            # После восстановления удаляем расшифрованную временную папку
            if ($script:PendingTempCleanup -and $script:RestTempDir) {
                try {
                    Remove-TreeNoJunction $script:RestTempDir
                    [IO.Directory]::Delete($script:RestTempDir, $false)
                    Write-LogLine 'INFO' 'Временная расшифрованная папка удалена.'
                } catch { Write-LogLine 'WARN' "Не удалось удалить временную папку: $($_.Exception.Message). Удалите её вручную: $script:RestTempDir" }
                $script:RestTempDir = $null; $script:RestRoot = $null; $script:RestKeys = @()
                $restList.Items.Clear()
            }
            $script:PendingTempCleanup = $false
            $Shared.Password = $null   # пароль живёт только на время операции
            try { (New-Object Media.SoundPlayer "$env:SystemRoot\Media\tada.wav").Play() } catch {}
        }
    }
})
$timer.Start()
$form.Add_FormClosing({
    if ($Shared.Busy -and [Windows.Forms.MessageBox]::Show($form, 'Операция ещё идёт. Закрыть всё равно?', 'Перенос данных', 'YesNo', 'Warning') -ne 'Yes') { $_.Cancel = $true }
    # При выходе убираем расшифрованную временную папку, если она осталась
    if (-not $_.Cancel -and $script:RestTempDir) {
        try { Remove-TreeNoJunction $script:RestTempDir; [IO.Directory]::Delete($script:RestTempDir, $false) } catch {}
        $script:RestTempDir = $null
    }
})
# Ширина вкладок подстраивается под окно: на минимальном размере не появляется
# обрезанная последняя вкладка и не требуется прокручивать заголовки.
$tabs.Add_SizeChanged({
    $tabWidth = [math]::Max(130, [int](($tabs.ClientSize.Width - 8) / [math]::Max(1,$tabs.TabPages.Count)))
    $tabs.ItemSize = New-Object Drawing.Size($tabWidth,34)
})
Write-LogLine 'INFO' "Пользователь: $env:USERNAME, компьютер: $env:COMPUTERNAME"
Apply-ThemeDT
[void]$form.ShowDialog()
$timer.Stop()
