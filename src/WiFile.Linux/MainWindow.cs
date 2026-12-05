using System;
using System.IO;
using Avalonia;
using Avalonia.Controls;
using Avalonia.Layout;
using Avalonia.Media;
using Avalonia.Threading;
using WiFile.Core;

namespace WiFile.Linux
{
    /// <summary>Left: the shared folder. Right: the chat. Bottom: sync status.</summary>
    sealed class MainWindow : Window
    {
        readonly WiFileNode _node;
        readonly ChatPane _chat;
        readonly TextBlock _status, _peers;
        readonly Border _banner;
        readonly TextBlock _bannerText;
        readonly Button _allow;
        public bool AllowClose;
        bool _trayHintShown;

        public MainWindow(WiFileNode node)
        {
            _node = node;
            Title = "WiFile" + (Program.Profile == null ? "" : " (" + Program.Profile + ")");
            Icon = App.Icon();
            Width = 1060;
            Height = 640;
            MinWidth = 760;
            MinHeight = 440;
            WindowStartupLocation = WindowStartupLocation.CenterScreen;

            var files = new FilesPane(node);
            _chat = new ChatPane(node);

            // ---- the "⋯" menu
            var more = Ui.IconButton(Ui.MoreIcon, "More", () => { });
            var menu = new ContextMenu();
            menu.Opening += (s, e) =>
            {
                menu.Items.Clear();
                var auto = new MenuItem { Header = "Start WiFile when I log in", ToggleType = MenuItemToggleType.CheckBox, IsChecked = Platform.AutoStart };
                auto.Click += (_, __) => Platform.AutoStart = !Platform.AutoStart;
                menu.Items.Add(auto);
                if (Platform.IsAppImage)
                {
                    var inMenu = new MenuItem { Header = "Show in applications menu", ToggleType = MenuItemToggleType.CheckBox, IsChecked = Platform.InMenu };
                    inMenu.Click += (_, __) => { if (Platform.InMenu) Platform.RemoveFromMenu(); else Platform.IntegrateDesktop(); };
                    menu.Items.Add(inMenu);
                }
                menu.Items.Add(Ui.Item("Change my name…", () => _ = _chat.Rename()));
                menu.Items.Add(Ui.Item("Allow WiFile through the firewall…", () => _ = AllowThroughFirewall()));
                menu.Items.Add(new Separator());
                menu.Items.Add(Ui.Item("Open shared folder", () => Platform.Open(node.Config.SharedDir)));
                menu.Items.Add(Ui.Item("Open received files", () => { Directory.CreateDirectory(node.Config.ReceiveDir); Platform.Open(node.Config.ReceiveDir); }));
                menu.Items.Add(new Separator());
                menu.Items.Add(Ui.Item("About WiFile", () => _ = Ui.Message(this, "WiFile " + typeof(MainWindow).Assembly.GetName().Version?.ToString(3),
                    "Share files and chat with every computer on the same Wi-Fi: Windows, Mac and Linux.\n\nFree software under the GNU GPL v3.\nhttps://github.com/shahind/WiFile")));
                menu.Items.Add(Ui.Item("Quit WiFile", () => ((App)Application.Current).Quit()));
            };
            more.ContextMenu = menu;
            more.Click += (s, e) => menu.Open(more);

            // ---- firewall banner
            _banner = new Border
            {
                IsVisible = false,
                Background = new SolidColorBrush(Color.FromArgb(40, 255, 160, 0)),
                Padding = new Thickness(10, 6),
            };
            _bannerText = new TextBlock { TextWrapping = TextWrapping.Wrap, VerticalAlignment = VerticalAlignment.Center };
            _allow = new Button { Content = "Allow WiFile", Margin = new Thickness(10, 0, 0, 0), VerticalAlignment = VerticalAlignment.Center };
            _allow.Click += async (s, e) => await AllowThroughFirewall();
            var bannerRow = new DockPanel();
            DockPanel.SetDock(_allow, Dock.Right);
            bannerRow.Children.Add(_allow);
            bannerRow.Children.Add(_bannerText);
            _banner.Child = bannerRow;
            Firewall.DataDir = node.Config.DataDir;
            node.Connector.InboundBlocked += () => Dispatcher.UIThread.Post(() => ShowFirewallBanner(blocked: true));
            // A firewall drops the discovery beacons silently, so check for one up front.
            System.Threading.Tasks.Task.Run(() =>
            {
                if (Firewall.NeedsRule(node.Config.DiscoveryPort, node.Server.Port))
                    Dispatcher.UIThread.Post(() => ShowFirewallBanner(blocked: false));
            });

            // ---- status bar
            _status = new TextBlock { VerticalAlignment = VerticalAlignment.Center, TextTrimming = TextTrimming.CharacterEllipsis };
            _peers = new TextBlock { VerticalAlignment = VerticalAlignment.Center, Foreground = Ui.Secondary };
            var statusBar = new DockPanel { Margin = new Thickness(10, 4) };
            DockPanel.SetDock(_peers, Dock.Right);
            DockPanel.SetDock(more, Dock.Right);
            statusBar.Children.Add(more);
            statusBar.Children.Add(_peers);
            statusBar.Children.Add(_status);

            var split = new Grid { ColumnDefinitions = new ColumnDefinitions("3*,Auto,2*") };
            var chatBorder = new Border { Child = _chat, MinWidth = 300 };
            var splitter = new GridSplitter { Width = 4, ResizeDirection = GridResizeDirection.Columns, Background = new SolidColorBrush(Color.FromArgb(40, 128, 128, 128)) };
            Grid.SetColumn(splitter, 1);
            Grid.SetColumn(chatBorder, 2);
            files.MinWidth = 360;
            split.Children.Add(files);
            split.Children.Add(splitter);
            split.Children.Add(chatBorder);

            var root = new DockPanel();
            DockPanel.SetDock(_banner, Dock.Top);
            DockPanel.SetDock(statusBar, Dock.Bottom);
            root.Children.Add(_banner);
            root.Children.Add(statusBar);
            root.Children.Add(new Border { Height = 1, Background = new SolidColorBrush(Color.FromArgb(40, 128, 128, 128)), VerticalAlignment = VerticalAlignment.Bottom });
            root.Children.Add(split);
            Content = root;

            node.Sync.StatusChanged += st => Dispatcher.UIThread.Post(() => ShowStatus(st));
            node.Discovery.PeersChanged += () => Dispatcher.UIThread.Post(ShowPeers);
            ShowStatus(node.Sync.CurrentStatus);
            ShowPeers();
        }

