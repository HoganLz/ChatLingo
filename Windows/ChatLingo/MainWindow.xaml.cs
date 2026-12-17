using System.Diagnostics;
using System.IO;
using System.Text;
using System.Text.Json;
using System.Security.Cryptography;
using System.Net.Http;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Automation;
using System.Windows.Interop;
using System.Windows.Threading;

namespace ChatLingo;

public partial class MainWindow : Window
{
    private const int DraftHotkeyId = 0x434C;
    private const int WmHotkey = 0x0312;
    private const uint ModAlt = 0x0001;
    private const uint ModControl = 0x0002;
    private const uint ModNoRepeat = 0x4000;
    private readonly record struct LanguageOption(string Code, string Label)
    {
        public override string ToString() => Label;
    }
    private sealed record TranslationContextItem(string SenderLabel, string Direction, string Text);

    private readonly AppSettingsStore settings = AppSettingsStore.Load();
    private readonly WhatsAppAutomation whatsApp = new();
    private readonly DispatcherTimer monitorTimer = new() { Interval = TimeSpan.FromMilliseconds(1200) };
    private readonly HashSet<string> translatedMessages = [];
    private readonly List<TranslationOverlayWindow> translationOverlays = [];
    private readonly Dictionary<string, string> translationCache = new(StringComparer.Ordinal);
    private bool polling;
    private bool messageBaselineInitialized;
    private string? activeWhatsAppTitle;
    private string activeProvider = "";
    private HwndSource? windowSource;
    private static readonly HttpClient updateClient = new();

    public MainWindow()
    {
        InitializeComponent();
        VersionStatus.Text = $"版本 v{System.Reflection.Assembly.GetExecutingAssembly().GetName().Version?.ToString(3) ?? "1.0.1"}";
        LanguageOption[] languages = [new("en", "英语"), new("zh-CN", "简体中文"), new("ja", "日语"), new("ko", "韩语"), new("si", "僧伽罗语"), new("ta", "泰米尔语")];
        SourceLanguage.ItemsSource = new[] { new LanguageOption("", "自动识别") }.Concat(languages).ToArray();
        TargetLanguage.ItemsSource = languages;
        IncomingTargetLanguage.ItemsSource = languages;
        OutgoingTargetLanguage.ItemsSource = languages;
        SourceLanguage.SelectedValuePath = nameof(LanguageOption.Code);
        TargetLanguage.SelectedValuePath = nameof(LanguageOption.Code);
        IncomingTargetLanguage.SelectedValuePath = nameof(LanguageOption.Code);
        OutgoingTargetLanguage.SelectedValuePath = nameof(LanguageOption.Code);
        Provider.SelectedValuePath = "Tag";
        BackupProvider.SelectedValuePath = "Tag";
        SourceLanguage.SelectedValue = settings.SourceLanguage;
        TargetLanguage.SelectedValue = settings.TargetLanguage;
        IncomingTargetLanguage.SelectedValue = settings.IncomingTargetLanguage;
        OutgoingTargetLanguage.SelectedValue = settings.OutgoingTargetLanguage;
        Provider.SelectedValue = settings.Provider;
        BackupProvider.SelectedValue = settings.BackupProvider;
        if (Provider.SelectedItem == null) Provider.SelectedIndex = 0;
        activeProvider = (Provider.SelectedItem as ComboBoxItem)?.Tag as string ?? "argos";
        LoadProviderSettings(activeProvider);
        if (SourceLanguage.SelectedItem == null) SourceLanguage.SelectedIndex = 0;
        if (TargetLanguage.SelectedItem == null) TargetLanguage.SelectedIndex = 1;
        if (IncomingTargetLanguage.SelectedItem == null) IncomingTargetLanguage.SelectedIndex = 1;
        if (OutgoingTargetLanguage.SelectedItem == null) OutgoingTargetLanguage.SelectedIndex = 0;
        AutoTranslateIncoming.IsChecked = settings.AutoTranslateIncoming;
        OfflineMode.IsChecked = settings.OfflineMode;
        ArgosFallback.IsChecked = settings.ArgosFallbackEnabled;
        AutoSwitchProvider.IsChecked = settings.AutoSwitchProviderEnabled;
        AutoSelectFastest.IsChecked = settings.AutoSelectFastestEnabled;
        TranslationCache.IsChecked = settings.TranslationCacheEnabled;
        SaveHistory.IsChecked = settings.SaveHistoryEnabled;
        TranslationStyle.SelectedValuePath = "Tag";
        TranslationStyle.SelectedValue = settings.TranslationStyle;
        Glossary.Text = string.Join(Environment.NewLine, settings.CustomGlossary.Select(item => $"{item.Key}={item.Value}"));
        ContextCount.Value = Math.Clamp(settings.ContextMessageCount, 0, 5);
        RequestTimeout.Value = Math.Clamp(settings.RequestTimeoutSeconds, 1, 12);
        UpdatePreferenceLabels();
        if (string.IsNullOrEmpty(BaseUrl.Text) && string.IsNullOrEmpty(Model.Text)) SetProviderDefaults();
        SaveSettingsOnChange();
        monitorTimer.Tick += MonitorWhatsApp;
    }

