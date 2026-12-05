using System;
using System.Diagnostics;
using System.IO;
using WiFile.Core;

namespace WiFile.Linux
{
    /// <summary>Desktop integration through freedesktop.org conventions (xdg-open, autostart, .desktop files).</summary>
    static class Platform
    {
        static string Home => Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
        static string ConfigHome => Env("XDG_CONFIG_HOME") ?? Path.Combine(Home, ".config");
        static string DataHome => Env("XDG_DATA_HOME") ?? Path.Combine(Home, ".local", "share");
        static string Env(string n) { var v = Environment.GetEnvironmentVariable(n); return string.IsNullOrEmpty(v) ? null : v; }

        /// <summary>The file to launch WiFile with: the AppImage itself when running from one.</summary>
        public static string Executable => Env("APPIMAGE") ?? Environment.ProcessPath;
        public static bool IsAppImage => Env("APPIMAGE") != null;

        static string Suffix => Program.Profile == null ? "" : "-" + Program.Profile;
        static string AutostartFile => Path.Combine(ConfigHome, "autostart", "wifile" + Suffix + ".desktop");
        static string MenuFile => Path.Combine(DataHome, "applications", "wifile" + Suffix + ".desktop");
        static string IconFile => Path.Combine(DataHome, "icons", "hicolor", "256x256", "apps", "wifile.png");

        public static void Open(string path) => Run("xdg-open", path);

        /// <summary>Opens the file manager with the item selected, or its folder if that isn't supported.</summary>
        public static void Reveal(string path)
        {
            var uri = new Uri(path).AbsoluteUri;
            if (!Run("gdbus", "call", "--session", "--dest", "org.freedesktop.FileManager1", "--object-path", "/org/freedesktop/FileManager1",
                     "--method", "org.freedesktop.FileManager1.ShowItems", "['" + uri.Replace("'", "%27") + "']", ""))
                Open(Directory.Exists(path) ? path : Path.GetDirectoryName(path));
        }

        static bool Run(string exe, params string[] args)
        {
            try
            {
                var psi = new ProcessStartInfo(exe) { UseShellExecute = false, RedirectStandardOutput = true, RedirectStandardError = true };
                foreach (var a in args) psi.ArgumentList.Add(a);
                // Don't leak the AppImage's private library paths into other programs.
                psi.Environment.Remove("LD_LIBRARY_PATH");
                var p = Process.Start(psi);
                if (exe == "gdbus") { p.WaitForExit(3000); return p.HasExited && p.ExitCode == 0; }
                return true;
            }
            catch (Exception ex)
            {
                Log.Error("run " + exe, ex);
                return false;
            }
        }

        static string DesktopEntry(string extraArgs) =>
            "[Desktop Entry]\nType=Application\nName=WiFile" + (Program.Profile == null ? "" : " (" + Program.Profile + ")") +
            "\nComment=Share files and chat with computers on the same Wi-Fi\n" +
            "Exec=\"" + Executable + "\"" + (Program.Profile == null ? "" : " --profile " + Program.Profile) + extraArgs + "\n" +
            "Icon=wifile\nTerminal=false\nCategories=Network;FileTransfer;\nStartupWMClass=WiFile\n";

        public static bool AutoStart
        {
            get => File.Exists(AutostartFile);
            set
            {
                try
                {
                    if (value)
                    {
                        Directory.CreateDirectory(Path.GetDirectoryName(AutostartFile));
                        File.WriteAllText(AutostartFile, DesktopEntry(" --minimized") + "X-GNOME-Autostart-enabled=true\n");
                    }
                    else if (File.Exists(AutostartFile)) File.Delete(AutostartFile);
                }
                catch (Exception ex) { Log.Error("autostart", ex); }
            }
        }

        /// <summary>Adds WiFile to the applications menu (and refreshes paths if the AppImage moved).</summary>
        public static void IntegrateDesktop()
        {
            try
            {
                Directory.CreateDirectory(Path.GetDirectoryName(IconFile));
                using (var s = Avalonia.Platform.AssetLoader.Open(new Uri("avares://WiFile/Assets/WiFile-256.png")))
                using (var f = File.Create(IconFile)) s.CopyTo(f);
                Directory.CreateDirectory(Path.GetDirectoryName(MenuFile));
                File.WriteAllText(MenuFile, DesktopEntry(""));
                if (AutoStart) AutoStart = true; // keep the autostart entry pointing at the current file
            }
            catch (Exception ex) { Log.Error("desktop integration", ex); }
        }

        public static bool InMenu => File.Exists(MenuFile);

        public static void RemoveFromMenu()
        {
            try { if (File.Exists(MenuFile)) File.Delete(MenuFile); } catch { }
        }
    }
}
