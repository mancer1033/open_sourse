using System; using System.Collections.Generic; using System.Diagnostics; using System.Drawing; using System.Drawing.Drawing2D;
using System.IO; using System.Linq; using System.Text; using System.Windows.Forms;

[assembly: System.Reflection.AssemblyTitle("Equicord Plugin Hub")]
[assembly: System.Reflection.AssemblyProduct("Equicord Plugin Hub")]
[assembly: System.Reflection.AssemblyCompany("mancer1033")]
[assembly: System.Reflection.AssemblyDescription("Installer and update manager for Equicord and user-selected plugins.")]
[assembly: System.Reflection.AssemblyCopyright("Copyright © 2026 mancer1033")]
[assembly: System.Reflection.AssemblyVersion("2.0.1.0")]
[assembly: System.Reflection.AssemblyFileVersion("2.0.1.0")]
partial class Hub : Form {
    static string Engine() {
        var dir = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "EquicordInstaller");
        Directory.CreateDirectory(dir);
        var file = Path.Combine(dir, "engine.ps1");
        using (var s = typeof(Hub).Assembly.GetManifestResourceStream("engine.ps1")) {
            if (s == null) throw new InvalidOperationException("В сборке отсутствует встроенный ресурс engine.ps1.");
            using (var f = File.Create(file)) s.CopyTo(f);
        }
        return file;
    }
    static ProcessStartInfo Ps(string args) {
        // PowerShell runs in a visible console for user-initiated operations.
        // Do not override machine/user execution policy; the embedded script is extracted locally.
        var i = new ProcessStartInfo("powershell.exe", "-NoProfile -File \"" + Engine() + "\" " + args);
        i.UseShellExecute = false;
        i.CreateNoWindow = false;
        i.WindowStyle = ProcessWindowStyle.Normal;
        i.WorkingDirectory = Path.GetDirectoryName(Application.ExecutablePath);
        i.EnvironmentVariables["EQ_SELF"] = Application.ExecutablePath;
        return i;
    }
    [STAThread] static void Main(string[] a) {
        if (a.Contains("-auto")) { Application.EnableVisualStyles(); RunAutoCheck(); return; }
        Application.EnableVisualStyles();
        Application.Run(new Hub());
    }

    public static string RunSync(string args, out bool ok) {
        ok = false;
        try {
            var i = Ps(args);
            i.RedirectStandardOutput = i.RedirectStandardError = true;
            i.StandardOutputEncoding = i.StandardErrorEncoding = Encoding.UTF8;
            i.EnvironmentVariables["EQ_GUI"] = "1";
            using (var p = Process.Start(i)) {
                var output = new StringBuilder();
                var error = new StringBuilder();
                var sync = new object();

                p.OutputDataReceived += (s, e) => {
                    if (e.Data != null) lock (sync) output.AppendLine(e.Data);
                };
                p.ErrorDataReceived += (s, e) => {
                    if (e.Data != null) lock (sync) error.AppendLine(e.Data);
                };
                p.BeginOutputReadLine();
                p.BeginErrorReadLine();

                if (!p.WaitForExit(20 * 60 * 1000)) {
                    try {
                        p.Kill();
                        p.WaitForExit(5000);
                    } catch { }
                    lock (sync) {
                        if (error.Length > 0) output.AppendLine(error.ToString());
                        output.AppendLine("ОШИБКА: превышено время ожидания выполнения PowerShell.");
                        return output.ToString();
                    }
                }

                // The parameterless overload also waits for asynchronous output events to finish.
                p.WaitForExit();
                ok = p.ExitCode == 0;
                lock (sync) {
                    if (!ok && error.Length > 0) output.AppendLine(error.ToString());
                    return output.ToString();
                }
            }
        } catch { return ""; }
    }
    static void RunAutoCheck() {
        bool ok; var outp = RunSync("-Action check", out ok);
        if (!ok) return;
        bool core = false; var plUpd = new List<string>(); var newPl = new List<string>(); bool missing = false;
        foreach (var raw in outp.Split('\n')) {
            var t = raw.TrimEnd('\r'); if (t.Length == 0) continue;
            var f = t.Split('|');
            if (f[0] == "@@COREUPD" && f.Length == 2) core = f[1] == "1";
            else if (f[0] == "@@PLUPD" && f.Length == 2) plUpd.Add(f[1]);
            else if (f[0] == "@@NEWPL" && f.Length == 2) newPl.Add(f[1]);
            else if (f[0] == "@@MISSING") missing = true;
        }
        if (!core && plUpd.Count == 0 && newPl.Count == 0 && !missing) return;
        using (var dlg = new UpdatePrompt(core, plUpd, newPl, missing)) Application.Run(dlg);
    }
}
