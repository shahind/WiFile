using System;
using System.Collections.Generic;
using System.Collections.ObjectModel;
using System.IO;
using System.Linq;
using System.Threading.Tasks;
using Avalonia;
using Avalonia.Controls;
using Avalonia.Controls.Templates;
using Avalonia.Input;
using Avalonia.Input.Platform;
using Avalonia.Interactivity;
using Avalonia.Layout;
using Avalonia.Media;
using Avalonia.Platform.Storage;
using Avalonia.Threading;
using Avalonia.VisualTree;
using WiFile.Core;

namespace WiFile.Linux
{
    sealed class FileRow
    {
        public string Path, Name;
        public bool IsDir;
        public long Size;
        public DateTime Modified;
        static readonly HashSet<string> ImageExt = new HashSet<string>(StringComparer.OrdinalIgnoreCase)
            { ".png", ".jpg", ".jpeg", ".gif", ".bmp", ".webp", ".tif", ".tiff", ".svg", ".heic" };
        public bool IsImage => !IsDir && ImageExt.Contains(System.IO.Path.GetExtension(Name));
    }

    /// <summary>The shared folder (~/WiFile): browse, drag and drop in and out, rename, delete, paste.</summary>
    sealed class FilesPane : DockPanel
    {
        readonly WiFileNode _node;
        readonly string _root;
        string _folder;
        readonly ObservableCollection<FileRow> _rows = new ObservableCollection<FileRow>();
        readonly ListBox _list;
        readonly StackPanel _crumbs;
        readonly Border _dropHint;
        readonly TextBlock _empty;
        bool _reloadQueued;
        Point? _pressAt;
        PointerPressedEventArgs _pressArgs;
        FileRow _pressRow;        // row pressed while part of a multi-selection: select it alone on release
        bool _dragging;           // a drag started from this list is in progress
        Panel _dropRow;           // folder row highlighted as the drop target

        Window Owner => (Window)TopLevel.GetTopLevel(this);

