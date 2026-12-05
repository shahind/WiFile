using System;
using System.Threading.Tasks;
using Avalonia;
using Avalonia.Controls;
using Avalonia.Controls.Shapes;
using Avalonia.Input;
using Avalonia.Layout;
using Avalonia.Media;

namespace WiFile.Linux
{
    /// <summary>Small helpers for building the UI in code.</summary>
    static class Ui
    {
        // Simple vector icons (24x24), so nothing depends on the desktop's icon theme.
        public const string FolderIcon = "M2,5 L9,5 L11,7 L22,7 L22,20 L2,20 Z";
        public const string FileIcon = "M5,2 L14,2 L19,7 L19,22 L5,22 Z M14,2 L14,7 L19,7";
        public const string ImageIcon = "M3,4 L21,4 L21,20 L3,20 Z M5,17 L10,11 L13,14 L16,10 L19,17 Z";
        public const string UpIcon = "M12,5 L19,12 L15,12 L15,19 L9,19 L9,12 L5,12 Z";
        public const string NewFolderIcon = "M2,5 L9,5 L11,7 L22,7 L22,20 L2,20 Z M11,11 L13,11 L13,13 L15,13 L15,15 L13,15 L13,17 L11,17 L11,15 L9,15 L9,13 L11,13 Z";
        public const string PasteIcon = "M8,3 L16,3 L16,6 L8,6 Z M5,5 L7,5 L7,7 L17,7 L17,5 L19,5 L19,22 L5,22 Z";
        public const string OpenIcon = "M3,5 L10,5 L12,7 L21,7 L21,10 L7,10 L4,19 L3,19 Z M7,11 L23,11 L20,20 L4,20 Z";
        public const string ClipIcon = "M16,6 L16,16 A4,4 0 0 1 8,16 L8,5 A3,3 0 0 1 14,5 L14,15 A2,2 0 0 1 10,15 L10,7 L11.5,7 L11.5,15 A0.5,0.5 0 0 0 12.5,15 L12.5,5 A1.5,1.5 0 0 0 9.5,5 L9.5,16 A2.5,2.5 0 0 0 14.5,16 L14.5,6 Z";
        public const string SendIcon = "M2,21 L23,12 L2,3 L2,10 L17,12 L2,14 Z";
        public const string PersonIcon = "M12,3 A4,4 0 1 1 12,11 A4,4 0 1 1 12,3 Z M4,21 C4,14 20,14 20,21 Z";
        public const string MoreIcon = "M5,10 A2,2 0 1 1 5,14 A2,2 0 1 1 5,10 Z M12,10 A2,2 0 1 1 12,14 A2,2 0 1 1 12,10 Z M19,10 A2,2 0 1 1 19,14 A2,2 0 1 1 19,10 Z";

        public static PathIcon Icon(string data, double size = 16, IBrush brush = null)
        {
            var i = new PathIcon { Data = Geometry.Parse(data), Width = size, Height = size };
            if (brush != null) i.Foreground = brush;
            return i;
        }

        public static Button IconButton(string data, string tip, Action click)
        {
            var b = new Button
            {
                Content = Icon(data),
                Padding = new Thickness(7),
                Background = Brushes.Transparent,
                BorderThickness = new Thickness(0),
            };
            ToolTip.SetTip(b, tip);
            b.Click += (s, e) => click();
            return b;
        }

        public static MenuItem Item(string header, Action click)
        {
            var m = new MenuItem { Header = header };
            m.Click += (s, e) => click();
            return m;
        }

        public static IBrush Secondary => new SolidColorBrush(Color.FromArgb(160, 128, 128, 128));
        public static IBrush Accent => new SolidColorBrush(Color.FromRgb(0x2F, 0x7B, 0xF5));

        /// <summary>A modal message box.</summary>
        public static Task Message(Window owner, string title, string text)
        {
            var w = Dialog(title, 420);
            var ok = new Button { Content = "OK", IsDefault = true, HorizontalAlignment = HorizontalAlignment.Right, MinWidth = 80 };
            ok.Click += (s, e) => w.Close();
            w.Content = new StackPanel
            {
                Margin = new Thickness(20), Spacing = 14,
                Children =
                {
                    new TextBlock { Text = title, FontWeight = FontWeight.SemiBold, FontSize = 15, TextWrapping = TextWrapping.Wrap },
                    new TextBlock { Text = text, TextWrapping = TextWrapping.Wrap },
                    ok,
                },
            };
            return owner.IsVisible ? w.ShowDialog(owner) : ShowAlone(w);
        }

        static Task ShowAlone(Window w)
        {
            var tcs = new TaskCompletionSource<bool>();
            w.Closed += (s, e) => tcs.TrySetResult(true);
            w.Show();
            return tcs.Task;
        }

        /// <summary>Asks for a line of text; returns null if cancelled.</summary>
        public static async Task<string> Prompt(Window owner, string title, string value, string okText = "OK")
        {
            var w = Dialog(title, 400);
            string result = null;
            var box = new TextBox { Text = value ?? "" };
            var ok = new Button { Content = okText, IsDefault = true, MinWidth = 80 };
            var cancel = new Button { Content = "Cancel", IsCancel = true, MinWidth = 80 };
            ok.Click += (s, e) => { result = box.Text; w.Close(); };
            cancel.Click += (s, e) => w.Close();
            w.Content = new StackPanel
            {
                Margin = new Thickness(20), Spacing = 12,
                Children =
                {
                    new TextBlock { Text = title, FontWeight = FontWeight.SemiBold, TextWrapping = TextWrapping.Wrap },
                    box,
                    new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8, HorizontalAlignment = HorizontalAlignment.Right, Children = { cancel, ok } },
                },
            };
            w.Opened += (s, e) => { box.Focus(); box.SelectAll(); };
            await w.ShowDialog(owner);
            return result;
        }

        static Window Dialog(string title, double width) => new Window
        {
            Title = title,
            Width = width,
            SizeToContent = SizeToContent.Height,
            CanResize = false,
            ShowInTaskbar = false,
            WindowStartupLocation = WindowStartupLocation.CenterOwner,
            Icon = App.Icon(),
        };
    }
}
