using System;
using Avalonia;
using Avalonia.Controls;
using Avalonia.Controls.ApplicationLifetimes;
using Avalonia.Markup.Xaml.Styling;
using Avalonia.Platform;
using Avalonia.Styling;
using Avalonia.Threading;
using Avalonia.Themes.Fluent;

namespace WiFile.Linux
{
    public sealed class App : Application
    {
        MainWindow _window;
        IClassicDesktopStyleApplicationLifetime _desktop;

        public override void Initialize()
        {
            Styles.Add(new FluentTheme());
            RequestedThemeVariant = ThemeVariant.Default; // follows the desktop's light/dark setting
            Name = "WiFile";
        }

        public override void OnFrameworkInitializationCompleted()
        {
            _desktop = (IClassicDesktopStyleApplicationLifetime)ApplicationLifetime;
            _window = new MainWindow(Program.Node);
            FirstRun();
            BuildTray();
            Program.Instance.ShowRequested += () => Dispatcher.UIThread.Post(ShowWindow);
            if (!Program.Minimized) ShowWindow();
            base.OnFrameworkInitializationCompleted();
        }

        void FirstRun()
        {
            var s = Program.Node.Settings;
            if (!s.AutoStartConfigured)
            {
                s.AutoStartConfigured = true;
                s.Save();
                if (Platform.IsAppImage && Program.Profile == null)
                {
                    Platform.AutoStart = true;
                    Platform.IntegrateDesktop();
                }
            }
            else if (Platform.IsAppImage && Platform.InMenu) Platform.IntegrateDesktop(); // the AppImage may have moved
        }

        public static WindowIcon Icon() => new WindowIcon(AssetLoader.Open(new Uri("avares://WiFile/Assets/WiFile-256.png")));

        void BuildTray()
        {
            var menu = new NativeMenu();
            var open = new NativeMenuItem("Open WiFile");
            open.Click += (s, e) => ShowWindow();
            var folder = new NativeMenuItem("Open shared folder");
            folder.Click += (s, e) => Platform.Open(Program.Node.Config.SharedDir);
            var quit = new NativeMenuItem("Quit WiFile");
            quit.Click += (s, e) => Quit();
            menu.Add(open);
            menu.Add(folder);
            menu.Add(new NativeMenuItemSeparator());
            menu.Add(quit);
            var tray = new TrayIcon { Icon = Icon(), ToolTipText = "WiFile", Menu = menu, IsVisible = true };
            tray.Clicked += (s, e) => ShowWindow();
            TrayIcon.SetIcons(this, new TrayIcons { tray });
        }

        public void ShowWindow()
        {
            _window.Show();
            if (_window.WindowState == WindowState.Minimized) _window.WindowState = WindowState.Normal;
            _window.Activate();
        }

        public void Quit()
        {
            _window.AllowClose = true;
            _desktop.Shutdown();
        }
    }
}
