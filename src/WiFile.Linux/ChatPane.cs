using System;
using System.Collections.Generic;
using System.IO;
using System.IO.Compression;
using System.Linq;
using System.Text.RegularExpressions;
using System.Threading.Tasks;
using Avalonia;
using Avalonia.Controls;
using Avalonia.Input;
using Avalonia.Input.Platform;
using Avalonia.Interactivity;
using Avalonia.Layout;
using Avalonia.Media;
using Avalonia.Media.Imaging;
using Avalonia.Platform.Storage;
using Avalonia.Threading;
using WiFile.Core;

namespace WiFile.Linux
{
    /// <summary>Chat with everyone or one computer: text, links, images and any file (folders are zipped).</summary>
    sealed class ChatPane : DockPanel
    {
        sealed class Target { public string Id; public string Name; public override string ToString() => Name; }

        static readonly HashSet<string> ImageExt = new HashSet<string>(StringComparer.OrdinalIgnoreCase)
            { ".png", ".jpg", ".jpeg", ".gif", ".bmp", ".webp" };
        static readonly Regex UrlRx = new Regex(@"https?://\S+", RegexOptions.Compiled);

        readonly WiFileNode _node;
        readonly StackPanel _messages;
        readonly ScrollViewer _scroll;
        readonly ComboBox _to;
        readonly TextBox _input;
        readonly Button _me;
        readonly TextBlock _online, _intro;
        readonly Border _dropHint;
        readonly Dictionary<string, (Control row, TextBlock header, ChatMessage msg)> _rows = new Dictionary<string, (Control, TextBlock, ChatMessage)>();

        Window Owner => (Window)TopLevel.GetTopLevel(this);

        public ChatPane(WiFileNode node)
        {
            _node = node;

            // ---- header: my name + who's online
            _me = new Button { Background = Brushes.Transparent, BorderThickness = new Thickness(0), Padding = new Thickness(4) };
            ToolTip.SetTip(_me, "Change my name");
            _me.Click += async (s, e) => await Rename();
            _online = new TextBlock { Foreground = Ui.Secondary, VerticalAlignment = VerticalAlignment.Center, FontSize = 12 };
            var header = new DockPanel { Margin = new Thickness(8, 4) };
            DockPanel.SetDock(_online, Dock.Right);
            header.Children.Add(_online);
            header.Children.Add(_me);
            DockPanel.SetDock(header, Dock.Top);
            Children.Add(header);

            // ---- composer
            _to = new ComboBox { MinWidth = 180 };
            _to.SelectionChanged += (s, e) => _input.PlaceholderText = "Message " + ((_to.SelectedItem as Target)?.Name ?? "Everyone");
            _input = new TextBox
            {
                AcceptsReturn = true, TextWrapping = TextWrapping.Wrap, MaxHeight = 120,
                PlaceholderText = "Message Everyone",
            };
            _input.AddHandler(KeyDownEvent, OnInputKey, RoutingStrategies.Tunnel);
            var send = Ui.IconButton(Ui.SendIcon, "Send (Enter)", SendText);
            var attach = Ui.IconButton(Ui.ClipIcon, "Send files", () => _ = PickFiles(false));
            attach.ContextMenu = new ContextMenu { Items = { Ui.Item("Send files…", () => _ = PickFiles(false)), Ui.Item("Send a folder…", () => _ = PickFiles(true)) } };
            var line = new DockPanel { LastChildFill = true };
            DockPanel.SetDock(attach, Dock.Left);
            DockPanel.SetDock(send, Dock.Right);
            line.Children.Add(attach);
            line.Children.Add(send);
            line.Children.Add(_input);
            var composer = new StackPanel
            {
                Margin = new Thickness(8), Spacing = 6,
                Children =
                {
                    new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8, Children = { new TextBlock { Text = "To:", VerticalAlignment = VerticalAlignment.Center, Foreground = Ui.Secondary }, _to } },
                    line,
                },
            };
            DockPanel.SetDock(composer, Dock.Bottom);
            Children.Add(composer);

