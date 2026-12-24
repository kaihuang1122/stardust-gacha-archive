using System;
using System.ComponentModel;
using System.Diagnostics;
using System.IO;
using System.Reflection;
using System.Threading;
using System.Windows.Forms;

[assembly: AssemblyTitle("星塵檔案")]
[assembly: AssemblyDescription("米哈遊系列本機抽卡記錄檔案館")]
[assembly: AssemblyCompany("StarDustArchive")]
[assembly: AssemblyProduct("星塵檔案")]
[assembly: AssemblyCopyright("Copyright (c) 2026")]
[assembly: AssemblyVersion("1.2.0.0")]
[assembly: AssemblyFileVersion("1.2.0.0")]

namespace StarDustArchive.Desktop
{
    internal static class Program
    {
        private const string MutexName = @"Local\StarDustArchive.Desktop.SingleInstance";
        private const string ActivationEventName = @"Local\StarDustArchive.Desktop.Activate";

        [STAThread]
        private static void Main()
        {
            bool createdNew;
            using (Mutex instanceMutex = new Mutex(true, MutexName, out createdNew))
            using (EventWaitHandle activationEvent = new EventWaitHandle(
                false,
                EventResetMode.AutoReset,
                ActivationEventName))
            {
                if (!createdNew && !WaitForOtherCopy(instanceMutex, activationEvent)) return;

                Application.EnableVisualStyles();
                Application.SetCompatibleTextRenderingDefault(false);

                using (ManualResetEvent exitEvent = new ManualResetEvent(false))
                using (MainForm form = new MainForm())
                {
                    Thread activationThread = new Thread(delegate()
                    {
                        WaitHandle[] handles = new WaitHandle[] { activationEvent, exitEvent };
                        while (WaitHandle.WaitAny(handles) == 0)
                        {
                            if (!form.IsDisposed && form.IsHandleCreated)
                            {
                                try
                                {
                                    form.BeginInvoke(new Action(form.RestoreAndActivate));
                                }
                                catch (InvalidOperationException)
                                {
                                    return;
                                }
                            }
                        }
                    });
                    activationThread.IsBackground = true;
                    activationThread.Name = "StarDustArchive.Activation";
                    activationThread.Start();

                    try
                    {
                        Application.Run(form);
                    }
                    finally
                    {
                        exitEvent.Set();
                        activationThread.Join(1000);
                    }
                }

                instanceMutex.ReleaseMutex();
            }
        }

        private static bool WaitForOtherCopy(Mutex instanceMutex, EventWaitHandle activationEvent)
        {
            while (true)
            {
                // Only one copy can run. Without a message, starting a new version
                // while the old one is open would just bring the old one back.
                string other = DescribeOtherCopy();
                if (other == null)
                {
                    activationEvent.Set();
                }
                else if (MessageBox.Show(
                    other + Environment.NewLine + Environment.NewLine + "同一時間只能開啟一份。請先關閉那個視窗，再按「重試」。",
                    "星塵檔案 " + FormatVersion(Application.ProductVersion),
                    MessageBoxButtons.RetryCancel,
                    MessageBoxIcon.Information) != DialogResult.Retry)
                {
                    return false;
                }

                try
                {
                    // The other window may be closing right now; older versions need
                    // several seconds for that.
                    if (instanceMutex.WaitOne(other == null ? 3000 : 8000)) return true;
                }
                catch (AbandonedMutexException)
                {
                    return true;
                }
                if (other == null) return false;
            }
        }

        private static string DescribeOtherCopy()
        {
            string path = Application.ExecutablePath;
            foreach (Process process in Process.GetProcessesByName(Path.GetFileNameWithoutExtension(path)))
            {
                using (process)
                {
                    try
                    {
                        string other = process.MainModule.FileName;
                        if (string.Equals(other, path, StringComparison.OrdinalIgnoreCase)) continue;
                        return "另一份星塵檔案（" + FormatVersion(FileVersionInfo.GetVersionInfo(other).FileVersion) +
                            "）還開著：" + Environment.NewLine + Path.GetDirectoryName(other);
                    }
                    catch (Win32Exception) { }
                    catch (InvalidOperationException) { }
                }
            }
            return null;
        }

        private static string FormatVersion(string value)
        {
            Version version;
            return Version.TryParse(value, out version) && version.Build >= 0 ? "v" + version.ToString(3) : value;
        }
    }
}