        public FilesPane(WiFileNode node)
        {
            _node = node;
            _root = Path.GetFullPath(node.Config.SharedDir).TrimEnd('/');
            _folder = _root;

            // ---- toolbar with a clickable path
            _crumbs = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
            var tools = new StackPanel
            {
                Orientation = Orientation.Horizontal,
                Children =
                {
                    Ui.IconButton(Ui.NewFolderIcon, "New folder", () => _ = NewFolder()),
                    Ui.IconButton(Ui.PasteIcon, "Paste (Ctrl+V): files, or text from the clipboard", () => _ = Paste()),
                    Ui.IconButton(Ui.OpenIcon, "Open in the file manager", () => Platform.Open(_folder)),
                },
            };
            var bar = new DockPanel { Margin = new Thickness(6, 4) };
            var up = Ui.IconButton(Ui.UpIcon, "Up one folder (Backspace)", GoUp);
            DockPanel.SetDock(up, Dock.Left);
            DockPanel.SetDock(tools, Dock.Right);
            bar.Children.Add(up);
            bar.Children.Add(tools);
            bar.Children.Add(_crumbs);
            DockPanel.SetDock(bar, Dock.Top);
            Children.Add(bar);

            // ---- column headers
            var header = Row("Name", "Date modified", "Size", true);
            header.Margin = new Thickness(12, 2, 12, 4);
            DockPanel.SetDock(header, Dock.Top);
            Children.Add(header);

            // ---- the list
            _list = new ListBox
            {
                ItemsSource = _rows,
                SelectionMode = SelectionMode.Multiple,
                ItemTemplate = new FuncDataTemplate<FileRow>((r, _) => r == null ? new Panel() : RowFor(r)),
                Background = Brushes.Transparent,
            };
            _list.DoubleTapped += (s, e) => { if (Selected().FirstOrDefault() is FileRow r) OpenRow(r); };
            _list.KeyDown += OnListKey;
            _list.ContextMenu = new ContextMenu();
            _list.ContextMenu.Opening += (s, e) => BuildMenu(_list.ContextMenu);
            _list.AddHandler(PointerPressedEvent, (s, e) =>
            {
                _pressAt = null; _pressRow = null;
                // Only a press on a row can start a drag (not the scroll bar or the empty area).
                if (!e.GetCurrentPoint(_list).Properties.IsLeftButtonPressed || !(RowAt(e.Source)?.Tag is FileRow r)) return;
                _pressAt = e.GetPosition(_list);
                _pressArgs = e;               // a drag has to be started with the press event
                // Pressing a row that's already part of a multi-selection keeps the selection, so all of it
                // can be dragged; a plain click (no drag) selects just that row on release.
                if (e.KeyModifiers == KeyModifiers.None && e.ClickCount == 1 && _list.SelectedItems.Count > 1 && _list.SelectedItems.Contains(r))
                {
                    _pressRow = r;
                    e.Handled = true;
                }
            }, RoutingStrategies.Tunnel);
            _list.AddHandler(PointerReleasedEvent, (s, e) =>
            {
                if (_pressRow != null) { _list.SelectedItems.Clear(); _list.SelectedItem = _pressRow; }
                _pressAt = null; _pressRow = null;
            }, RoutingStrategies.Tunnel);
            _list.PointerMoved += OnPointerMoved;

            _empty = new TextBlock
            {
                Text = "Drop files here to share them with every computer on this network",
                Foreground = Ui.Secondary, TextWrapping = TextWrapping.Wrap, TextAlignment = TextAlignment.Center,
                HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center,
                Margin = new Thickness(40), IsHitTestVisible = false,
            };
            _dropHint = new Border { BorderBrush = Ui.Accent, BorderThickness = new Thickness(3), CornerRadius = new CornerRadius(6), IsVisible = false, IsHitTestVisible = false };
            var area = new Panel { Children = { _list, _empty, _dropHint } };
            Children.Add(area);

            DragDrop.SetAllowDrop(this, true);
            AddHandler(DragDrop.DragEnterEvent, OnDragOver);
            AddHandler(DragDrop.DragOverEvent, OnDragOver);
            AddHandler(DragDrop.DragLeaveEvent, (s, e) =>
            {
                // DragLeave also fires when moving between child controls: only clear when really leaving.
                var p = e.GetPosition(this);
                if (p.X <= 0 || p.Y <= 0 || p.X >= Bounds.Width || p.Y >= Bounds.Height) ClearDropFeedback();
            });
            AddHandler(DragDrop.DropEvent, OnDrop);

            _node.Sync.ItemChanged += (path, isDir, removed) => Dispatcher.UIThread.Post(QueueReload);
            Reload();
        }

        // ------------------------------------------------------------------ layout

        static Grid Row(string name, string date, string size, bool header)
        {
            var g = new Grid { ColumnDefinitions = new ColumnDefinitions("*,170,80") };
            void Add(Control c, int col) { Grid.SetColumn(c, col); g.Children.Add(c); }
            Add(new TextBlock { Text = name, FontWeight = header ? FontWeight.SemiBold : FontWeight.Normal, TextTrimming = TextTrimming.CharacterEllipsis }, 0);
            Add(new TextBlock { Text = date, Foreground = Ui.Secondary, FontWeight = header ? FontWeight.SemiBold : FontWeight.Normal }, 1);
            Add(new TextBlock { Text = size, Foreground = Ui.Secondary, FontWeight = header ? FontWeight.SemiBold : FontWeight.Normal, HorizontalAlignment = HorizontalAlignment.Right }, 2);
            return g;
        }

        Control RowFor(FileRow r)
        {
            var g = new Grid { ColumnDefinitions = new ColumnDefinitions("*,170,80"), Background = Brushes.Transparent, Tag = r };
            var icon = Ui.Icon(r.IsDir ? Ui.FolderIcon : r.IsImage ? Ui.ImageIcon : Ui.FileIcon, 18,
                r.IsDir ? new SolidColorBrush(Color.FromRgb(0x5A, 0xA9, 0xF0)) : null);
            var name = new StackPanel
            {
                Orientation = Orientation.Horizontal, Spacing = 8,
                Children = { icon, new TextBlock { Text = r.Name, TextTrimming = TextTrimming.CharacterEllipsis, VerticalAlignment = VerticalAlignment.Center } },
            };
            g.Children.Add(name);
            var date = new TextBlock { Text = r.Modified.ToString("yyyy-MM-dd HH:mm"), Foreground = Ui.Secondary, VerticalAlignment = VerticalAlignment.Center };
            Grid.SetColumn(date, 1);
            g.Children.Add(date);
            var size = new TextBlock { Text = r.IsDir ? "--" : PathUtil.FormatSize(r.Size), Foreground = Ui.Secondary, HorizontalAlignment = HorizontalAlignment.Right, VerticalAlignment = VerticalAlignment.Center };
            Grid.SetColumn(size, 2);
            g.Children.Add(size);
            return g;
        }