    private void WindowLoaded(object sender, RoutedEventArgs e)
    {
        monitorTimer.Start();
        windowSource = (HwndSource?)PresentationSource.FromVisual(this);
        windowSource?.AddHook(WindowMessage);
        if (!RegisterHotKey(new System.Windows.Interop.WindowInteropHelper(this).Handle,
                DraftHotkeyId, ModAlt | ModControl | ModNoRepeat, 0x54))
            WhatsAppStatus.Text = "快捷键 Ctrl+Alt+T 被其他程序占用；仍可点击“翻译当前草稿”。";
    }

    private void WindowClosed(object? sender, EventArgs e)
    {
        monitorTimer.Stop();
        IntPtr handle = new System.Windows.Interop.WindowInteropHelper(this).Handle;
        UnregisterHotKey(handle, DraftHotkeyId);
        windowSource?.RemoveHook(WindowMessage);
        CloseTranslationOverlays();
    }

    private void CloseTranslationOverlays()
    {
        foreach (Window overlay in translationOverlays.ToArray()) overlay.Close();
        translationOverlays.Clear();
    }

    private static string MessageKey(VisibleWhatsAppMessage message) =>
        $"{message.Text.Trim()}|{Math.Round(message.Bounds.Left / 8)}|{Math.Round(message.Bounds.Top / 8)}";

    private IntPtr WindowMessage(IntPtr hwnd, int message, IntPtr wParam, IntPtr lParam, ref bool handled)
    {
        if (message == WmHotkey && wParam.ToInt32() == DraftHotkeyId)
        {
            handled = true;
            TranslateDraftClicked(this, new RoutedEventArgs());
        }
        return IntPtr.Zero;
    }

    private async void MonitorWhatsApp(object? sender, EventArgs e)
    {
        if (polling) return;
        polling = true;
        try
        {
            WhatsAppSnapshot snapshot = await Task.Run(whatsApp.Capture);
            WhatsAppStatus.Text = snapshot.Status;
            if (!snapshot.IsRunning)
            {
                CloseTranslationOverlays();
                activeWhatsAppTitle = null;
                return;
            }
            if (!string.Equals(activeWhatsAppTitle, snapshot.WindowTitle, StringComparison.Ordinal))
            {
                CloseTranslationOverlays();
                activeWhatsAppTitle = snapshot.WindowTitle;
                messageBaselineInitialized = false;
            }
            if (!messageBaselineInitialized)
            {
                foreach (VisibleWhatsAppMessage message in snapshot.Messages)
                    translatedMessages.Add(MessageKey(message));
                messageBaselineInitialized = true;
                return;
            }
            if (!snapshot.DirectionReliable || AutoTranslateIncoming.IsChecked != true) return;
            foreach (VisibleWhatsAppMessage message in snapshot.Messages.Where(item => item.IsIncoming))
            {
                string messageText = message.Text.Trim();
                if (messageText.Length < 2) continue;
                string key = MessageKey(message);
                if (!translatedMessages.Add(key)) continue;
                try
                {
                    string translated = await TranslateTextAsync(messageText,
                        SourceLanguage.SelectedItem is LanguageOption source ? source.Code : "en",
                        IncomingTargetLanguage.SelectedItem is LanguageOption target ? target.Code : "zh-CN",
                        snapshot.Messages.Where(item => item.Bounds.Top < message.Bounds.Top).TakeLast((int)ContextCount.Value)
                            .Select(item => new TranslationContextItem(item.IsIncoming ? "Other" : "Me", item.IsIncoming ? "incoming" : "outgoing", item.Text)).ToArray(), "incoming");
                    TranslationOverlayWindow overlay = new(translated, message.Bounds,
                        snapshot.Messages.Select(item => item.Bounds).ToArray(), "自动翻译");
                    overlay.Show();
                    translationOverlays.Add(overlay);
                    if (translationOverlays.Count > 30)
                    {
                        translationOverlays[0].Close();
                        translationOverlays.RemoveAt(0);
                    }
                }
                catch (Exception ex) when (ex is IOException or InvalidOperationException or JsonException or System.ComponentModel.Win32Exception)
                {
                    WhatsAppStatus.Text = $"自动翻译失败：{ex.Message}";
                }
            }
        }
        catch (Exception ex) when (ex is ElementNotAvailableException or InvalidOperationException)
        {
            WhatsAppStatus.Text = "WhatsApp 界面暂时不可读，自动翻译已暂停。";
        }
        finally { polling = false; }
    }

