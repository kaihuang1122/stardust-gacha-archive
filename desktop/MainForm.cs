using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.IO;
using System.Net.Http;
using System.Net.Sockets;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using System.Threading.Tasks;
using System.Windows.Forms;
using System.Web.Script.Serialization;
using Microsoft.Web.WebView2.Core;
using Microsoft.Web.WebView2.WinForms;

namespace StarDustArchive.Desktop
{
    internal sealed class MainForm : Form
    {
        private const string ServiceOrigin = "http://127.0.0.1:27183";
        private const string StatusUrl = ServiceOrigin + "/api/status";
        private const string ShutdownUrl = ServiceOrigin + "/api/shutdown";
        private const string ServiceVersion = "1.1.1";
        private const string WebView2DownloadUrl = "https://developer.microsoft.com/microsoft-edge/webview2/";

        private readonly string applicationRoot;
        private readonly string serviceScriptPath;
        private readonly string staticIndexPath;
        private readonly string logFolderPath;
        private readonly HttpClient httpClient;
        private readonly CancellationTokenSource lifetime;
        private readonly StringBuilder serviceOutput;
        private readonly object serviceOutputLock;

        private WebView2 webView;
        private Panel statusPanel;
        private Label statusTitle;
        private Label statusMessage;
        private Label statusDetails;
        private ProgressBar progressBar;
        private Button primaryButton;
        private Button diagnosticsButton;
        private Process serviceProcess;
        private ProcessJob processJob;
        private bool ownsService;
        private bool serviceAttached;
        private bool shutdownInProgress;
        private bool shutdownComplete;
        private bool missingWebViewRuntime;

        public MainForm()
        {
            applicationRoot = AppDomain.CurrentDomain.BaseDirectory.TrimEnd(
                Path.DirectorySeparatorChar,
                Path.AltDirectorySeparatorChar);
            serviceScriptPath = Path.Combine(applicationRoot, "local", "StarDustArchive.ps1");
            staticIndexPath = Path.Combine(applicationRoot, "release", "app", "index.html");
            logFolderPath = Path.Combine(applicationRoot, "local", "data", "logs");
            lifetime = new CancellationTokenSource();
            serviceOutput = new StringBuilder();
            serviceOutputLock = new object();
            HttpClientHandler httpHandler = new HttpClientHandler();
            httpHandler.UseProxy = false;
            httpClient = new HttpClient(httpHandler);
            // A first launch may need to validate and repair a sizeable legacy
            // archive before the service can answer its startup handshake.
            httpClient.Timeout = TimeSpan.FromSeconds(30);

            BuildWindow();
            Shown += MainFormShown;
            FormClosing += MainFormClosing;
        }

        public void RestoreAndActivate()
        {
            if (WindowState == FormWindowState.Minimized)
            {
                WindowState = FormWindowState.Normal;
            }
            Show();
            ShowWindow(Handle, 9);
            SetForegroundWindow(Handle);
            Activate();
        }