        void BuildCrumbs()
        {
            _crumbs.Children.Clear();
            var parts = new List<string>();
            for (var d = _folder; d.Length >= _root.Length; d = Path.GetDirectoryName(d))
            {
                parts.Insert(0, d);
                if (d == _root) break;
            }
            for (int i = 0; i < parts.Count; i++)
            {
                var dir = parts[i];
                if (i > 0) _crumbs.Children.Add(new TextBlock { Text = "›", Foreground = Ui.Secondary, VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(2, 0) });
                var b = new Button
                {
                    Content = dir == _root ? "WiFile" : Path.GetFileName(dir),
                    Background = Brushes.Transparent, BorderThickness = new Thickness(0), Padding = new Thickness(4, 2),
                    FontWeight = i == parts.Count - 1 ? FontWeight.SemiBold : FontWeight.Normal,
                };
                b.Click += (s, e) => Navigate(dir);
                DragDrop.SetAllowDrop(b, true);
                b.AddHandler(DragDrop.DropEvent, (s, e) => { e.Handled = true; ClearDropFeedback(); Import(PathsFrom(e.DataTransfer), dir); });
                _crumbs.Children.Add(b);
            }
        }

        // ------------------------------------------------------------------ navigation

        public void Navigate(string dir)
        {
            _folder = Path.GetFullPath(dir).TrimEnd('/');
            if (!_folder.StartsWith(_root, StringComparison.Ordinal)) _folder = _root;
            Reload();
        }

        void GoUp()
        {
            if (_folder != _root) Navigate(Path.GetDirectoryName(_folder));
        }

        void QueueReload()
        {
            if (_reloadQueued) return;
            _reloadQueued = true;
            DispatcherTimer.RunOnce(() => { _reloadQueued = false; Reload(); }, TimeSpan.FromMilliseconds(250));
        }

        public void Reload()
        {
            if (!Directory.Exists(_folder))
            {
                if (_folder != _root) { _folder = _root; Reload(); }
                return;
            }
            var keep = new HashSet<string>(Selected().Select(r => r.Path));
            var rows = new List<FileRow>();
            try
            {
                foreach (var fsi in new DirectoryInfo(_folder).EnumerateFileSystemInfos())
                {
                    if (fsi.Name.StartsWith(".") || PathUtil.IsIgnored(fsi.Name)) continue;
                    rows.Add(new FileRow
                    {
                        Path = fsi.FullName, Name = fsi.Name, IsDir = fsi is DirectoryInfo,
                        Size = fsi is FileInfo fi ? fi.Length : 0, Modified = fsi.LastWriteTime,
                    });
                }
            }
            catch (Exception ex) { Log.Error("list " + _folder, ex); }
            rows = rows.OrderBy(r => r.IsDir ? 0 : 1).ThenBy(r => r.Name, StringComparer.OrdinalIgnoreCase).ToList();
            _rows.Clear();
            foreach (var r in rows) _rows.Add(r);
            foreach (var r in _rows.Where(r => keep.Contains(r.Path))) _list.SelectedItems.Add(r);
            _empty.IsVisible = _rows.Count == 0;
            BuildCrumbs();
            _node.Sync.RequestScan();
        }

        List<FileRow> Selected() => _list.SelectedItems?.Cast<FileRow>().ToList() ?? new List<FileRow>();

        void Select(string path)
        {
            _list.SelectedItems.Clear();
            var r = _rows.FirstOrDefault(x => x.Path == path);
            if (r != null) { _list.SelectedItems.Add(r); _list.ScrollIntoView(r); }
        }

        // ------------------------------------------------------------------ actions

