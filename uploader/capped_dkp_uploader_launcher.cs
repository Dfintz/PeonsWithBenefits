// SPDX-License-Identifier: Apache-2.0
// "CappedDKP Uploader.exe" for the portable folder: starts the bundled windowless Python (runtime\pythonw.exe)
// with app\capped_dkp_uploader.py and tells it where the folder is, so settings stay in its data folder.
// Before it starts Python it installs an update the uploader has prepared in update\ready (see
// tools\capped_dkp_update.py): the old folders move to update\previous and the new ones take their place; data\ is
// never touched, and if anything fails the old ones are put back. "--restart-after <pid>" waits for that process
// to exit first (the uploader restarting itself); it is not passed on.
// Built by tools\build_uploader_portable.py with the C# compiler that ships with the .NET Framework 4 in Windows.
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Windows.Forms;

static class Launcher
{
    const string Title = "CappedDKP Uploader";
    const int Attempts = 20, PauseMs = 250;
    static readonly string[] Updatable = { "CappedDKP Uploader.exe", "app", "runtime", "README.txt", "LICENSE.txt",
                                           "THIRD-PARTY-NOTICES.txt" };

    [DllImport("user32.dll")]
    static extern bool SetProcessDPIAware();

    [STAThread]
    static int Main(string[] args)
    {
        string root = AppDomain.CurrentDomain.BaseDirectory;
        List<string> forwarded = new List<string>();
        int waitFor = 0;
        for (int index = 0; index < args.Length; index++)
        {
            if (args[index] == "--restart-after" && index + 1 < args.Length)
            {
                int.TryParse(args[++index], out waitFor);
            }
            else
            {
                forwarded.Add(args[index]);
            }
        }
        if (waitFor > 0)
        {
            WaitForExit(waitFor);
        }
        bool busy;
        string broken = ApplyUpdate(root, out busy);
        if (busy)
        {
            return 0; // another launcher is installing the update and will start the uploader itself
        }
        if (broken != null)
        {
            Fail(broken);
            return 1;
        }
        string python = Path.Combine(Path.Combine(root, "runtime"), "pythonw.exe");
        string script = Path.Combine(Path.Combine(root, "app"), "capped_dkp_uploader.py");
        string missing = !File.Exists(python) ? python : !File.Exists(script) ? script : null;
        if (missing != null)
        {
            Fail("A file the uploader needs is missing:\n\n" + missing + "\n\nExtract the whole zip file again, "
                 + "keeping its folders together, and start CappedDKP Uploader.exe from the extracted folder.");
            return 1;
        }
        StringBuilder line = new StringBuilder(Quote(script));
        line.Append(" --portable ").Append(Quote(root));
        foreach (string arg in forwarded)
        {
            line.Append(' ').Append(Quote(arg));
        }
        ProcessStartInfo start = new ProcessStartInfo(python, line.ToString());
        start.UseShellExecute = false;
        start.WorkingDirectory = root;
        // The bundled Tcl/Tk must not be swapped for another installation's.
        start.EnvironmentVariables.Remove("TCL_LIBRARY");
        start.EnvironmentVariables.Remove("TK_LIBRARY");
        try
        {
            using (Process.Start(start))
            {
            }
        }
        catch (Exception error)
        {
            Fail("Windows could not start the uploader:\n\n" + error.Message);
            return 1;
        }
        return 0;
    }

    static void WaitForExit(int pid)
    {
        try
        {
            using (Process other = Process.GetProcessById(pid))
            {
                other.WaitForExit(30000);
            }
        }
        catch (Exception)
        {
            // it has already ended
        }
    }

    // Installs the update waiting in update\ready, if it was prepared by the version that is installed now. Returns
    // null to carry on starting the uploader (what happened is left in update\result.txt for it to report), or the
    // text to show when the folder could not be put back together.
    static string ApplyUpdate(string root, out bool busy)
    {
        busy = false;
        string update = Path.Combine(root, "update");
        string ready = Path.Combine(update, "ready");
        if (!Directory.Exists(ready))
        {
            return null;
        }
        FileStream gate = Lock(Path.Combine(update, "apply.lock"), out busy);
        if (gate == null)
        {
            return null;
        }
        using (gate)
        {
            if (!Directory.Exists(ready))
            {
                return null; // another launcher got there first
            }
            string[] info = ReadLines(Path.Combine(ready, "update.txt"));
            string version = info.Length > 0 ? info[0].Trim() : "";
            string current = CurrentVersion(root);
            if (version.Length == 0 || info.Length < 2 || current.Length == 0 || info[1].Trim() != current)
            {
                DeleteTree(ready); // left over from another build
                return null;
            }
            return Swap(root, update, ready, version);
        }
    }