        private void BuildWindow()
        {
            Text = "星塵檔案";
            StartPosition = FormStartPosition.CenterScreen;
            MinimumSize = new Size(940, 640);
            ClientSize = new Size(1280, 820);
            BackColor = Color.FromArgb(244, 241, 232);
            try
            {
                Icon = Icon.ExtractAssociatedIcon(Application.ExecutablePath);
            }
            catch
            {
                // The compiled icon is optional during source-level tests.
            }

            CreateWebViewControl();

            statusPanel = new Panel();
            statusPanel.Dock = DockStyle.Fill;
            statusPanel.BackColor = Color.FromArgb(244, 241, 232);
            Controls.Add(statusPanel);
            statusPanel.BringToFront();

            TableLayoutPanel layout = new TableLayoutPanel();
            layout.Dock = DockStyle.Fill;
            layout.ColumnCount = 3;
            layout.RowCount = 3;
            layout.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 50));
            layout.ColumnStyles.Add(new ColumnStyle(SizeType.Absolute, 560));
            layout.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 50));
            layout.RowStyles.Add(new RowStyle(SizeType.Percent, 50));
            layout.RowStyles.Add(new RowStyle(SizeType.AutoSize));
            layout.RowStyles.Add(new RowStyle(SizeType.Percent, 50));
            statusPanel.Controls.Add(layout);

            Panel card = new Panel();
            card.Width = 560;
            card.Height = 370;
            card.BackColor = Color.White;
            card.Padding = new Padding(44, 38, 44, 34);
            layout.Controls.Add(card, 1, 1);

            Label mark = new Label();
            mark.AutoSize = false;
            mark.Width = 52;
            mark.Height = 52;
            mark.Location = new Point(44, 38);
            mark.Text = "✦";
            mark.TextAlign = ContentAlignment.MiddleCenter;
            mark.Font = new Font("Segoe UI Symbol", 20, FontStyle.Bold);
            mark.ForeColor = Color.FromArgb(232, 190, 82);
            mark.BackColor = Color.FromArgb(45, 109, 91);
            card.Controls.Add(mark);

            Label brand = new Label();
            brand.AutoSize = true;
            brand.Location = new Point(112, 41);
            brand.Text = "星塵檔案";
            brand.Font = new Font("Microsoft JhengHei UI", 20, FontStyle.Bold);
            brand.ForeColor = Color.FromArgb(36, 42, 38);
            card.Controls.Add(brand);

            Label subtitle = new Label();
            subtitle.AutoSize = true;
            subtitle.Location = new Point(115, 75);
            subtitle.Text = "本機抽卡檔案館";
            subtitle.Font = new Font("Microsoft JhengHei UI", 9, FontStyle.Regular);
            subtitle.ForeColor = Color.FromArgb(112, 118, 112);
            card.Controls.Add(subtitle);

            statusTitle = new Label();
            statusTitle.AutoSize = false;
            statusTitle.Location = new Point(44, 120);
            statusTitle.Size = new Size(470, 38);
            statusTitle.Font = new Font("Microsoft JhengHei UI", 15, FontStyle.Bold);
            statusTitle.ForeColor = Color.FromArgb(36, 42, 38);
            statusTitle.Text = "正在準備你的檔案館";
            card.Controls.Add(statusTitle);

            statusMessage = new Label();
            statusMessage.AutoSize = false;
            statusMessage.Location = new Point(44, 164);
            statusMessage.Size = new Size(470, 50);
            statusMessage.Font = new Font("Microsoft JhengHei UI", 10, FontStyle.Regular);
            statusMessage.ForeColor = Color.FromArgb(94, 100, 95);
            statusMessage.Text = "正在啟動本機服務並載入介面…";
            card.Controls.Add(statusMessage);

            progressBar = new ProgressBar();
            progressBar.Location = new Point(44, 224);
            progressBar.Size = new Size(470, 4);
            progressBar.Style = ProgressBarStyle.Marquee;
            progressBar.MarqueeAnimationSpeed = 24;
            card.Controls.Add(progressBar);

            statusDetails = new Label();
            statusDetails.AutoSize = false;
            statusDetails.Location = new Point(44, 241);
            statusDetails.Size = new Size(470, 35);
            statusDetails.Font = new Font("Microsoft JhengHei UI", 8, FontStyle.Regular);
            statusDetails.ForeColor = Color.FromArgb(130, 134, 130);
            card.Controls.Add(statusDetails);

            primaryButton = new Button();
            primaryButton.Location = new Point(44, 290);
            primaryButton.Size = new Size(150, 42);
            primaryButton.FlatStyle = FlatStyle.Flat;
            primaryButton.FlatAppearance.BorderSize = 0;
            primaryButton.BackColor = Color.FromArgb(45, 109, 91);
            primaryButton.ForeColor = Color.White;
            primaryButton.Font = new Font("Microsoft JhengHei UI", 9, FontStyle.Bold);
            primaryButton.Text = "重試";
            primaryButton.Visible = false;
            primaryButton.Click += PrimaryButtonClicked;
            card.Controls.Add(primaryButton);

            diagnosticsButton = new Button();
            diagnosticsButton.Location = new Point(206, 290);
            diagnosticsButton.Size = new Size(150, 42);
            diagnosticsButton.FlatStyle = FlatStyle.Flat;
            diagnosticsButton.FlatAppearance.BorderColor = Color.FromArgb(190, 192, 186);
            diagnosticsButton.BackColor = Color.White;
            diagnosticsButton.ForeColor = Color.FromArgb(54, 60, 55);
            diagnosticsButton.Font = new Font("Microsoft JhengHei UI", 9, FontStyle.Bold);
            diagnosticsButton.Text = "開啟診斷資料夾";
            diagnosticsButton.Visible = false;
            diagnosticsButton.Click += DiagnosticsButtonClicked;
            card.Controls.Add(diagnosticsButton);
        }

        private void CreateWebViewControl()
        {
            webView = new WebView2();
            webView.Dock = DockStyle.Fill;
            webView.Visible = false;
            webView.DefaultBackgroundColor = Color.FromArgb(244, 241, 232);
            Controls.Add(webView);
            webView.SendToBack();
        }

        private void ResetWebViewControl()
        {
            if (webView != null)
            {
                Controls.Remove(webView);
                webView.Dispose();
            }
            CreateWebViewControl();
            if (statusPanel != null) statusPanel.BringToFront();
        }

        private async void MainFormShown(object sender, EventArgs e)
        {
            await StartApplicationAsync();
        }

        private async Task StartApplicationAsync()
        {
            missingWebViewRuntime = false;
            primaryButton.Visible = false;
            diagnosticsButton.Visible = false;
            progressBar.Visible = true;
            statusPanel.Visible = true;
            statusPanel.BringToFront();
            webView.Visible = false;
            SetStatus("正在準備你的檔案館", "正在啟動本機服務並載入介面…", "");

            try
            {
                ValidatePayload();
                serviceAttached = await IsCompatibleServiceAsync();
                if (!serviceAttached)
                {
                    if (await IsServicePortOccupiedAsync())
                    {
                        throw new InvalidOperationException(
                            "本機連接埠 27183 正被其他程式使用，星塵檔案無法安全啟動。請關閉占用程式後重試。");
                    }
                    StartOwnedService();
                    await WaitForServiceAsync(lifetime.Token);
                    serviceAttached = true;
                }

                await InitializeWebViewAsync();
                webView.Visible = true;
                webView.BringToFront();
                statusPanel.Visible = false;
                webView.Source = new Uri(ServiceOrigin + "/?desktop=1");
            }
            catch (WebViewRuntimeMissingException exception)
            {
                missingWebViewRuntime = true;
                ShowFailure(
                    "需要 Microsoft WebView2",
                    "這台電腦尚未安裝顯示應用程式介面所需的 WebView2 執行環境。",
                    exception.Message,
                    "取得 WebView2");
            }
            catch (Exception exception)
            {
                ShowFailure(
                    "無法開啟星塵檔案",
                    exception.Message,
                    GetSafeServiceDetails(),
                    "重試");
            }
        }

        private void ValidatePayload()
        {
            if (!File.Exists(serviceScriptPath))
            {
                throw new FileNotFoundException("找不到本機服務檔案；請重新解壓縮完整發行包。", serviceScriptPath);
            }
            if (!File.Exists(staticIndexPath))
            {
                throw new FileNotFoundException("找不到應用程式介面；請重新解壓縮完整發行包。", staticIndexPath);
            }
        }

        private async Task<bool> IsCompatibleServiceAsync()
        {
            try
            {
                using (HttpResponseMessage response = await httpClient.GetAsync(StatusUrl))
                {
                    if (!response.IsSuccessStatusCode) return false;
                    string json = await response.Content.ReadAsStringAsync();
                    JavaScriptSerializer serializer = new JavaScriptSerializer();
                    ServiceStatus status = serializer.Deserialize<ServiceStatus>(json);
                    return status != null
                        && status.ok
                        && status.staticReady
                        && string.Equals(status.service, "StarDustArchive", StringComparison.Ordinal)
                        && string.Equals(status.serviceVersion, ServiceVersion, StringComparison.Ordinal)
                        && string.Equals(status.bind, "127.0.0.1:27183", StringComparison.Ordinal);
                }
            }
            catch
            {
                return false;
            }
        }

        private static async Task<bool> IsServicePortOccupiedAsync()
        {
            using (TcpClient client = new TcpClient())
            {
                try
                {
                    Task connect = client.ConnectAsync("127.0.0.1", 27183);
                    Task finished = await Task.WhenAny(connect, Task.Delay(350));
                    return finished == connect && client.Connected;
                }
                catch
                {
                    return false;
                }
            }
        }

        private void StartOwnedService()
        {
            string systemFolder = Environment.GetFolderPath(Environment.SpecialFolder.System);
            string powerShell = Path.Combine(systemFolder, "WindowsPowerShell", "v1.0", "powershell.exe");
            if (!File.Exists(powerShell)) powerShell = "powershell.exe";

            ProcessStartInfo start = new ProcessStartInfo();
            start.FileName = powerShell;
            start.Arguments = "-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "
                + QuoteArgument(serviceScriptPath)
                + " -NoBrowser";
            start.WorkingDirectory = applicationRoot;
            start.UseShellExecute = false;
            start.CreateNoWindow = true;
            start.WindowStyle = ProcessWindowStyle.Hidden;
            start.RedirectStandardOutput = true;
            start.RedirectStandardError = true;

            serviceProcess = new Process();
            serviceProcess.StartInfo = start;
            serviceProcess.EnableRaisingEvents = true;
            serviceProcess.OutputDataReceived += ServiceOutputReceived;
            serviceProcess.ErrorDataReceived += ServiceOutputReceived;
            serviceProcess.Exited += ServiceProcessExited;
            if (!serviceProcess.Start())
            {
                throw new InvalidOperationException("本機服務程序未能啟動。");
            }
            ownsService = true;
            serviceProcess.BeginOutputReadLine();
            serviceProcess.BeginErrorReadLine();

            try
            {
                processJob = new ProcessJob();
                processJob.AssignProcess(serviceProcess);
            }
            catch (Exception exception)
            {
                AppendServiceOutput("程序保護未啟用：" + exception.GetType().Name);
                if (processJob != null)
                {
                    processJob.Dispose();
                    processJob = null;
                }
            }
        }

        private async Task WaitForServiceAsync(CancellationToken token)
        {
            // The first v1.1.1 launch can repair a large legacy Genshin archive
            // and write a safety backup before the listener starts.
            DateTime deadline = DateTime.UtcNow.AddSeconds(60);
            while (DateTime.UtcNow < deadline)
            {
                token.ThrowIfCancellationRequested();
                if (serviceProcess != null && serviceProcess.HasExited)
                {
                    throw new InvalidOperationException(
                        "本機服務啟動後立即停止。請按「開啟診斷資料夾」查看原因。");
                }
                if (await IsCompatibleServiceAsync()) return;
                await Task.Delay(220, token);
            }
            throw new TimeoutException("本機服務啟動逾時。請確認防火牆或安全軟體沒有封鎖 127.0.0.1。");
        }

        private async Task InitializeWebViewAsync()
        {
            if (webView.CoreWebView2 != null) return;

            try
            {
                string runtimeVersion = CoreWebView2Environment.GetAvailableBrowserVersionString();
                if (string.IsNullOrWhiteSpace(runtimeVersion))
                {
                    throw new WebViewRuntimeMissingException("找不到 WebView2 Evergreen Runtime。");
                }
            }
            catch (WebViewRuntimeMissingException)
            {
                throw;
            }
            catch (Exception exception)
            {
                throw new WebViewRuntimeMissingException(exception.Message);
            }

            string userDataFolder = Path.Combine(
                Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
                "StarDustArchive",
                "WebView2");
            Directory.CreateDirectory(userDataFolder);
            CoreWebView2Environment environment = await CoreWebView2Environment.CreateAsync(
                null,
                userDataFolder,
                null);
            await webView.EnsureCoreWebView2Async(environment);

            webView.CoreWebView2.Settings.AreDevToolsEnabled = false;
            webView.CoreWebView2.Settings.AreDefaultContextMenusEnabled = false;
            webView.CoreWebView2.Settings.IsStatusBarEnabled = false;
            webView.CoreWebView2.Settings.IsZoomControlEnabled = true;
            webView.CoreWebView2.NavigationStarting += WebViewNavigationStarting;
            webView.CoreWebView2.NewWindowRequested += WebViewNewWindowRequested;
            webView.CoreWebView2.WebMessageReceived += WebViewMessageReceived;
            webView.CoreWebView2.PermissionRequested += WebViewPermissionRequested;
            webView.CoreWebView2.ProcessFailed += WebViewProcessFailed;
        }

        private void WebViewNavigationStarting(object sender, CoreWebView2NavigationStartingEventArgs e)
        {
            if (IsAllowedLocalUri(e.Uri)) return;
            e.Cancel = true;
            OpenExternalUri(e.Uri);
        }

        private void WebViewNewWindowRequested(object sender, CoreWebView2NewWindowRequestedEventArgs e)
        {
            e.Handled = true;
            if (IsAllowedLocalUri(e.Uri))
            {
                webView.CoreWebView2.Navigate(e.Uri);
                return;
            }
            OpenExternalUri(e.Uri);
        }

        private void WebViewMessageReceived(object sender, CoreWebView2WebMessageReceivedEventArgs e)
        {
            if (!IsAllowedLocalUri(e.Source)) return;

            try
            {
                JavaScriptSerializer serializer = new JavaScriptSerializer();
                Dictionary<string, object> message =
                    serializer.DeserializeObject(e.WebMessageAsJson ?? string.Empty)
                    as Dictionary<string, object>;
                object messageType;
                if (message != null
                    && message.Count == 1
                    && message.TryGetValue("type", out messageType)
                    && string.Equals(
                        Convert.ToString(messageType),
                        "close-app",
                        StringComparison.Ordinal))
                {
                    BeginInvoke(new Action(Close));
                }
            }
            catch (ArgumentException)
            {
                // Ignore malformed messages from the embedded page.
            }
        }

        private static void WebViewPermissionRequested(object sender, CoreWebView2PermissionRequestedEventArgs e)
        {
            e.State = CoreWebView2PermissionState.Deny;
        }

        private void WebViewProcessFailed(object sender, CoreWebView2ProcessFailedEventArgs e)
        {
            if (shutdownInProgress || shutdownComplete) return;
            if (e.ProcessFailedKind == CoreWebView2ProcessFailedKind.RenderProcessExited)
            {
                BeginInvoke(new Action(delegate()
                {
                    try
                    {
                        if (webView.CoreWebView2 != null) webView.CoreWebView2.Reload();
                    }
                    catch
                    {
                        ResetWebViewControl();
                        ShowFailure(
                            "介面程序已停止",
                            "WebView2 顯示程序意外停止，請按「重試」重新載入。",
                            e.ProcessFailedKind.ToString(),
                            "重試");
                    }
                }));
                return;
            }
            if (e.ProcessFailedKind != CoreWebView2ProcessFailedKind.BrowserProcessExited)
            {
                AppendServiceOutput("WebView2 程序狀態：" + e.ProcessFailedKind);
                return;
            }
            BeginInvoke(new Action(delegate()
            {
                ResetWebViewControl();
                ShowFailure(
                    "介面程序已停止",
                    "WebView2 瀏覽器程序意外停止，請按「重試」重新載入。",
                    e.ProcessFailedKind.ToString(),
                    "重試");
            }));
        }

        private static bool IsAllowedLocalUri(string value)
        {
            if (string.Equals(value, "about:blank", StringComparison.OrdinalIgnoreCase)) return true;
            Uri uri;
            if (!Uri.TryCreate(value, UriKind.Absolute, out uri)) return false;
            return string.Equals(uri.Scheme, Uri.UriSchemeHttp, StringComparison.OrdinalIgnoreCase)
                && string.Equals(uri.Host, "127.0.0.1", StringComparison.OrdinalIgnoreCase)
                && uri.Port == 27183;
        }

        private static void OpenExternalUri(string value)
        {
            Uri uri;
            if (!Uri.TryCreate(value, UriKind.Absolute, out uri)) return;
            if (!string.Equals(uri.Scheme, Uri.UriSchemeHttp, StringComparison.OrdinalIgnoreCase)
                && !string.Equals(uri.Scheme, Uri.UriSchemeHttps, StringComparison.OrdinalIgnoreCase))
            {
                return;
            }
            try
            {
                ProcessStartInfo external = new ProcessStartInfo();
                external.FileName = uri.AbsoluteUri;
                external.UseShellExecute = true;
                Process.Start(external);
            }
            catch
            {
                // External documentation links are optional.
            }
        }

        private void ServiceOutputReceived(object sender, DataReceivedEventArgs e)
        {
            if (!string.IsNullOrWhiteSpace(e.Data)) AppendServiceOutput(e.Data);
        }

        private void AppendServiceOutput(string line)
        {
            lock (serviceOutputLock)
            {
                serviceOutput.AppendLine(line);
                if (serviceOutput.Length > 6000)
                {
                    serviceOutput.Remove(0, serviceOutput.Length - 6000);
                }
            }
        }

        private string GetSafeServiceDetails()
        {
            lock (serviceOutputLock)
            {
                string output = serviceOutput.ToString().Trim();
                if (output.Length == 0) return "診斷記錄：" + logFolderPath;
                string[] lines = output.Split(new string[] { "\r\n", "\n" }, StringSplitOptions.RemoveEmptyEntries);
                string last = lines.Length == 0 ? output : lines[lines.Length - 1];
                if (last.Length > 180) last = last.Substring(0, 180) + "…";
                return last + Environment.NewLine + "診斷記錄：" + logFolderPath;
            }
        }

        private void ServiceProcessExited(object sender, EventArgs e)
        {
            if (shutdownInProgress || shutdownComplete || IsDisposed) return;
            try
            {
                BeginInvoke(new Action(delegate()
                {
                    if (shutdownInProgress || shutdownComplete) return;
                    ShowFailure(
                        "本機服務已停止",
                        "介面與資料仍在電腦上，但本機服務意外結束。",
                        GetSafeServiceDetails(),
                        "重試");
                }));
            }
            catch (InvalidOperationException)
            {
                // The window is already closing.
            }
        }

        private async void PrimaryButtonClicked(object sender, EventArgs e)
        {
            if (missingWebViewRuntime)
            {
                OpenExternalUri(WebView2DownloadUrl);
                return;
            }

            primaryButton.Enabled = false;
            await StopServiceAsync();
            primaryButton.Enabled = true;
            await StartApplicationAsync();
        }

        private void DiagnosticsButtonClicked(object sender, EventArgs e)
        {
            try
            {
                Directory.CreateDirectory(logFolderPath);
                ProcessStartInfo explorer = new ProcessStartInfo();
                explorer.FileName = logFolderPath;
                explorer.UseShellExecute = true;
                Process.Start(explorer);
            }
            catch
            {
                MessageBox.Show(
                    this,
                    "診斷資料夾位於：" + Environment.NewLine + logFolderPath,
                    "星塵檔案",
                    MessageBoxButtons.OK,
                    MessageBoxIcon.Information);
            }
        }

        private void ShowFailure(string title, string message, string details, string primaryText)
        {
            webView.Visible = false;
            statusPanel.Visible = true;
            statusPanel.BringToFront();
            progressBar.Visible = false;
            statusTitle.Text = title;
            statusMessage.Text = message;
            statusDetails.Text = details ?? string.Empty;
            primaryButton.Text = primaryText;
            primaryButton.Visible = true;
            diagnosticsButton.Visible = !missingWebViewRuntime;
        }

        private void SetStatus(string title, string message, string details)
        {
            statusTitle.Text = title;
            statusMessage.Text = message;
            statusDetails.Text = details;
        }

        private async void MainFormClosing(object sender, FormClosingEventArgs e)
        {
            if (shutdownComplete) return;
            e.Cancel = true;
            if (shutdownInProgress) return;
            shutdownInProgress = true;
            lifetime.Cancel();
            webView.Visible = false;
            statusPanel.Visible = true;
            statusPanel.BringToFront();
            progressBar.Visible = true;
            primaryButton.Visible = false;
            diagnosticsButton.Visible = false;
            SetStatus("正在關閉星塵檔案", "正在安全停止本機服務…", "");

            await StopServiceAsync();
            shutdownComplete = true;
            Close();
        }

        private async Task StopServiceAsync()
        {
            Process ownedProcess = ownsService ? serviceProcess : null;
            if (serviceAttached)
            {
                using (HttpRequestMessage request = new HttpRequestMessage(HttpMethod.Post, ShutdownUrl))
                {
                    request.Headers.TryAddWithoutValidation("Origin", ServiceOrigin);
                    try
                    {
                        using (HttpResponseMessage response = await httpClient.SendAsync(request))
                        {
                            // Receiving the response is enough; the listener exits on its next loop check.
                        }
                    }
                    catch
                    {
                        // The process can close the connection while stopping.
                    }
                }
            }

            serviceAttached = false;
            if (ownedProcess == null)
            {
                ownsService = false;
                DisposeOwnedProcessHandles();
                return;
            }

            try
            {
                if (!ownedProcess.HasExited)
                {
                    bool exited = await Task.Run(delegate() { return ownedProcess.WaitForExit(3500); });
                    if (!exited && !ownedProcess.HasExited)
                    {
                        ownedProcess.Kill();
                        ownedProcess.WaitForExit(1500);
                    }
                }
            }
            catch
            {
                if (!ownedProcess.HasExited)
                {
                    try { ownedProcess.Kill(); } catch { }
                }
            }
            finally
            {
                ownsService = false;
                DisposeOwnedProcessHandles();
            }
        }

        private void DisposeOwnedProcessHandles()
        {
            if (serviceProcess != null)
            {
                serviceProcess.OutputDataReceived -= ServiceOutputReceived;
                serviceProcess.ErrorDataReceived -= ServiceOutputReceived;
                serviceProcess.Exited -= ServiceProcessExited;
                serviceProcess.Dispose();
                serviceProcess = null;
            }
            if (processJob != null)
            {
                processJob.Dispose();
                processJob = null;
            }
        }

        protected override void Dispose(bool disposing)
        {
            if (disposing)
            {
                lifetime.Dispose();
                httpClient.Dispose();
                if (webView != null) webView.Dispose();
                DisposeOwnedProcessHandles();
            }
            base.Dispose(disposing);
        }

        private static string QuoteArgument(string value)
        {
            return "\"" + value.Replace("\"", "\\\"") + "\"";
        }

        [DllImport("user32.dll")]
        private static extern bool SetForegroundWindow(IntPtr windowHandle);

        [DllImport("user32.dll")]
        private static extern bool ShowWindow(IntPtr windowHandle, int command);

        private sealed class ServiceStatus
        {
            public ServiceStatus() { }

            public bool ok { get; set; }
            public string service { get; set; }
            public string serviceVersion { get; set; }
            public string bind { get; set; }
            public bool staticReady { get; set; }
        }

        private sealed class WebViewRuntimeMissingException : Exception
        {
            public WebViewRuntimeMissingException(string message) : base(message) { }
        }
    }
}