        void OpenRow(FileRow r)
        {
            if (r.IsDir) Navigate(r.Path); else Platform.Open(r.Path);
        }

        void OnListKey(object sender, KeyEventArgs e)
        {
            bool ctrl = e.KeyModifiers.HasFlag(KeyModifiers.Control);
            var sel = Selected();
            if (e.Key == Key.Enter && sel.Count == 1) OpenRow(sel[0]);
            else if (e.Key == Key.Back || (e.Key == Key.Up && e.KeyModifiers.HasFlag(KeyModifiers.Alt))) GoUp();
            else if (e.Key == Key.Delete && sel.Count > 0) Trash(sel);
            else if (e.Key == Key.F2 && sel.Count == 1) _ = Rename(sel[0]);
            else if (ctrl && e.Key == Key.C && sel.Count > 0) _ = Copy(sel);
            else if (ctrl && e.Key == Key.V) _ = Paste();
            else if (ctrl && e.Key == Key.A) _list.SelectAll();
            else return;
            e.Handled = true;
        }

        void BuildMenu(ContextMenu menu)
        {
            var sel = Selected();
            menu.Items.Clear();
            if (sel.Count == 0)
            {
                menu.Items.Add(Ui.Item("New folder", () => _ = NewFolder()));
                menu.Items.Add(Ui.Item("Paste", () => _ = Paste()));
                menu.Items.Add(new Separator());
                menu.Items.Add(Ui.Item("Open in file manager", () => Platform.Open(_folder)));
                return;
            }
            menu.Items.Add(Ui.Item("Open", () => sel.ForEach(OpenRow)));
            menu.Items.Add(Ui.Item("Show in file manager", () => Platform.Reveal(sel[0].Path)));
            menu.Items.Add(new Separator());
            if (sel.Count == 1) menu.Items.Add(Ui.Item("Rename…", () => _ = Rename(sel[0])));
            menu.Items.Add(Ui.Item("Copy", () => _ = Copy(sel)));
            menu.Items.Add(Ui.Item("Move to Trash", () => Trash(sel)));
            menu.Items.Add(new Separator());
            menu.Items.Add(Ui.Item("New folder", () => _ = NewFolder()));
        }

        async Task NewFolder()
        {
            var name = await Ui.Prompt(Owner, "New folder", "New folder", "Create");
            if (string.IsNullOrWhiteSpace(name)) return;
            if (!PathUtil.IsSafe(name.Trim()) || name.Contains('/')) { await BadName(); return; }
            var path = PathUtil.UniquePath(_folder, name.Trim());
            try { Directory.CreateDirectory(path); }
            catch (Exception ex) { await Ui.Message(Owner, "Could not create the folder", ex.Message); return; }
            Reload();
            Select(path);
        }

        Task BadName() => Ui.Message(Owner, "That name can't be used",
            "Names must also work on Windows PCs, so they can't contain \\ / : * ? \" < > | or end with a dot or space.");

        async Task Rename(FileRow r)
        {
            var name = (await Ui.Prompt(Owner, "Rename “" + r.Name + "”", r.Name, "Rename"))?.Trim();
            if (string.IsNullOrEmpty(name) || name == r.Name) return;
            if (!IsWindowsSafe(name)) { await BadName(); return; }
            var dest = Path.Combine(Path.GetDirectoryName(r.Path), name);
            try
            {
                if (File.Exists(dest) || Directory.Exists(dest))
                    throw new IOException("Something with that name already exists here.");
                if (r.IsDir) Directory.Move(r.Path, dest); else File.Move(r.Path, dest);
            }
            catch (Exception ex) { await Ui.Message(Owner, "Could not rename " + r.Name, ex.Message); return; }
            Reload();
            Select(dest);
        }

        static readonly char[] WindowsInvalid = "\"<>|:*?\\/".ToCharArray();
        static bool IsWindowsSafe(string name) =>
            name.IndexOfAny(WindowsInvalid) < 0 && !name.Any(c => c < 32) && !name.EndsWith(".") && !name.EndsWith(" ") && name != "." && name != "..";