    static string Swap(string root, string update, string ready, string version)
    {
        List<string> names = new List<string>();
        try
        {
            foreach (string entry in Directory.GetFileSystemEntries(ready))
            {
                string name = Allowed(Path.GetFileName(entry));
                if (name != null)
                {
                    names.Add(name);
                }
            }
        }
        catch (Exception)
        {
        }
        if (!File.Exists(Path.Combine(ready, Updatable[0]))
            || !File.Exists(Path.Combine(Path.Combine(ready, "app"), "capped_dkp_uploader.py"))
            || !File.Exists(Path.Combine(Path.Combine(ready, "app"), "version.json"))
            || !File.Exists(Path.Combine(Path.Combine(ready, "runtime"), "pythonw.exe")))
        {
            DeleteTree(ready);
            Report(update, "failed", version, "The update that was downloaded is incomplete, so it was not installed.");
            return null;
        }

        string previous = Path.Combine(update, "previous");
        List<string> parked = new List<string>(), placed = new List<string>();
        try
        {
            Retry(delegate
            {
                if (Directory.Exists(previous))
                {
                    Directory.Delete(previous, true);
                }
            });
            Directory.CreateDirectory(previous);
            foreach (string name in names)
            {
                string live = Path.Combine(root, name);
                if (File.Exists(live) || Directory.Exists(live))
                {
                    Relocate(live, Path.Combine(previous, name));
                    parked.Add(name);
                }
                Relocate(Path.Combine(ready, name), live);
                placed.Add(name);
            }
        }
        catch (Exception error)
        {
            bool restored = true;
            for (int index = names.Count - 1; index >= 0; index--)
            {
                string name = names[index];
                string live = Path.Combine(root, name);
                try
                {
                    if (placed.Contains(name))
                    {
                        Relocate(live, Path.Combine(ready, name));
                    }
                    if (parked.Contains(name))
                    {
                        Relocate(Path.Combine(previous, name), live);
                    }
                }
                catch (Exception)
                {
                    restored = false;
                }
            }
            if (restored)
            {
                DeleteTree(ready);
                Report(update, "failed", version, "Windows would not let the update replace the uploader's files ("
                       + error.Message + "). The uploader was left as it was.");
                return null;
            }
            try
            {
                File.Delete(Path.Combine(ready, "update.txt"));
            }
            catch (Exception)
            {
            }
            string broken = "The update to version " + version + " could not be finished and the uploader's folder "
                            + "could not be put back the way it was:\n\n" + error.Message + "\n\nYour settings are "
                            + "safe in the data folder. Extract the full zip file of the uploader again and copy the "
                            + "data folder into it. The files that were replaced are in the update\\previous folder.";
            Report(update, "broken", version, broken);
            return broken;
        }
        DeleteTree(ready);
        Report(update, "applied", version, "");
        return null;
    }

    // The version the installed app says it is (app\version.json), or "" if it does not say.
    static string CurrentVersion(string root)
    {
        try
        {
            string text = File.ReadAllText(Path.Combine(Path.Combine(root, "app"), "version.json"), Encoding.UTF8);
            Match match = Regex.Match(text, "\"version\"\\s*:\\s*\"([^\"]+)\"");
            return match.Success ? match.Groups[1].Value : "";
        }
        catch (Exception)
        {
            return "";
        }
    }

    static string[] ReadLines(string path)
    {
        try
        {
            return File.ReadAllLines(path, Encoding.UTF8);
        }
        catch (Exception)
        {
            return new string[0];
        }
    }

    // The name as the launcher knows it if an update may replace it, else null (data\ and update\ never are).
    static string Allowed(string name)
    {
        foreach (string known in Updatable)
        {
            if (string.Equals(known, name, StringComparison.OrdinalIgnoreCase))
            {
                return known;
            }
        }
        return null;
    }

    static void Report(string update, string kind, string version, string message)
    {
        try
        {
            File.WriteAllText(Path.Combine(update, "result.txt"), kind + "\n" + version + "\n" + message + "\n",
                              new UTF8Encoding(false));
        }
        catch (Exception)
        {
        }
    }

    // Holds the file that keeps two launchers from installing at once; busy is set when another one has it.
    static FileStream Lock(string path, out bool busy)
    {
        busy = false;
        for (int attempt = 1; attempt <= Attempts; attempt++)
        {
            try
            {
                return new FileStream(path, FileMode.OpenOrCreate, FileAccess.ReadWrite, FileShare.None);
            }
            catch (IOException)
            {
                busy = true;
                Thread.Sleep(PauseMs);
            }
            catch (UnauthorizedAccessException)
            {
                break;
            }
        }
        return null;
    }

    static void Relocate(string from, string to)
    {
        Retry(delegate
        {
            if (Directory.Exists(from))
            {
                Directory.Move(from, to);
            }
            else
            {
                File.Move(from, to);
            }
        });
    }

    static void DeleteTree(string path)
    {
        try
        {
            Retry(delegate
            {
                if (Directory.Exists(path))
                {
                    Directory.Delete(path, true);
                }
            });
        }
        catch (Exception)
        {
        }
    }

    // Antivirus scanners and a not quite finished old process hold files for a moment: try again for a few seconds.
    static void Retry(Action action)
    {
        for (int attempt = 1; ; attempt++)
        {
            try
            {
                action();
                return;
            }
            catch (IOException)
            {
                if (attempt >= Attempts)
                {
                    throw;
                }
            }
            catch (UnauthorizedAccessException)
            {
                if (attempt >= Attempts)
                {
                    throw;
                }
            }
            Thread.Sleep(PauseMs);
        }
    }

    static void Fail(string message)
    {
        try
        {
            SetProcessDPIAware();
        }
        catch (Exception)
        {
        }
        Application.EnableVisualStyles();
        MessageBox.Show(message, Title, MessageBoxButtons.OK, MessageBoxIcon.Error);
    }

    // One argument quoted the way the Microsoft C runtime (and so Python) splits a command line.
    static string Quote(string arg)
    {
        if (arg.Length > 0 && arg.IndexOfAny(new char[] { ' ', '\t', '"' }) < 0)
        {
            return arg;
        }
        StringBuilder quoted = new StringBuilder("\"");
        int slashes = 0;
        foreach (char c in arg)
        {
            if (c == '\\')
            {
                slashes++;
                continue;
            }
            quoted.Append('\\', c == '"' ? slashes * 2 + 1 : slashes);
            slashes = 0;
            quoted.Append(c);
        }
        quoted.Append('\\', slashes * 2);
        return quoted.Append('"').ToString();
    }
}
