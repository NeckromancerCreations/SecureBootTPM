// Secure Boot and TPM Manager launcher
// Small native .NET Framework 4.x stub that carries the PowerShell GUI as an embedded resource.
// It elevates itself, writes the script to %LOCALAPPDATA%\SecureBootTPM, and starts it in a
// hidden Windows PowerShell 5.1 host so no console window appears.

using System;
using System.ComponentModel;
using System.Diagnostics;
using System.IO;
using System.Reflection;
using System.Security.Principal;
using System.Windows.Forms;

[assembly: AssemblyTitle("Secure Boot and TPM Manager")]
[assembly: AssemblyDescription("Shows and manages Secure Boot and TPM 2.0 state on Windows")]
[assembly: AssemblyCompany("NeckromancerCreations")]
[assembly: AssemblyProduct("Secure Boot and TPM Manager")]
[assembly: AssemblyCopyright("Copyright (c) 2026 NeckromancerCreations. MIT License.")]
[assembly: AssemblyVersion("1.0.0.0")]
[assembly: AssemblyFileVersion("1.0.0.0")]
[assembly: AssemblyInformationalVersion("1.0.0")]

namespace SecureBootTPM
{
    internal static class Launcher
    {
        private const string Title = "Secure Boot and TPM Manager";
        private const string ResourceName = "SecureBootTPM.ps1";

        [STAThread]
        private static int Main(string[] args)
        {
            try
            {
                if (!IsAdmin())
                {
                    return Relaunch(args);
                }

                string script = ExtractScript();
                string ps = FindPowerShell();

                ProcessStartInfo psi = new ProcessStartInfo(ps);
                psi.Arguments = "-NoProfile -NoLogo -STA -ExecutionPolicy Bypass -WindowStyle Hidden -File \"" + script + "\"";
                psi.UseShellExecute = false;
                psi.CreateNoWindow = true;
                psi.WorkingDirectory = Path.GetDirectoryName(script);
                Process.Start(psi);
                return 0;
            }
            catch (Exception ex)
            {
                MessageBox.Show("Could not start the app:" + Environment.NewLine + Environment.NewLine + ex.Message,
                    Title, MessageBoxButtons.OK, MessageBoxIcon.Error);
                return 1;
            }
        }

        private static bool IsAdmin()
        {
            using (WindowsIdentity id = WindowsIdentity.GetCurrent())
            {
                return new WindowsPrincipal(id).IsInRole(WindowsBuiltInRole.Administrator);
            }
        }

        private static int Relaunch(string[] args)
        {
            ProcessStartInfo psi = new ProcessStartInfo(Assembly.GetExecutingAssembly().Location);
            psi.Arguments = string.Join(" ", args);
            psi.UseShellExecute = true;
            psi.Verb = "runas";
            try
            {
                Process.Start(psi);
                return 0;
            }
            catch (Win32Exception ex)
            {
                // 1223 = the user pressed No on the UAC prompt
                if (ex.NativeErrorCode != 1223)
                {
                    MessageBox.Show("Administrator rights are required." + Environment.NewLine + ex.Message,
                        Title, MessageBoxButtons.OK, MessageBoxIcon.Warning);
                }
                return 1;
            }
        }

        private static string ExtractScript()
        {
            string dir = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "SecureBootTPM");
            Directory.CreateDirectory(dir);
            string path = Path.Combine(dir, "SecureBootTPM.ps1");

            byte[] data;
            using (Stream s = Assembly.GetExecutingAssembly().GetManifestResourceStream(ResourceName))
            {
                if (s == null) throw new InvalidOperationException("Embedded script is missing from the exe.");
                using (MemoryStream ms = new MemoryStream())
                {
                    s.CopyTo(ms);
                    data = ms.ToArray();
                }
            }

            bool same = File.Exists(path) && BytesEqual(File.ReadAllBytes(path), data);
            if (!same) File.WriteAllBytes(path, data);
            return path;
        }

        private static bool BytesEqual(byte[] a, byte[] b)
        {
            if (a.Length != b.Length) return false;
            for (int i = 0; i < a.Length; i++) if (a[i] != b[i]) return false;
            return true;
        }

        private static string FindPowerShell()
        {
            string win = Environment.GetFolderPath(Environment.SpecialFolder.Windows);
            // Sysnative only exists for 32 bit processes on 64 bit Windows and points at the real 64 bit System32.
            string[] candidates = new string[]
            {
                Path.Combine(win, @"Sysnative\WindowsPowerShell\v1.0\powershell.exe"),
                Path.Combine(win, @"System32\WindowsPowerShell\v1.0\powershell.exe")
            };
            foreach (string c in candidates)
            {
                if (File.Exists(c)) return c;
            }
            return "powershell.exe";
        }
    }
}