        void Trash(List<FileRow> rows)
        {
            foreach (var r in rows)
            {
                try { MoveToTrash(r.Path); }
                catch (Exception ex) { _ = Ui.Message(Owner, "Could not move " + r.Name + " to the Trash", ex.Message); }
            }
            Reload();
        }

        /// <summary>Moves to the desktop Trash (gio, which handles every disk), or deletes if that's unavailable.</summary>
        static void MoveToTrash(string path)
        {
            try
            {
                var psi = new System.Diagnostics.ProcessStartInfo("gio") { UseShellExecute = false, RedirectStandardError = true };
                psi.ArgumentList.Add("trash");
                psi.ArgumentList.Add(path);
                psi.Environment.Remove("LD_LIBRARY_PATH");
                var p = System.Diagnostics.Process.Start(psi);
                p.WaitForExit(10000);
                if (p.ExitCode == 0 && !File.Exists(path) && !Directory.Exists(path)) return;
            }
            catch { }
            if (Directory.Exists(path)) Directory.Delete(path, true); else File.Delete(path);
        }

        async Task Copy(List<FileRow> rows)
        {
            var top = TopLevel.GetTopLevel(this);
            var items = new List<IStorageItem>();
            foreach (var r in rows)
            {
                IStorageItem item = r.IsDir ? await top.StorageProvider.TryGetFolderFromPathAsync(r.Path)
                                            : await top.StorageProvider.TryGetFileFromPathAsync(r.Path);
                if (item != null) items.Add(item);
            }
            await top.Clipboard.SetFilesAsync(items);
        }

        /// <summary>Paste files, or text from the clipboard as a new file.</summary>
        public async Task Paste()
        {
            var clip = TopLevel.GetTopLevel(this).Clipboard;
            var paths = new List<string>();
            try
            {
                if (await clip.TryGetFilesAsync() is IEnumerable<IStorageItem> items)
                    paths.AddRange(items.Select(i => i.TryGetLocalPath()).Where(p => p != null));
            }
            catch { }
            var text = paths.Count == 0 ? await clip.TryGetTextAsync() : null;
            if (paths.Count == 0 && !string.IsNullOrEmpty(text))
            {
                // A list of files copied as text (file:// URIs or paths)?
                var lines = text.Split('\n', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries)
                    .Select(l => l.StartsWith("file://") ? Uri.UnescapeDataString(new Uri(l).LocalPath) : l).ToList();
                if (lines.All(l => l.StartsWith("/") && (File.Exists(l) || Directory.Exists(l)))) paths.AddRange(lines);
            }
            if (paths.Count > 0) { Import(paths, _folder); return; }
            if (!string.IsNullOrEmpty(text))
            {
                var file = PathUtil.UniquePath(_folder, $"Pasted text {DateTime.Now:yyyy-MM-dd HHmmss}.txt");
                File.WriteAllText(file, text);
                Reload();
                Select(file);
            }
        }

        // ------------------------------------------------------------------ drag and drop

        /// <summary>Local paths of dropped files. Read during the drop event: the data is gone once it returns.</summary>
        static List<string> PathsFrom(IDataTransfer data)
        {
            return data.TryGetFiles()?.Select(f => f.TryGetLocalPath()).Where(p => p != null).ToList() ?? new List<string>();
        }

        /// <summary>The row (the Grid tagged with its FileRow) that contains a hit-tested element, if any.</summary>
        static Panel RowAt(object source)
        {
            for (var v = source as Visual; v != null; v = v.GetVisualParent())
                if (v is Panel p && p.Tag is FileRow) return p;
            return null;
        }

        /// <summary>The folder a drop at this point goes into: a folder row under the pointer, else the open folder.</summary>
        string DropTarget(DragEventArgs e, out Panel row)
        {
            row = RowAt(e.Source);
            if (row?.Tag is FileRow r && r.IsDir && !(_dragging && _list.SelectedItems.Contains(r))) return r.Path;
            row = null;
            return _folder;
        }