    private async void TranslateDraftClicked(object sender, RoutedEventArgs e)
    {
        WhatsAppSnapshot snapshot = await Task.Run(whatsApp.Capture);
        string draft = snapshot.ComposerText?.Trim() ?? "";
        bool useClipboard = string.IsNullOrWhiteSpace(draft);
        if (useClipboard && Clipboard.ContainsText()) draft = Clipboard.GetText().Trim();
        if (string.IsNullOrWhiteSpace(draft))
        {
            WhatsAppStatus.Text = "没有读取到 WhatsApp 草稿或剪贴板文本。";
            return;
        }
        try
        {
            string translated = await TranslateTextAsync(draft,
                SourceLanguage.SelectedItem is LanguageOption sourceLanguage ? sourceLanguage.Code : "en",
                OutgoingTargetLanguage.SelectedItem is LanguageOption targetLanguage ? targetLanguage.Code : "en",
                snapshot.Messages.TakeLast((int)ContextCount.Value)
                    .Select(item => new TranslationContextItem(item.IsIncoming ? "Other" : "Me", item.IsIncoming ? "incoming" : "outgoing", item.Text)).ToArray(), "outgoing");
            MessageBoxResult choice = MessageBox.Show(
                $"原文：\n{draft}\n\n译文：\n{translated}\n\n确认后只会写入{(useClipboard ? "剪贴板" : "WhatsApp 输入框")}，不会发送消息。",
                "确认草稿译文", MessageBoxButton.YesNo, MessageBoxImage.Question);
            if (choice == MessageBoxResult.Yes)
                WhatsAppStatus.Text = useClipboard
                    ? CopyDraftTranslation(translated)
                    : whatsApp.ReplaceComposer(translated)
                        ? "已将译文写回输入框；消息尚未发送。"
                        : "无法安全写回输入框，原草稿保持不变。";
        }
        catch (Exception ex) when (ex is IOException or InvalidOperationException or JsonException or System.ComponentModel.Win32Exception)
        {
            WhatsAppStatus.Text = $"草稿翻译失败：{ex.Message}";
        }
    }

    private static string CopyDraftTranslation(string translated)
    {
        Clipboard.SetText(translated);
        return "已将译文复制到剪贴板；消息尚未发送。";
    }

    private void ShowHistoryClicked(object sender, RoutedEventArgs e)
    {
        List<AppSettingsStore.TranslationHistoryItem> history = settings.ReadHistory();
        if (history.Count == 0)
        {
            WhatsAppStatus.Text = "本地没有已保存的翻译历史。";
            return;
        }
        string content = string.Join("\n\n", history.AsEnumerable().Reverse().Take(12).Select(item =>
            $"[{item.TranslatedAt.ToLocalTime():yyyy-MM-dd HH:mm}] {item.SourceLanguage} → {item.TargetLanguage}\n原文：{LimitHistoryText(item.SourceText)}\n译文：{LimitHistoryText(item.TranslatedText)}"));
        MessageBox.Show(content, "最近的翻译历史", MessageBoxButton.OK, MessageBoxImage.Information);
    }

    private void ClearHistoryClicked(object sender, RoutedEventArgs e)
    {
        if (MessageBox.Show("确定要永久删除本机保存的翻译历史吗？", "清空翻译历史",
                MessageBoxButton.YesNo, MessageBoxImage.Warning) != MessageBoxResult.Yes) return;
        try
        {
            settings.ClearHistory();
            WhatsAppStatus.Text = "本地翻译历史已清空。";
        }
        catch (IOException ex) { WhatsAppStatus.Text = $"清空历史失败：{ex.Message}"; }
    }

    private static string LimitHistoryText(string text) => text.Length <= 300 ? text : text[..300] + "…";

    private void SaveTranslationHistory(string source, string translated, string sourceLanguage, string targetLanguage)
    {
        if (SaveHistory.IsChecked != true) return;
        try
        {
            List<AppSettingsStore.TranslationHistoryItem> history = settings.ReadHistory();
            history.Add(new(DateTime.UtcNow, sourceLanguage, targetLanguage, source, translated));
            if (history.Count > 1000) history.RemoveRange(0, history.Count - 1000);
            settings.WriteHistory(history);
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or CryptographicException)
        {
            WhatsAppStatus.Text = $"翻译历史保存失败：{ex.Message}";
        }
    }