        void ShowFirewallBanner(bool blocked)
        {
            var kind = Firewall.Detect();
            _allow.IsVisible = kind != Firewall.Kind.None;
            _bannerText.Text = kind != Firewall.Kind.None
                ? "The firewall on this computer blocks WiFile, so other computers can't find it or send to it directly."
                : "Other computers can't connect to this one directly, so transfers take a detour. If a firewall is on, allow UDP ports "
                  + $"{_node.Config.DiscoveryPort} and {_node.Server.Port}, and TCP port {_node.Server.Port}.";
            _banner.IsVisible = true;
        }

        async System.Threading.Tasks.Task AllowThroughFirewall()
        {
            if (Firewall.Detect() == Firewall.Kind.None)
            {
                await Ui.Message(this, "No firewall found", "WiFile didn't find firewalld or ufw running on this computer, so there is nothing to allow."
                    + $"\n\nIf you use another firewall, allow UDP ports {_node.Config.DiscoveryPort} and {_node.Server.Port}, and TCP port {_node.Server.Port}.");
                return;
            }
            _allow.IsEnabled = false;
            var err = await Firewall.AllowAsync(_node.Config.DiscoveryPort, _node.Server.Port);
            _allow.IsEnabled = true;
            if (err == null)
            {
                _banner.IsVisible = false;
                _node.Discovery.Announce();
            }
            else if (err != "cancelled")
                await Ui.Message(this, "Couldn't change the firewall", err);
        }

        void ShowStatus(SyncStatus st) => _status.Text = (st.Busy ? "⟳  " : "✓  ") + st.Text;

        void ShowPeers()
        {
            var peers = _node.Discovery.Peers;
            _peers.Text = peers.Count == 0 ? "Looking for other computers…" : peers.Count == 1 ? "Connected to " + peers[0].Name : $"Connected to {peers.Count} computers";
            ToolTip.SetTip(_peers, string.Join("\n", peers.ConvertAll(p => p.Name)));
        }

        /// <summary>Closing keeps WiFile syncing in the background (tray icon, or launch it again to reopen).</summary>
        protected override void OnClosing(WindowClosingEventArgs e)
        {
            if (!AllowClose)
            {
                e.Cancel = true;
                Hide();
                if (!_trayHintShown)
                {
                    _trayHintShown = true;
                    try
                    {
                        var psi = new System.Diagnostics.ProcessStartInfo("notify-send") { UseShellExecute = false };
                        psi.ArgumentList.Add("--app-name=WiFile");
                        psi.ArgumentList.Add("--icon=wifile");
                        psi.ArgumentList.Add("WiFile keeps syncing in the background");
                        psi.ArgumentList.Add("Open it again from the tray icon or the applications menu. Quit from the ⋯ menu.");
                        psi.Environment.Remove("LD_LIBRARY_PATH");
                        System.Diagnostics.Process.Start(psi);
                    }
                    catch { }
                }
            }
            base.OnClosing(e);
        }
    }
}