            // ---- messages
            _intro = new TextBlock
            {
                Text = "Messages and files you send appear on the other computers right away. Received files are saved in Downloads/WiFile.",
                Foreground = Ui.Secondary, TextWrapping = TextWrapping.Wrap, TextAlignment = TextAlignment.Center, Margin = new Thickness(20, 30),
            };
            _messages = new StackPanel { Spacing = 10, Margin = new Thickness(10) };
            _messages.Children.Add(_intro);
            _scroll = new ScrollViewer { Content = _messages, HorizontalScrollBarVisibility = Avalonia.Controls.Primitives.ScrollBarVisibility.Disabled };
            _dropHint = new Border { BorderBrush = Ui.Accent, BorderThickness = new Thickness(3), CornerRadius = new CornerRadius(6), IsVisible = false, IsHitTestVisible = false };
            Children.Add(new Panel { Children = { new Border { Child = _scroll, Background = new SolidColorBrush(Color.FromArgb(18, 128, 128, 128)) }, _dropHint } });

            DragDrop.SetAllowDrop(this, true);
            AddHandler(DragDrop.DragOverEvent, (s, e) =>
            {
                e.DragEffects = e.DataTransfer.Contains(DataFormat.File) ? DragDropEffects.Copy : DragDropEffects.None;
                _dropHint.IsVisible = e.DragEffects != DragDropEffects.None;
            });
            AddHandler(DragDrop.DragLeaveEvent, (s, e) =>
            {
                // DragLeave also fires when moving between child controls: only hide when really leaving.
                var p = e.GetPosition(this);
                if (p.X <= 0 || p.Y <= 0 || p.X >= Bounds.Width || p.Y >= Bounds.Height) _dropHint.IsVisible = false;
            });
            AddHandler(DragDrop.DropEvent, (s, e) =>
            {
                _dropHint.IsVisible = false;
                SendPaths(e.DataTransfer.TryGetFiles()?.Select(f => f.TryGetLocalPath()).Where(p => p != null).ToList());
            });

            _node.Chat.MessageReceived += m => Dispatcher.UIThread.Post(() => { Add(m); Notify(m); });
            _node.Chat.MessageUpdated += m => Dispatcher.UIThread.Post(() => { if (_rows.TryGetValue(m.Id, out var r)) r.header.Text = HeaderText(m); });
            _node.Chat.MessageDeleted += id => Dispatcher.UIThread.Post(() => Remove(id));
            _node.Discovery.PeersChanged += () => Dispatcher.UIThread.Post(RefreshPeers);

            foreach (var m in _node.Chat.LoadHistory()) Add(m);
            RefreshPeers();
            RefreshName();
        }

        public void RefreshName() => _me.Content = new StackPanel
        {
            Orientation = Orientation.Horizontal, Spacing = 6,
            Children = { Ui.Icon(Ui.PersonIcon, 16), new TextBlock { Text = _node.Name, TextTrimming = TextTrimming.CharacterEllipsis, VerticalAlignment = VerticalAlignment.Center } },
        };

        public async Task Rename()
        {
            var name = await Ui.Prompt(Owner, "Your name, as other computers see it", _node.Name, "Rename");
            if (name == null) return;
            _node.Rename(name);
            RefreshName();
        }

        void RefreshPeers()
        {
            var peers = _node.Discovery.Peers;
            _online.Text = peers.Count == 0 ? "No one else online" : peers.Count + " online";
            var current = (_to.SelectedItem as Target)?.Id;
            var items = new List<Target> { new Target { Id = null, Name = "Everyone" } };
            items.AddRange(peers.Select(p => new Target { Id = p.Id, Name = p.Name }));
            _to.ItemsSource = items;
            _to.SelectedItem = items.FirstOrDefault(t => t.Id == current) ?? items[0];
        }

        string ToId => (_to.SelectedItem as Target)?.Id;

        // ------------------------------------------------------------------ sending

        async void OnInputKey(object sender, KeyEventArgs e)
        {
            if (e.Key == Key.Enter && !e.KeyModifiers.HasFlag(KeyModifiers.Shift))
            {
                e.Handled = true;
                SendText();
            }
            else if (e.Key == Key.V && e.KeyModifiers.HasFlag(KeyModifiers.Control))
            {
                // Files on the clipboard are sent instead of pasted as text.
                var clip = TopLevel.GetTopLevel(this).Clipboard;
                try
                {
                    if (await clip.TryGetFilesAsync() is IEnumerable<IStorageItem> items)
                    {
                        var paths = items.Select(i => i.TryGetLocalPath()).Where(p => p != null).ToList();
                        if (paths.Count > 0) { e.Handled = true; SendPaths(paths); }
                    }
                }
                catch { }
            }
        }