        void OnDragOver(object sender, DragEventArgs e)
        {
            if (!e.DataTransfer.Contains(DataFormat.File)) { e.DragEffects = DragDropEffects.None; ClearDropFeedback(); return; }
            var target = DropTarget(e, out var row);
            // Files dragged from this list move between folders; dropping them where they already are does nothing.
            if (_dragging)
                e.DragEffects = target == _folder ? DragDropEffects.None : DragDropEffects.Move;
            else
                e.DragEffects = DragDropEffects.Copy;
            if (_dropRow != row)
            {
                if (_dropRow != null) _dropRow.Background = Brushes.Transparent;
                _dropRow = row;
                if (row != null) row.Background = new SolidColorBrush(Color.FromArgb(70, 0x2F, 0x7B, 0xF5));
            }
            _dropHint.IsVisible = e.DragEffects != DragDropEffects.None && row == null && !_dragging;
            e.Handled = true;
        }

        void ClearDropFeedback()
        {
            _dropHint.IsVisible = false;
            if (_dropRow != null) _dropRow.Background = Brushes.Transparent;
            _dropRow = null;
        }

        void OnDrop(object sender, DragEventArgs e)
        {
            var target = DropTarget(e, out _);
            ClearDropFeedback();
            if (_dragging && target == _folder) return;
            Import(PathsFrom(e.DataTransfer), target);
        }

        /// <summary>Copies files into the share (moves, if they're already inside it), off the UI thread.</summary>
        async void Import(List<string> paths, string target)
        {
            if (paths.Count == 0) return;
            var errors = await Task.Run(() => ImportNow(paths, target));
            Reload();
            foreach (var (name, msg) in errors.Take(3)) await Ui.Message(Owner, "Could not copy " + name, msg);
        }

        List<(string, string)> ImportNow(List<string> paths, string target)
        {
            var errors = new List<(string, string)>();
            foreach (var src in paths)
            {
                var s = src.TrimEnd('/');
                var name = Path.GetFileName(s);
                if (Path.GetDirectoryName(s) == target) continue;                         // dropped onto its own folder
                if (target == s || target.StartsWith(s + "/", StringComparison.Ordinal)) continue; // into itself
                if (!IsWindowsSafe(name)) name = PathUtil.SafeFileName(name.Replace(':', '_'));
                var dest = PathUtil.UniquePath(target, name);
                try
                {
                    bool inside = s.StartsWith(_root + "/", StringComparison.Ordinal);
                    if (Directory.Exists(s))
                    {
                        if (inside) Directory.Move(s, dest); else CopyDir(s, dest);
                    }
                    else if (File.Exists(s))
                    {
                        if (inside) File.Move(s, dest); else File.Copy(s, dest);
                    }
                }
                catch (Exception ex) { errors.Add((name, ex.Message)); }
            }
            return errors;
        }

        static void CopyDir(string src, string dest)
        {
            Directory.CreateDirectory(dest);
            foreach (var f in Directory.GetFiles(src)) File.Copy(f, Path.Combine(dest, Path.GetFileName(f)));
            foreach (var d in Directory.GetDirectories(src)) CopyDir(d, Path.Combine(dest, Path.GetFileName(d)));
        }

        async void OnPointerMoved(object sender, PointerEventArgs e)
        {
            if (_pressAt == null || !e.GetCurrentPoint(_list).Properties.IsLeftButtonPressed) return;
            var d = e.GetPosition(_list) - _pressAt.Value;
            if (Math.Abs(d.X) + Math.Abs(d.Y) < 8) return;
            var press = _pressArgs;
            _pressAt = null; _pressArgs = null;
            _pressRow = null;
            var sel = Selected();
            if (sel.Count == 0) return;
            var top = TopLevel.GetTopLevel(this);
            var items = new List<IStorageItem>();
            foreach (var r in sel)
            {
                IStorageItem item = r.IsDir ? await top.StorageProvider.TryGetFolderFromPathAsync(r.Path)
                                            : await top.StorageProvider.TryGetFileFromPathAsync(r.Path);
                if (item != null) items.Add(item);
            }
            if (items.Count == 0 || press == null) return;
            var data = new DataTransfer();
            foreach (var item in items) data.Add(DataTransferItem.CreateFile(item));
            _dragging = true;
            try { await DragDrop.DoDragDropAsync(press, data, DragDropEffects.Copy | DragDropEffects.Move); }
            catch (Exception ex) { Log.Error("drag", ex); }
            finally { _dragging = false; ClearDropFeedback(); }
        }
    }
}
