using System;
using System.Reflection;
using System.Threading;
using System.Windows.Forms;

[assembly: AssemblyTitle("星塵檔案")]
[assembly: AssemblyDescription("米哈遊系列本機抽卡記錄檔案館")]
[assembly: AssemblyCompany("StarDustArchive")]
[assembly: AssemblyProduct("星塵檔案")]
[assembly: AssemblyCopyright("Copyright (c) 2026")]
[assembly: AssemblyVersion("1.1.1.0")]
[assembly: AssemblyFileVersion("1.1.1.0")]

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
                if (!createdNew)
                {
                    activationEvent.Set();
                    return;
                }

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
    }
}