    private async void CheckUpdatesClicked(object sender, RoutedEventArgs e)
    {
        if (OfflineMode.IsChecked == true)
        {
            VersionStatus.Text = "纯离线模式下不检查在线更新。";
            return;
        }
        try
        {
            using var request = new HttpRequestMessage(HttpMethod.Get,
                "https://api.github.com/repos/HoganLz/ChatLingo/releases?per_page=10");
            request.Headers.UserAgent.ParseAdd("ChatLingo-Windows/1.0.1");
            using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(8));
            using HttpResponseMessage response = await updateClient.SendAsync(request, timeout.Token);
            response.EnsureSuccessStatusCode();
            using JsonDocument releases = JsonDocument.Parse(await response.Content.ReadAsStringAsync(timeout.Token));
            Version current = System.Reflection.Assembly.GetExecutingAssembly().GetName().Version ?? new Version(1, 0, 1);
            var latest = releases.RootElement.EnumerateArray()
                .Select(item => (Tag: item.GetProperty("tag_name").GetString() ?? "", Url: item.GetProperty("html_url").GetString() ?? ""))
                .Select(item => (item.Tag, item.Url, Parsed: Version.TryParse(item.Tag.TrimStart('v'), out Version? version) ? version : null))
                .Where(item => item.Parsed != null)
                .OrderByDescending(item => item.Parsed)
                .FirstOrDefault();
            if (latest.Parsed == null || latest.Parsed.CompareTo(current) <= 0)
            {
                VersionStatus.Text = "当前已是最新版本。";
                return;
            }
            VersionStatus.Text = $"发现新版本 {latest.Tag}。";
            if (MessageBox.Show($"发现 ChatLingo {latest.Tag}。现在打开发布页查看安装包吗？", "发现更新",
                    MessageBoxButton.YesNo, MessageBoxImage.Information) == MessageBoxResult.Yes)
                Process.Start(new ProcessStartInfo(latest.Url) { UseShellExecute = true });
        }
        catch (Exception ex) when (ex is HttpRequestException or JsonException or TaskCanceledException or InvalidOperationException)
        {
            VersionStatus.Text = $"检查更新失败：{ex.Message}";
        }
    }

    private async void TestProviderClicked(object sender, RoutedEventArgs e)
    {
        string provider = (Provider.SelectedItem as ComboBoxItem)?.Tag as string ?? "argos";
        if (provider != "argos" && OfflineMode.IsChecked == true)
        {
            ProviderStatus.Text = "纯离线模式会阻止在线引擎测试。";
            return;
        }
        if (provider != "argos" && MessageBox.Show("连接测试会向当前在线引擎发送一条简短测试文本，服务商可能按其规则计费。继续吗？",
                "测试翻译引擎", MessageBoxButton.YesNo, MessageBoxImage.Information) != MessageBoxResult.Yes) return;
        TestProviderButton.IsEnabled = false;
        ProviderStatus.Text = "正在测试…";
        try
        {
            await TranslateTextAsync("Hello, ChatLingo", "en", "zh-CN", providerOverride: provider);
            double latency = settings.ProviderEwmaLatencyMs.GetValueOrDefault(provider);
            ProviderStatus.Text = $"连接正常 · 平均响应约 {latency:0} ms";
        }
        catch (Exception ex) when (ex is IOException or InvalidOperationException or JsonException or System.ComponentModel.Win32Exception)
        {
            ProviderStatus.Text = $"测试失败：{ex.Message}";
        }
        finally { TestProviderButton.IsEnabled = true; }
    }

    private async void TranslateVisibleClicked(object sender, RoutedEventArgs e)
    {
        WhatsAppSnapshot snapshot = await Task.Run(whatsApp.Capture);
        if (!snapshot.IsRunning || snapshot.Messages.Count == 0)
        {
            WhatsAppStatus.Text = snapshot.Status;
            return;
        }
        string sourceLanguage = SourceLanguage.SelectedItem is LanguageOption sourceLanguageOption ? sourceLanguageOption.Code : "en";
        Rect[] messageFrames = snapshot.Messages.Select(item => item.Bounds).ToArray();
        int translatedCount = 0;
        foreach (VisibleWhatsAppMessage message in snapshot.Messages)
        {
            string text = message.Text.Trim();
            if (text.Length < 2) continue;
            try
            {
                string targetLanguage = message.IsIncoming
                    ? IncomingTargetLanguage.SelectedItem is LanguageOption incomingTarget ? incomingTarget.Code : "zh-CN"
                    : OutgoingTargetLanguage.SelectedItem is LanguageOption outgoingTarget ? outgoingTarget.Code : "en";
                string translated = await TranslateTextAsync(text, sourceLanguage, targetLanguage,
                    snapshot.Messages.Where(item => item.Bounds.Top < message.Bounds.Top).TakeLast((int)ContextCount.Value)
                        .Select(item => new TranslationContextItem(item.IsIncoming ? "Other" : "Me", item.IsIncoming ? "incoming" : "outgoing", item.Text)).ToArray(),
                    message.IsIncoming ? "incoming" : "outgoing");
                TranslationOverlayWindow overlay = new(translated, message.Bounds, messageFrames, "手动翻译");
                overlay.Show();
                translationOverlays.Add(overlay);
                translatedCount++;
            }
            catch (Exception ex) when (ex is IOException or InvalidOperationException or JsonException or System.ComponentModel.Win32Exception)
            {
                WhatsAppStatus.Text = $"翻译中断：{ex.Message}";
                return;
            }
        }
        WhatsAppStatus.Text = translatedCount > 0
            ? $"已翻译 {translatedCount} 条当前可见消息。"
            : "当前没有可翻译的文字消息。";
    }

    private async void CheckModelsClicked(object sender, RoutedEventArgs e)
    {
        if (string.IsNullOrWhiteSpace(PythonPath.Text))
        {
            ModelStatus.Text = "请先填写安装了 argostranslate 的 python.exe 路径。";
            return;
        }
        try
        {
            (string output, string errors, int exitCode) = await RunArgosBridgeAsync(["check"]);
            using JsonDocument response = JsonDocument.Parse(output);
            JsonElement pairs = response.RootElement.GetProperty("pairs");
            string selectedPair = (OfflineModel.SelectedItem as ComboBoxItem)?.Tag as string ?? "en|zh";
            string[] codes = selectedPair.Split('|');
            bool installed = pairs.EnumerateArray().Any(pair => pair.GetArrayLength() == 2 &&
                pair[0].GetString() == codes[0] && pair[1].GetString() == codes[1]);
            ModelStatus.Text = exitCode == 0
                ? installed ? "所选离线模型已安装。" : "所选离线模型尚未安装。"
                : $"模型检查失败：{errors}";
        }
        catch (Exception ex) when (ex is IOException or InvalidOperationException or JsonException or System.ComponentModel.Win32Exception)
        {
            ModelStatus.Text = $"模型检查失败：{ex.Message}";
        }
    }

    private async void InstallModelClicked(object sender, RoutedEventArgs e)
    {
        if (OfflineMode.IsChecked == true)
        {
            ModelStatus.Text = "纯离线模式已阻止网络请求；关闭后才能下载模型。";
            return;
        }
        if (string.IsNullOrWhiteSpace(PythonPath.Text))
        {
            ModelStatus.Text = "请先填写安装了 argostranslate 的 python.exe 路径。";
            return;
        }
        string selectedPair = (OfflineModel.SelectedItem as ComboBoxItem)?.Tag as string ?? "en|zh";
        string[] codes = selectedPair.Split('|');
        if (codes.Length != 2) return;
        InstallModelButton.IsEnabled = false;
        try
        {
            (string output, string errors, int exitCode) = await RunArgosBridgeAsync(["install", codes[0], codes[1]],
                stage => ModelStatus.Text = stage);
            string? error = null;
            foreach (string line in output.Split('\n', StringSplitOptions.RemoveEmptyEntries))
            {
                try
                {
                    using JsonDocument response = JsonDocument.Parse(line);
                    if (response.RootElement.TryGetProperty("error", out JsonElement value)) error = value.GetString();
                }
                catch (JsonException) { }
            }
            ModelStatus.Text = exitCode == 0 && error == null
                ? "离线模型安装完成。"
                : $"模型安装失败：{error ?? errors}";
        }
        catch (Exception ex) when (ex is IOException or InvalidOperationException or JsonException or System.ComponentModel.Win32Exception)
        {
            ModelStatus.Text = $"模型安装失败：{ex.Message}";
        }
        finally { InstallModelButton.IsEnabled = true; }
    }

    private async Task<(string Output, string Errors, int ExitCode)> RunArgosBridgeAsync(string[] arguments, Action<string>? onProgress = null)
    {
        string bridge = Path.Combine(AppContext.BaseDirectory, "argos_bridge.py");
        if (!File.Exists(bridge)) throw new FileNotFoundException("找不到 Argos 桥接脚本。", bridge);
        var start = new ProcessStartInfo(PythonPath.Text)
        {
            UseShellExecute = false, CreateNoWindow = true, RedirectStandardOutput = true,
            RedirectStandardError = true, StandardOutputEncoding = Encoding.UTF8, StandardErrorEncoding = Encoding.UTF8
        };
        start.ArgumentList.Add(bridge);
        foreach (string argument in arguments) start.ArgumentList.Add(argument);
        using Process process = Process.Start(start) ?? throw new InvalidOperationException("无法启动 Argos Python。");
        var output = new StringBuilder();
        var errors = new StringBuilder();
        process.OutputDataReceived += (_, eventArgs) =>
        {
            if (eventArgs.Data == null) return;
            lock (output) output.AppendLine(eventArgs.Data);
            if (onProgress == null) return;
            try
            {
                using JsonDocument item = JsonDocument.Parse(eventArgs.Data);
                if (item.RootElement.TryGetProperty("stage", out JsonElement stage))
                    Dispatcher.Invoke(() => onProgress(stage.GetString() ?? "正在处理离线模型…"));
            }
            catch (JsonException) { }
        };
        process.ErrorDataReceived += (_, eventArgs) => { if (eventArgs.Data != null) lock (errors) errors.AppendLine(eventArgs.Data); };
        process.BeginOutputReadLine();
        process.BeginErrorReadLine();
        await process.WaitForExitAsync();
        process.WaitForExit();
        return (output.ToString(), errors.ToString(), process.ExitCode);
    }

    // 切换引擎时显示对应的默认服务地址与模型，可自行修改。
    private void ProviderChanged(object sender, SelectionChangedEventArgs e)
    {
        if (BaseUrl != null && Model != null && PythonPath != null && ApiKey != null && Provider.SelectedItem is ComboBoxItem selected)
        {
            if (!string.IsNullOrEmpty(activeProvider)) SaveProviderSettings(activeProvider);
            activeProvider = selected.Tag as string ?? "argos";
            LoadProviderSettings(activeProvider);
            if (string.IsNullOrEmpty(BaseUrl.Text) && string.IsNullOrEmpty(Model.Text)) SetProviderDefaults();
            SaveSettingsOnChange();
        }
    }

    private void LoadProviderSettings(string provider)
    {
        AppSettingsStore.ProviderSettings config = settings.GetProviderSettings(provider);
        bool migrateLegacy = settings.Provider == provider;
        BaseUrl.Text = string.IsNullOrEmpty(config.BaseUrl) && migrateLegacy ? settings.BaseUrl : config.BaseUrl;
        Model.Text = string.IsNullOrEmpty(config.Model) && migrateLegacy ? settings.Model : config.Model;
        PythonPath.Text = string.IsNullOrEmpty(config.PythonPath) && migrateLegacy ? settings.PythonPath : config.PythonPath;
        ApiKey.Password = settings.ReadProviderApiKey(provider);
        SetProviderDefaults();
    }

    private void SaveProviderSettings(string provider)
    {
        AppSettingsStore.ProviderSettings config = settings.GetProviderSettings(provider);
        config.BaseUrl = BaseUrl.Text;
        config.Model = Model.Text;
        config.PythonPath = PythonPath.Text;
        settings.SetProviderSettings(provider, config);
        settings.SetProviderApiKey(provider, ApiKey.Password);
    }

    private void SetProviderDefaults()
    {
        string? provider = (Provider.SelectedItem as ComboBoxItem)?.Tag as string;
        bool offline = provider == "argos" || OfflineMode?.IsChecked == true;
        PythonPath.IsEnabled = offline;
        BaseUrl.IsEnabled = !offline;
        Model.IsEnabled = !offline;
        ApiKey.IsEnabled = !offline;
        if (!string.IsNullOrWhiteSpace(BaseUrl.Text) || !string.IsNullOrWhiteSpace(Model.Text)) return;
        (BaseUrl.Text, Model.Text) = provider switch
        {
            "argos" => ("", ""),
            "gemini" => ("https://generativelanguage.googleapis.com/v1beta", "gemini-2.0-flash"),
            "claude" => ("https://api.anthropic.com", "claude-3-5-haiku-latest"),
            "deepl" => ("https://api-free.deepl.com", "deepl-default"),
            _ => ("https://api.openai.com/v1", "gpt-4o-mini")
        };
    }

    // 密钥和正文通过匿名管道传入翻译核心，不进入命令行参数。
    private async void TranslateClicked(object sender, RoutedEventArgs e)
    {
        TranslateButton.IsEnabled = false;
        Status.Text = "正在翻译…";
        try
        {
            ResultText.Text = await TranslateTextAsync(SourceText.Text,
                SourceLanguage.SelectedItem is LanguageOption sourceLanguage ? sourceLanguage.Code : "en",
                TargetLanguage.SelectedItem is LanguageOption targetLanguage ? targetLanguage.Code : "zh-CN");
            Status.Text = "翻译完成。";
        }
        catch (Exception ex) when (ex is IOException or InvalidOperationException or JsonException or System.ComponentModel.Win32Exception)
        {
            Status.Text = ex.Message;
        }
        finally { TranslateButton.IsEnabled = true; }
    }

    private async Task<string> TranslateTextAsync(string text, string sourceLanguage, string targetLanguage,
        TranslationContextItem[]? contextMessages = null, string direction = "incoming", string? providerOverride = null)
    {
        SaveProviderSettings(activeProvider);
        string provider = providerOverride ?? (Provider.SelectedItem as ComboBoxItem)?.Tag as string ?? "argos";
        string backupProvider = providerOverride == null && AutoSwitchProvider.IsChecked == true ? settings.BackupProvider : "";
        if (providerOverride == null && AutoSelectFastest.IsChecked == true && !string.IsNullOrEmpty(backupProvider) &&
            settings.ProviderEwmaLatencyMs.TryGetValue(backupProvider, out double backupLatency) &&
            (!settings.ProviderEwmaLatencyMs.TryGetValue(provider, out double primaryLatency) || backupLatency < primaryLatency))
            (provider, backupProvider) = (backupProvider, provider);
        bool offline = OfflineMode.IsChecked == true;
        if (string.IsNullOrWhiteSpace(text)) throw new InvalidOperationException("原文不能为空。");
        if ((offline || provider == "argos") && string.IsNullOrWhiteSpace(PythonPath.Text))
            throw new InvalidOperationException("请配置离线 Python 路径。");
        if (!offline && provider != "argos" && string.IsNullOrWhiteSpace(ApiKey.Password))
            throw new InvalidOperationException("请填写 API Key。");
        AppSettingsStore.ProviderSettings primaryConfig = settings.GetProviderSettings(provider);
        string primaryBaseUrl = string.IsNullOrEmpty(primaryConfig.BaseUrl) && provider == activeProvider ? BaseUrl.Text : primaryConfig.BaseUrl;
        string primaryModel = string.IsNullOrEmpty(primaryConfig.Model) && provider == activeProvider ? Model.Text : primaryConfig.Model;
        string primaryApiKey = provider == activeProvider ? ApiKey.Password : settings.ReadProviderApiKey(provider);
        AppSettingsStore.ProviderSettings backupConfig = settings.GetProviderSettings(backupProvider);
        string contextKey = JsonSerializer.Serialize(contextMessages ?? []);
        string cacheKey = Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(
            $"{provider}|{primaryBaseUrl}|{primaryModel}|{backupProvider}|{sourceLanguage}|{targetLanguage}|{TranslationStyle.SelectedValue}|{OfflineMode.IsChecked}|{direction}|{contextKey}|{text}")));
        if (TranslationCache.IsChecked == true && translationCache.TryGetValue(cacheKey, out string? cached)) return cached;
        string worker = Path.Combine(AppContext.BaseDirectory, "ChatLingoSharedCommand.exe");
        if (!File.Exists(worker)) throw new InvalidOperationException("未找到共享翻译核心 ChatLingoSharedCommand.exe。");
        var start = new ProcessStartInfo(worker)
        {
            UseShellExecute = false, CreateNoWindow = true, RedirectStandardInput = true,
            RedirectStandardOutput = true, RedirectStandardError = true,
            StandardInputEncoding = new UTF8Encoding(false), StandardOutputEncoding = Encoding.UTF8,
            StandardErrorEncoding = Encoding.UTF8
        };
        using var process = Process.Start(start) ?? throw new InvalidOperationException("无法启动翻译核心。");
        string input = JsonSerializer.Serialize(new
        {
            provider,
            baseURL = primaryBaseUrl, model = primaryModel, apiKey = offline ? "" : primaryApiKey,
            text, sourceLanguage = string.IsNullOrWhiteSpace(sourceLanguage) ? null : sourceLanguage,
            targetLanguage, pythonPath = PythonPath.Text,
            bridgePath = Path.Combine(AppContext.BaseDirectory, "argos_bridge.py"),
            offlineMode = offline, argosFallbackEnabled = ArgosFallback.IsChecked == true,
            timeoutSeconds = RequestTimeout.Value,
            translationStyle = (TranslationStyle.SelectedItem as ComboBoxItem)?.Tag as string ?? "natural",
            contextMessageCount = (int)ContextCount.Value,
            customGlossary = ParseGlossary(Glossary.Text),
            backupProvider = string.IsNullOrWhiteSpace(backupProvider) ? null : backupProvider,
            backupBaseURL = backupConfig.BaseUrl,
            backupModel = backupConfig.Model,
            backupApiKey = settings.ReadProviderApiKey(backupProvider),
            direction,
            contextMessages = contextMessages ?? []
        }, new JsonSerializerOptions { PropertyNamingPolicy = JsonNamingPolicy.CamelCase });
        await process.StandardInput.WriteAsync(input);
        process.StandardInput.Close();
        Task<string> outputTask = process.StandardOutput.ReadToEndAsync();
        Task<string> errorTask = process.StandardError.ReadToEndAsync();
        await process.WaitForExitAsync();
        string output = await outputTask;
        string errors = await errorTask;
        if (process.ExitCode != 0) throw new InvalidOperationException($"翻译核心启动失败：{errors}");
        using JsonDocument document = JsonDocument.Parse(output);
        JsonElement root = document.RootElement;
        if (root.TryGetProperty("error", out JsonElement error) && error.ValueKind == JsonValueKind.String)
            throw new InvalidOperationException(error.GetString());
        string translated = root.GetProperty("text").GetString() ?? "";
        if (root.TryGetProperty("provider", out JsonElement usedProvider) && usedProvider.GetString() is string providerId &&
            root.TryGetProperty("latencyMs", out JsonElement latency) && latency.TryGetDouble(out double latencyMs))
        {
            double previous = settings.ProviderEwmaLatencyMs.GetValueOrDefault(providerId, latencyMs);
            settings.ProviderEwmaLatencyMs[providerId] = previous * 0.7 + latencyMs * 0.3;
            try { settings.Save(); }
            catch (Exception ex) when (ex is IOException or UnauthorizedAccessException) { }
        }
        SaveTranslationHistory(text, translated, sourceLanguage, targetLanguage);
        if (TranslationCache.IsChecked == true)
        {
            if (translationCache.Count >= 500) translationCache.Clear();
            translationCache[cacheKey] = translated;
        }
        return translated;
    }

    private void CopyClicked(object sender, RoutedEventArgs e)
    {
        if (!string.IsNullOrEmpty(ResultText.Text)) Clipboard.SetText(ResultText.Text);
    }

    private void SaveSettingsOnChange()
    {
        if (Provider == null || BackupProvider == null || SourceLanguage == null || TargetLanguage == null || IncomingTargetLanguage == null || OutgoingTargetLanguage == null || Glossary == null || OfflineMode == null ||
            ArgosFallback == null || AutoSwitchProvider == null || AutoSelectFastest == null || TranslationCache == null || SaveHistory == null || TranslationStyle == null || ContextCount == null || RequestTimeout == null) return;
        settings.Provider = (Provider.SelectedItem as ComboBoxItem)?.Tag as string ?? "argos";
        settings.BackupProvider = (BackupProvider.SelectedItem as ComboBoxItem)?.Tag as string ?? "";
        settings.BaseUrl = BaseUrl.Text;
        settings.Model = Model.Text;
        settings.PythonPath = PythonPath.Text;
        settings.SourceLanguage = SourceLanguage.SelectedItem is LanguageOption sourceLanguage ? sourceLanguage.Code : "en";
        settings.TargetLanguage = TargetLanguage.SelectedItem is LanguageOption targetLanguage ? targetLanguage.Code : "zh-CN";
        settings.IncomingTargetLanguage = IncomingTargetLanguage.SelectedItem is LanguageOption incomingTarget ? incomingTarget.Code : "zh-CN";
        settings.OutgoingTargetLanguage = OutgoingTargetLanguage.SelectedItem is LanguageOption outgoingTarget ? outgoingTarget.Code : "en";
        settings.AutoTranslateIncoming = AutoTranslateIncoming.IsChecked == true;
        settings.OfflineMode = OfflineMode.IsChecked == true;
        settings.ArgosFallbackEnabled = ArgosFallback.IsChecked == true;
        settings.AutoSwitchProviderEnabled = AutoSwitchProvider.IsChecked == true;
        settings.AutoSelectFastestEnabled = AutoSelectFastest.IsChecked == true;
        settings.TranslationCacheEnabled = TranslationCache.IsChecked == true;
        settings.SaveHistoryEnabled = SaveHistory.IsChecked == true;
        settings.ContextMessageCount = (int)ContextCount.Value;
        settings.TranslationStyle = (TranslationStyle.SelectedItem as ComboBoxItem)?.Tag as string ?? "natural";
        settings.CustomGlossary = ParseGlossary(Glossary.Text);
        settings.RequestTimeoutSeconds = RequestTimeout.Value;
        SaveProviderSettings(settings.Provider);
        try { settings.Save(); }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
        {
            Status.Text = $"设置保存失败：{ex.Message}";
        }
    }

    private void SettingsChanged(object sender, RoutedEventArgs e)
    {
        if (Provider != null && BaseUrl != null && Model != null && PythonPath != null && ApiKey != null)
            SetProviderDefaults();
        SaveSettingsOnChange();
    }

    private void SettingsChanged(object sender, RoutedPropertyChangedEventArgs<double> e)
    {
        UpdatePreferenceLabels();
        SaveSettingsOnChange();
    }

    private void UpdatePreferenceLabels()
    {
        if (ContextCountLabel != null) ContextCountLabel.Text = $"携带上下文消息条数：{(int)ContextCount.Value}";
        if (TimeoutLabel != null) TimeoutLabel.Text = $"在线请求超时：{RequestTimeout.Value:0.0} 秒";
    }

    private static Dictionary<string, string> ParseGlossary(string text) => text
        .Split(['\r', '\n'], StringSplitOptions.RemoveEmptyEntries)
        .Select(line => line.Split('=', 2, StringSplitOptions.TrimEntries))
        .Where(parts => parts.Length == 2 && parts[0].Length > 0 && parts[1].Length > 0)
        .Take(200)
        .GroupBy(parts => parts[0], StringComparer.OrdinalIgnoreCase)
        .ToDictionary(group => group.Key, group => group.Last()[1], StringComparer.OrdinalIgnoreCase);

    [System.Runtime.InteropServices.DllImport("user32.dll", SetLastError = true)]
    [return: System.Runtime.InteropServices.MarshalAs(System.Runtime.InteropServices.UnmanagedType.Bool)]
    private static extern bool RegisterHotKey(IntPtr window, int id, uint modifiers, uint virtualKey);

    [System.Runtime.InteropServices.DllImport("user32.dll", SetLastError = true)]
    [return: System.Runtime.InteropServices.MarshalAs(System.Runtime.InteropServices.UnmanagedType.Bool)]
    private static extern bool UnregisterHotKey(IntPtr window, int id);
}
