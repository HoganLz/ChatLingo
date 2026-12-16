using System.Diagnostics;
using System.IO;
using System.Text;
using System.Text.Json;
using System.Windows;
using System.Windows.Controls;

namespace ChatLingo;

public partial class MainWindow : Window
{
    private readonly record struct LanguageOption(string Code, string Label)
    {
        public override string ToString() => Label;
    }

    public MainWindow()
    {
        InitializeComponent();
        LanguageOption[] languages = [new("en", "英语"), new("zh-CN", "简体中文"), new("ja", "日语"), new("ko", "韩语"), new("si", "僧伽罗语"), new("ta", "泰米尔语")];
        SourceLanguage.ItemsSource = languages;
        TargetLanguage.ItemsSource = languages;
        SourceLanguage.SelectedIndex = 0;
        TargetLanguage.SelectedIndex = 1;
        SetProviderDefaults();
    }

    // 切换引擎时显示对应的默认服务地址与模型，可自行修改。
    private void ProviderChanged(object sender, SelectionChangedEventArgs e)
    {
        if (BaseUrl != null && Model != null && PythonPath != null && ApiKey != null) SetProviderDefaults();
    }

    private void SetProviderDefaults()
    {
        string? provider = (Provider.SelectedItem as ComboBoxItem)?.Tag as string;
        bool offline = provider == "argos";
        PythonPath.IsEnabled = offline;
        BaseUrl.IsEnabled = !offline;
        Model.IsEnabled = !offline;
        ApiKey.IsEnabled = !offline;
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
        if (SourceLanguage.SelectedItem is not LanguageOption source || TargetLanguage.SelectedItem is not LanguageOption target) return;
        bool offline = (Provider.SelectedItem as ComboBoxItem)?.Tag as string == "argos";
        if (string.IsNullOrWhiteSpace(SourceText.Text) || (offline ? string.IsNullOrWhiteSpace(PythonPath.Text) : string.IsNullOrWhiteSpace(ApiKey.Password)))
        {
            Status.Text = offline ? "请输入原文和离线 Python 路径。" : "请输入原文和 API Key。";
            return;
        }
        string worker = Path.Combine(AppContext.BaseDirectory, "ChatLingoSharedCommand.exe");
        if (!File.Exists(worker))
        {
            Status.Text = "未找到共享翻译核心，请先构建并将 ChatLingoSharedCommand.exe 放到程序目录。";
            return;
        }
        TranslateButton.IsEnabled = false;
        Status.Text = "正在翻译…";
        try
        {
            var start = new ProcessStartInfo(worker) { UseShellExecute = false, CreateNoWindow = true, RedirectStandardInput = true, RedirectStandardOutput = true, RedirectStandardError = true, StandardInputEncoding = new UTF8Encoding(false), StandardOutputEncoding = Encoding.UTF8, StandardErrorEncoding = Encoding.UTF8 };
            using var process = Process.Start(start) ?? throw new InvalidOperationException("无法启动翻译核心。");
            string input = JsonSerializer.Serialize(new { provider = (Provider.SelectedItem as ComboBoxItem)?.Tag as string, baseURL = BaseUrl.Text, model = Model.Text, apiKey = offline ? "" : ApiKey.Password, text = SourceText.Text, sourceLanguage = source.Code, targetLanguage = target.Code, pythonPath = PythonPath.Text, bridgePath = Path.Combine(AppContext.BaseDirectory, "argos_bridge.py") });
            await process.StandardInput.WriteAsync(input);
            process.StandardInput.Close();
            var outputTask = process.StandardOutput.ReadToEndAsync();
            var errorTask = process.StandardError.ReadToEndAsync();
            await process.WaitForExitAsync();
            string output = await outputTask;
            string errors = await errorTask;
            if (process.ExitCode != 0) throw new InvalidOperationException($"翻译核心启动失败：{errors}");
            using JsonDocument document = JsonDocument.Parse(output);
            var root = document.RootElement;
            if (root.TryGetProperty("error", out var error) && error.ValueKind == JsonValueKind.String)
                throw new InvalidOperationException(error.GetString());
            ResultText.Text = root.GetProperty("text").GetString() ?? "";
            Status.Text = "翻译完成。";
        }
        catch (Exception ex) when (ex is IOException or InvalidOperationException or JsonException or System.ComponentModel.Win32Exception)
        {
            Status.Text = ex.Message;
        }
        finally { TranslateButton.IsEnabled = true; }
    }

    private void CopyClicked(object sender, RoutedEventArgs e)
    {
        if (!string.IsNullOrEmpty(ResultText.Text)) Clipboard.SetText(ResultText.Text);
    }
}