        void SendText()
        {
            var text = (_input.Text ?? "").Trim();
            if (text.Length == 0) return;
            _input.Text = "";
            Add(_node.Chat.SendText(text, ToId));
        }

        public async Task PickFiles(bool folder)
        {
            var sp = TopLevel.GetTopLevel(this).StorageProvider;
            List<string> paths;
            if (folder)
                paths = (await sp.OpenFolderPickerAsync(new FolderPickerOpenOptions { Title = "Send a folder", AllowMultiple = true }))
                    .Select(f => f.TryGetLocalPath()).ToList();
            else
                paths = (await sp.OpenFilePickerAsync(new FilePickerOpenOptions { Title = "Send files", AllowMultiple = true }))
                    .Select(f => f.TryGetLocalPath()).ToList();
            SendPaths(paths.Where(p => p != null).ToList());
        }

        public void SendPaths(List<string> paths)
        {
            if (paths == null) return;
            var to = ToId;
            foreach (var p in paths)
            {
                try
                {
                    if (Directory.Exists(p))
                    {
                        // Folders travel as a zip.
                        var dir = Path.Combine(_node.Config.DataDir, "sent");
                        Directory.CreateDirectory(dir);
                        var zip = PathUtil.UniquePath(dir, Path.GetFileName(p.TrimEnd('/')) + ".zip");
                        Task.Run(() =>
                        {
                            try
                            {
                                ZipFile.CreateFromDirectory(p, zip, CompressionLevel.Fastest, true);
                                Dispatcher.UIThread.Post(() => Add(_node.Chat.SendFile(zip, to)));
                            }
                            catch (Exception ex) { Dispatcher.UIThread.Post(() => _ = Ui.Message(Owner, "Could not send " + Path.GetFileName(p), ex.Message)); }
                        });
                    }
                    else if (File.Exists(p)) Add(_node.Chat.SendFile(p, to));
                }
                catch (Exception ex) { _ = Ui.Message(Owner, "Could not send " + Path.GetFileName(p), ex.Message); }
            }
        }

        // ------------------------------------------------------------------ message list

        static string HeaderText(ChatMessage m)
        {
            var who = m.Outgoing ? "You → " + (m.To == null ? "Everyone" : m.ToName ?? "?") : (m.FromName ?? "Unknown") + (m.To == null ? "" : " → you");
            var t = m.LocalTime;
            var when = t.Date == DateTime.Today ? t.ToString("HH:mm") : t.ToString("MMM d, HH:mm");
            return who + "  ·  " + when + (string.IsNullOrEmpty(m.Status) ? "" : "  ·  " + m.Status);
        }

        void Add(ChatMessage m)
        {
            if (_rows.ContainsKey(m.Id)) return;
            _intro.IsVisible = false;
            var header = new TextBlock { Text = HeaderText(m), FontSize = 11, Foreground = Ui.Secondary };
            Control body;
            if (m.IsFile) body = FileBody(m);
            else body = new SelectableTextBlock { Text = m.Text, TextWrapping = TextWrapping.Wrap, MaxWidth = 420 };
            var bubble = new Border
            {
                Child = body,
                Padding = new Thickness(10, 7),
                CornerRadius = new CornerRadius(10),
                Background = m.Outgoing ? new SolidColorBrush(Color.FromArgb(56, 0x2F, 0x7B, 0xF5)) : new SolidColorBrush(Color.FromArgb(36, 128, 128, 128)),
                HorizontalAlignment = m.Outgoing ? HorizontalAlignment.Right : HorizontalAlignment.Left,
            };
            bubble.ContextMenu = new ContextMenu();
            bubble.ContextMenu.Opening += (s, e) => BuildMenu(bubble.ContextMenu, m);
            var row = new StackPanel
            {
                Spacing = 3,
                HorizontalAlignment = m.Outgoing ? HorizontalAlignment.Right : HorizontalAlignment.Left,
                Children = { header, bubble },
            };
            header.HorizontalAlignment = row.HorizontalAlignment;
            _messages.Children.Add(row);
            _rows[m.Id] = (row, header, m);
            Dispatcher.UIThread.Post(() => _scroll.ScrollToEnd(), DispatcherPriority.Background);
        }

