using System;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Threading.Tasks;

namespace WiFile.Linux
{
    /// <summary>
    /// Opens WiFile's ports in the Linux firewall (firewalld on Fedora/openSUSE, ufw on Ubuntu/Mint),
    /// asking for the administrator password through pkexec. Firewalls silently drop the discovery
    /// beacons, so without this other computers never find this one.
    /// </summary>
    static class Firewall
    {
        public enum Kind { None, Firewalld, Ufw }

        public static string DataDir;
        static string MarkerFile => Path.Combine(DataDir ?? Path.GetTempPath(), "firewall-allowed");

        public static Kind Detect()
        {
            if (Has("firewall-cmd") && Output("firewall-cmd", "--state").Trim() == "running") return Kind.Firewalld;
            if (Has("ufw") && UfwEnabled()) return Kind.Ufw;
            return Kind.None;
        }

        static bool UfwEnabled()
        {
            try
            {
                return File.ReadAllLines("/etc/ufw/ufw.conf")
                    .Any(l => l.Replace(" ", "").Equals("ENABLED=yes", StringComparison.OrdinalIgnoreCase));
            }
            catch { return false; }
        }

        /// <summary>True if a firewall is on and WiFile's ports don't seem to be open yet.</summary>
        public static bool NeedsRule(int udp, int tcp)
        {
            switch (Detect())
            {
                case Kind.Firewalld:
                    // Queries work without the password.
                    return Ports(udp, tcp).Any(p => Output("firewall-cmd", "--query-port=" + p).Trim() != "yes");
                case Kind.Ufw:
                    // ufw's rules are only readable by root: remember whether we added them.
                    return !File.Exists(MarkerFile);
                default:
                    return false;
            }
        }

        static string[] Ports(int udp, int tcp) => new[] { udp + "/udp", tcp + "/udp", tcp + "/tcp" };

        /// <summary>The commands that open the ports (also shown to the user if pkexec isn't available).</summary>
        public static string Command(Kind kind, int udp, int tcp)
        {
            var ports = Ports(udp, tcp);
            return kind == Kind.Firewalld
                ? "firewall-cmd --permanent " + string.Join(" ", ports.Select(p => "--add-port=" + p)) + " && firewall-cmd --reload"
                : string.Join(" && ", ports.Select(p => $"ufw allow {p} comment WiFile"));
        }

        /// <summary>Adds the rules; returns null on success or an error message.</summary>
        public static Task<string> AllowAsync(int udp, int tcp) => Task.Run(() =>
        {
            var kind = Detect();
            if (kind == Kind.None) return null;
            var cmd = Command(kind, udp, tcp);
            if (!Has("pkexec"))
                return "Run this in a terminal to allow WiFile through the firewall:\n\nsudo sh -c '" + cmd + "'";
            var (code, err) = Run("pkexec", "/bin/sh", "-c", cmd);
            if (code == 126 || code == 127) return "cancelled";
            if (code != 0) return (err.Trim().Length > 0 ? err.Trim() : "The firewall command failed.") +
                                  "\n\nYou can run it yourself:\n\nsudo sh -c '" + cmd + "'";
            try { File.WriteAllText(MarkerFile, cmd + "\n"); } catch { }
            return null;
        });

        static bool Has(string exe) => Find(exe) != null;

        // firewall-cmd and ufw live in sbin, which isn't always on a user's PATH.
        static string Find(string exe) =>
            (Environment.GetEnvironmentVariable("PATH") ?? "/usr/bin:/bin").Split(':')
                .Concat(new[] { "/usr/sbin", "/sbin", "/usr/bin", "/bin" })
                .Where(d => d.Length > 0).Select(d => Path.Combine(d, exe)).FirstOrDefault(File.Exists);

        static string Output(string exe, params string[] args)
        {
            try
            {
                var psi = Psi(exe, args);
                using (var p = Process.Start(psi))
                {
                    var o = p.StandardOutput.ReadToEnd();
                    p.WaitForExit(5000);
                    return o;
                }
            }
            catch { return ""; }
        }

        static (int, string) Run(string exe, params string[] args)
        {
            try
            {
                using (var p = Process.Start(Psi(exe, args)))
                {
                    var err = p.StandardError.ReadToEndAsync();
                    p.StandardOutput.ReadToEnd();
                    p.WaitForExit();
                    return (p.ExitCode, err.Result);
                }
            }
            catch (Exception ex) { return (1, ex.Message); }
        }

        static ProcessStartInfo Psi(string exe, string[] args)
        {
            var psi = new ProcessStartInfo(Find(exe) ?? exe)
            {
                UseShellExecute = false,
                RedirectStandardOutput = true,
                RedirectStandardError = true,
            };
            foreach (var a in args) psi.ArgumentList.Add(a);
            psi.Environment.Remove("LD_LIBRARY_PATH");
            psi.Environment["PATH"] = (Environment.GetEnvironmentVariable("PATH") ?? "/usr/bin:/bin") + ":/usr/sbin:/sbin";
            return psi;
        }
    }
}
