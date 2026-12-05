using System;
using System.IO;
using System.Linq;
using System.Net;
using System.Net.Sockets;
using System.Text;
using System.Threading;
using Avalonia;
using WiFile.Core;

namespace WiFile.Linux
{
    /// <summary>
    /// Command line:
    ///   --profile NAME   isolated second instance (for testing on one computer)
    ///   --minimized      start in the tray only (used by autostart)
    ///   --headless       no window: sync and receive chat from the terminal (servers, NAS, Raspberry Pi)
    ///     --shared DIR --data DIR --downloads DIR --udp PORT --tcp PORT --peer HOST:PORT --no-broadcast
    /// </summary>
    static class Program
    {
        public static string Profile;
        public static bool Minimized;
        public static WiFileNode Node;
        public static SingleInstance Instance;

        [STAThread]
        static int Main(string[] args)
        {
            Profile = Arg(args, "--profile");
            Minimized = args.Contains("--minimized");
            if (args.Contains("--headless")) return Headless(args);

            var cfg = NodeConfig.Default(Profile);
            Directory.CreateDirectory(cfg.DataDir);
            Instance = new SingleInstance(cfg.DataDir);
            if (!Instance.TryBecomePrimary())
            {
                Instance.SignalPrimary(); // bring the running instance to the front
                return 0;
            }

            try
            {
                Node = new WiFileNode(cfg);
                Node.Start();
            }
            catch (Exception ex)
            {
                Console.Error.WriteLine("WiFile could not start: " + ex.Message);
                Log.Error("start", ex);
                return 1;
            }
            AppDomain.CurrentDomain.UnhandledException += (s, e) => Log.Error("fatal", e.ExceptionObject as Exception);

            try
            {
                BuildAvaloniaApp().StartWithClassicDesktopLifetime(args, Avalonia.Controls.ShutdownMode.OnExplicitShutdown);
            }
            finally
            {
                Node.Dispose();
                Instance.Dispose();
            }
            return 0;
        }

        public static AppBuilder BuildAvaloniaApp() =>
            AppBuilder.Configure<App>()
                .UseX11()
                .UseSkia()
                .UseHarfBuzz()
                .With(new X11PlatformOptions { WmClass = "WiFile" })
                .LogToTrace();

        static string Arg(string[] args, string name)
        {
            int i = Array.IndexOf(args, name);
            return i >= 0 && i + 1 < args.Length ? args[i + 1] : null;
        }

        /// <summary>Runs a node without UI until Ctrl+C. Received chat is printed.</summary>
        static int Headless(string[] args)
        {
            var cfg = NodeConfig.Default(Profile);
            cfg.SharedDir = Arg(args, "--shared") ?? cfg.SharedDir;
            cfg.DataDir = Arg(args, "--data") ?? cfg.DataDir;
            cfg.ReceiveDir = Arg(args, "--downloads") ?? cfg.ReceiveDir;
            if (Arg(args, "--udp") is string udp) cfg.DiscoveryPort = int.Parse(udp);
            if (Arg(args, "--tcp") is string tcp) cfg.TcpPort = int.Parse(tcp);
            if (args.Contains("--no-broadcast")) cfg.UseBroadcast = false;
            for (int i = 0; i < args.Length - 1; i++)
            {
                if (args[i] != "--peer") continue;
                var hp = args[i + 1].Split(':');
                var addr = Dns.GetHostAddresses(hp[0]).First(a => a.AddressFamily == AddressFamily.InterNetwork);
                cfg.ExtraBeaconTargets.Add(new IPEndPoint(addr, hp.Length > 1 ? int.Parse(hp[1]) : cfg.DiscoveryPort));
            }
            bool echo = args.Contains("--echo"); // testing aid: reply to every text message

            Log.ToConsole = true;
            var node = new WiFileNode(cfg);
            if (Arg(args, "--name") is string name) node.Rename(name);
            node.Start();
            node.Chat.MessageReceived += m =>
            {
                Console.WriteLine(m.IsFile ? $"[chat] {m.FromName}: file {m.FileName} -> {m.LocalPath}" : $"[chat] {m.FromName}: {m.Text}");
                if (echo && !m.IsFile) node.Chat.SendText("echo: " + m.Text, m.From);
            };
            Console.WriteLine($"WiFile running headless as \"{node.Name}\", sharing {cfg.SharedDir}. Ctrl+C to stop.");
            var done = new ManualResetEventSlim();
            Console.CancelKeyPress += (s, e) => { e.Cancel = true; done.Set(); };
            AppDomain.CurrentDomain.ProcessExit += (s, e) => done.Set();
            done.Wait();
            node.Dispose();
            return 0;
        }
    }

    /// <summary>One window per user/profile: later launches ask the first one to show itself.</summary>
    sealed class SingleInstance : IDisposable
    {
        readonly string _lockFile, _socketFile;
        FileStream _lock;
        Socket _server;
        public event Action ShowRequested;

        public SingleInstance(string dataDir)
        {
            _lockFile = Path.Combine(dataDir, "instance.lock");
            _socketFile = Path.Combine(dataDir, "instance.sock");
        }

        public bool TryBecomePrimary()
        {
            try { _lock = new FileStream(_lockFile, FileMode.OpenOrCreate, FileAccess.ReadWrite, FileShare.None); }
            catch (IOException) { return false; }
            try
            {
                File.Delete(_socketFile);
                _server = new Socket(AddressFamily.Unix, SocketType.Stream, ProtocolType.Unspecified);
                _server.Bind(new UnixDomainSocketEndPoint(_socketFile));
                _server.Listen(4);
                new Thread(() =>
                {
                    while (true)
                    {
                        try { using (_server.Accept()) ShowRequested?.Invoke(); }
                        catch { break; }
                    }
                }) { IsBackground = true, Name = "WiFile-Instance" }.Start();
            }
            catch (Exception ex) { Log.Error("instance socket", ex); }
            return true;
        }

        public void SignalPrimary()
        {
            try
            {
                using (var s = new Socket(AddressFamily.Unix, SocketType.Stream, ProtocolType.Unspecified))
                {
                    s.Connect(new UnixDomainSocketEndPoint(_socketFile));
                    s.Send(Encoding.ASCII.GetBytes("show"));
                }
            }
            catch { }
        }

        public void Dispose()
        {
            try { _server?.Close(); File.Delete(_socketFile); } catch { }
            _lock?.Dispose();
        }
    }
}
