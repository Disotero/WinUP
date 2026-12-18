#requires -Version 5.1
<#
    Central software catalogs used by the setup UI and installation engine.
    Keep package IDs here rather than duplicating them in the WinForms script.
#>
Set-StrictMode -Version 2.0

function Get-WinUPAppCatalog {
    return @(
        [pscustomobject]@{ Id='Microsoft.VCRedist.2015+.x64'; Name='Visual C++ 2015-2022 x64'; Category='Библиотеки'; Order=10 }
        [pscustomobject]@{ Id='Microsoft.VCRedist.2015+.x86'; Name='Visual C++ 2015-2022 x86'; Category='Библиотеки'; Order=20 }
        [pscustomobject]@{ Id='7zip.7zip'; Name='7-Zip'; Category='Архиваторы'; Order=30 }
        [pscustomobject]@{ Id='RARLab.WinRAR'; Name='WinRAR'; Category='Архиваторы'; Order=40 }
        [pscustomobject]@{ Id='Google.Chrome'; Name='Google Chrome'; Category='Браузеры'; Order=50 }
        [pscustomobject]@{ Id='Telegram.TelegramDesktop'; Name='Telegram'; Category='Общение'; Order=60 }
        [pscustomobject]@{ Id='Discord.Discord'; Name='Discord'; Category='Общение'; Order=70 }
        [pscustomobject]@{ Id='Valve.Steam'; Name='Steam'; Category='Игры'; Order=80 }
        [pscustomobject]@{ Id='qBittorrent.qBittorrent'; Name='qBittorrent (торрент, без рекламы)'; Category='Загрузки'; Order=90 }
        [pscustomobject]@{ Id='VideoLAN.VLC'; Name='VLC'; Category='Медиа'; Order=100 }
        [pscustomobject]@{ Id='DuongDieuPhap.ImageGlass'; Name='ImageGlass (просмотр фото)'; Category='Медиа'; Order=110 }
        [pscustomobject]@{ Id='Notepad++.Notepad++'; Name='Notepad++'; Category='Инструменты'; Order=120 }
    )
}

function Get-WinUPDefaultAppCatalog {
    return @(
        [pscustomobject]@{ Name='Google Chrome'; Match='Chrome'; Types=@('http','https','.htm','.html','.pdf') }
        [pscustomobject]@{ Name='ImageGlass'; Match='ImageGlass'; Types=@('.jpg','.jpeg','.png','.gif','.bmp','.webp','.tif','.tiff','.heic','.ico') }
        [pscustomobject]@{ Name='VLC'; Match='VLC'; Types=@('.mp4','.mkv','.avi','.mov','.wmv','.webm','.flv','.mp3','.flac','.wav','.m4a','.ogg') }
        [pscustomobject]@{ Name='WinRAR'; Match='WinRAR'; Types=@('.zip','.rar','.7z','.tar','.gz') }
    )
}

Export-ModuleMember -Function Get-WinUPAppCatalog,Get-WinUPDefaultAppCatalog