        Control FileBody(ChatMessage m)
        {
            var panel = new StackPanel { Spacing = 6 };
            if (ImageExt.Contains(Path.GetExtension(m.FileName ?? "")) && File.Exists(m.LocalPath))
            {
                try
                {
                    using (var fs = File.OpenRead(m.LocalPath))
                        panel.Children.Add(new Image { Source = Bitmap.DecodeToWidth(fs, 520), MaxWidth = 260, MaxHeight = 200, HorizontalAlignment = HorizontalAlignment.Left });
                }
                catch { }
            }
            panel.Children.Add(new StackPanel
            {
                Orientation = Orientation.Horizontal, Spacing = 8,
                Children =
                {
                    Ui.Icon(Ui.FileIcon, 24),
                    new StackPanel
                    {
                        Children =
                        {
                            new TextBlock { Text = m.FileName, TextTrimming = TextTrimming.CharacterEllipsis, MaxWidth = 300 },
                            new TextBlock { Text = PathUtil.FormatSize(m.FileSize), FontSize = 11, Foreground = Ui.Secondary },
                        },
                    },
                },
            });
            var b = new Button { Content = panel, Background = Brushes.Transparent, BorderThickness = new Thickness(0), Padding = new Thickness(0), Cursor = new Cursor(StandardCursorType.Hand) };
            ToolTip.SetTip(b, "Open");
            b.Click += (s, e) => OpenFile(m);
            return b;
        }

        void BuildMenu(ContextMenu menu, ChatMessage m)
        {
            menu.Items.Clear();
            if (m.IsFile)
            {
                menu.Items.Add(Ui.Item("Open", () => OpenFile(m)));
                menu.Items.Add(Ui.Item("Show in file manager", () => { if (File.Exists(m.LocalPath)) Platform.Reveal(m.LocalPath); }));
            }
            else
            {
                menu.Items.Add(Ui.Item("Copy", () => _ = TopLevel.GetTopLevel(this).Clipboard.SetTextAsync(m.Text ?? "")));
                foreach (Match u in UrlRx.Matches(m.Text ?? "").Cast<Match>().Take(3))
                    menu.Items.Add(Ui.Item("Open " + (u.Value.Length > 40 ? u.Value.Substring(0, 40) + "…" : u.Value), () => Platform.Open(u.Value)));
            }
            menu.Items.Add(new Separator());
            menu.Items.Add(Ui.Item("Delete for me", () => _node.Chat.Delete(m, false)));
            if (m.Outgoing) menu.Items.Add(Ui.Item("Delete for everyone", () => _node.Chat.Delete(m, true)));
        }

        void OpenFile(ChatMessage m)
        {
            if (m.LocalPath != null && File.Exists(m.LocalPath)) Platform.Open(m.LocalPath);
            else _ = Ui.Message(Owner, "File not found", (m.FileName ?? "The file") + " is no longer on this computer.");
        }

        void Remove(string id)
        {
            if (!_rows.TryGetValue(id, out var r)) return;
            _messages.Children.Remove(r.row);
            _rows.Remove(id);
            _intro.IsVisible = _rows.Count == 0;
        }

        void Notify(ChatMessage m)
        {
            if (Owner?.IsActive == true) return;
            try
            {
                var psi = new System.Diagnostics.ProcessStartInfo("notify-send") { UseShellExecute = false };
                psi.ArgumentList.Add("--app-name=WiFile");
                psi.ArgumentList.Add("--icon=wifile");
                psi.ArgumentList.Add(m.FromName ?? "WiFile");
                psi.ArgumentList.Add(m.IsFile ? "Sent " + m.FileName : m.Text ?? "");
                psi.Environment.Remove("LD_LIBRARY_PATH");
                System.Diagnostics.Process.Start(psi);
            }
            catch { }
        }
    }
}
