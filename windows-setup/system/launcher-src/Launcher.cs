// WinUP launcher (замена PS2EXE).
// Компилируется system\build-exe.ps1 через csc.exe (.NET Framework 4 — есть в любой Windows):
//   csc -target:winexe -define:WINUP_SETUP    -win32icon:system\icon.ico    -win32manifest:system\launcher-src\app.manifest launcher-src\Launcher.cs
//   csc -target:winexe -define:WINUP_TRANSFER -win32icon:system\icon-db.ico -win32manifest:system\launcher-src\app.manifest launcher-src\Launcher.cs
//
// Задача: найти свою папку, проверить system\<скрипт>.ps1, запустить его через powershell.exe
// и НЕ молчать, если что-то не так: окно ошибки + лог %LOCALAPPDATA%\WinUP\launcher.log.
// Права администратора даёт манифест (app.manifest), powershell.exe их наследует.
using System;
using System.Diagnostics;
using System.IO;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Text;

internal static class Program
{
    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern int MessageBoxW(IntPtr hWnd, string text, string caption, uint type);

    private const uint MB_OK = 0x0;
    private const uint MB_ICONERROR = 0x10;
    private const uint MB_TOPMOST = 0x40000;
    private const uint MB_SETFOREGROUND = 0x10000;

    [STAThread]
    private static int Main()
    {
        try
        {
            return Run();
        }
        catch (Exception ex)
        {
            ShowError("Ошибка запуска WinUP:\r\n" + ex.Message + "\r\n\r\nПодробности в логе: " + LogPath());
            return 1;
        }
    }

    private static string Title()
    {
#if WINUP_TRANSFER
        return "Перенос данных";
#else
        return "Настройка Windows";
#endif
    }

    private static string ScriptName()
    {
#if WINUP_TRANSFER
        return "data-transfer.ps1";
#else
        return "win11-setup.ps1";
#endif
    }

    private static string BatName()
    {
#if WINUP_TRANSFER
        return "Перенос данных.bat";
#else
        return "Настройка Windows.bat";
#endif
    }

    private static string LogPath()
    {
        try
        {
            return Path.Combine(
                Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
                "WinUP", "launcher.log");
        }
        catch
        {
            return "%LOCALAPPDATA%\\WinUP\\launcher.log";
        }
    }

    private static void Log(string message)
    {
        try
        {
            string path = LogPath();
            Directory.CreateDirectory(Path.GetDirectoryName(path));
            File.AppendAllText(
                path,
                DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss") + " [" + Title() + "] " + message + "\r\n",
                Encoding.UTF8);
        }
        catch
        {
            // лог не критичен
        }
    }

    private static void ShowError(string text)
    {
        Log("ERROR: " + text.Replace("\r\n", " | "));
        try
        {
            MessageBoxW(IntPtr.Zero, text, Title(), MB_OK | MB_ICONERROR | MB_TOPMOST | MB_SETFOREGROUND);
        }
        catch
        {
            // без GUI остаётся лог
        }
    }

    private static int Run()
    {
        string exeDir = AppDomain.CurrentDomain.BaseDirectory;
        string script = Path.Combine(exeDir, "system", ScriptName());
        Log("exe=" + Assembly.GetExecutingAssembly().Location);
        Log("script=" + script);

        if (!File.Exists(script))
        {
            ShowError(
                "Не найден файл:\r\n" + script + "\r\n\r\n" +
                "Держите «" + Title() + ".exe» в папке windows-setup рядом с папкой system.\r\n\r\n" +
                "Если вы запускаете программу прямо из окна архива — так не работает:\r\n" +
                "сначала «Извлечь всё», затем запускайте из распакованной папки.");
            return 1;
        }

        ProcessStartInfo psi = new ProcessStartInfo();
        psi.FileName = "powershell.exe";
        psi.Arguments = "-NoProfile -ExecutionPolicy Bypass -STA -File \"" + script + "\"";
        psi.UseShellExecute = true;
        psi.WorkingDirectory = exeDir;
        Log("launch: powershell " + psi.Arguments);

        Process child;
        try
        {
            child = Process.Start(psi);
        }
        catch (Exception ex)
        {
            ShowError("Не удалось запустить powershell.exe:\r\n" + ex.Message);
            return 1;
        }

        if (child == null)
        {
            Log("powershell.exe не запустился (Process.Start вернул null)");
            return 0;
        }

        // Ждём немного: если GUI поднялся — просто выходим тихо.
        // Если дочерний процесс умер мгновенно — показываем, что случилось.
        try
        {
            if (!child.WaitForExit(4000))
            {
                Log("скрипт работает (окно запущено)");
                return 0;
            }
            int code = child.ExitCode;
            Log("скрипт завершился сразу, код " + code.ToString());
            if (code != 0)
            {
                ShowError(
                    "Окно WinUP закрылось с ошибкой (код " + code.ToString() + ").\r\n\r\n" +
                    "Что делать:\r\n" +
                    "1) Запустите «" + BatName() + "» — консоль покажет текст ошибки.\r\n" +
                    "2) Посмотрите лог: " + LogPath());
            }
        }
        catch
        {
            // не смогли дождаться — не критично
        }
        return 0;
    }
}
