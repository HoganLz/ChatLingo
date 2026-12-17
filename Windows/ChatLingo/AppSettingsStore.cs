using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.IO;

namespace ChatLingo;

/// <summary>保存 Windows 客户端设置；API Key 使用当前 Windows 用户的 DPAPI 加密。</summary>
internal sealed class AppSettingsStore
{
    private static readonly string SettingsPath = Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
        "ChatLingo",
        "settings.json");
    private static readonly string HistoryPath = Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
        "ChatLingo",
        "history.dat");

    public string Provider { get; set; } = "openai";
    public string BaseUrl { get; set; } = "";
    public string Model { get; set; } = "";
    public string PythonPath { get; set; } = "";
    public string SourceLanguage { get; set; } = "";
    public string TargetLanguage { get; set; } = "zh-CN";
    public string IncomingTargetLanguage { get; set; } = "zh-CN";
    public string OutgoingTargetLanguage { get; set; } = "en";
    public string ProtectedApiKey { get; set; } = "";
    public bool AutoTranslateIncoming { get; set; } = true;
    public bool SaveHistoryEnabled { get; set; }
    public bool OfflineMode { get; set; }
    public bool ArgosFallbackEnabled { get; set; } = true;
    public bool AutoSelectFastestEnabled { get; set; }
    public bool AutoSwitchProviderEnabled { get; set; } = true;
    public Dictionary<string, double> ProviderEwmaLatencyMs { get; set; } = new(StringComparer.Ordinal);
    public bool TranslationCacheEnabled { get; set; } = true;
    public int ContextMessageCount { get; set; } = 3;
    public string TranslationStyle { get; set; } = "natural";
    public Dictionary<string, string> CustomGlossary { get; set; } = new(StringComparer.Ordinal);
    public string BackupProvider { get; set; } = "";
    public double RequestTimeoutSeconds { get; set; } = 8;
    public Dictionary<string, ProviderSettings> Providers { get; set; } = new(StringComparer.Ordinal);

    /// <summary>读取某个翻译引擎独立的服务地址、模型和加密密钥。</summary>
    public ProviderSettings GetProviderSettings(string provider) =>
        Providers.TryGetValue(provider, out ProviderSettings? value) ? value : new ProviderSettings();

    /// <summary>保存某个翻译引擎独立的连接配置。</summary>
    public void SetProviderSettings(string provider, ProviderSettings value) => Providers[provider] = value;

    public string ReadProviderApiKey(string provider)
    {
        ProviderSettings value = GetProviderSettings(provider);
        if (string.IsNullOrEmpty(value.ProtectedApiKey)) return provider == Provider ? ReadApiKey() : "";
        try { return Encoding.UTF8.GetString(Unprotect(Convert.FromBase64String(value.ProtectedApiKey))); }
        catch (Exception ex) when (ex is FormatException or CryptographicException) { return ""; }
    }

    public void SetProviderApiKey(string provider, string apiKey)
    {
        ProviderSettings value = GetProviderSettings(provider);
        value.ProtectedApiKey = string.IsNullOrEmpty(apiKey) ? "" : Convert.ToBase64String(Protect(Encoding.UTF8.GetBytes(apiKey)));
        SetProviderSettings(provider, value);
    }

    public static AppSettingsStore Load()
    {
        try
        {
            return File.Exists(SettingsPath)
                ? JsonSerializer.Deserialize<AppSettingsStore>(File.ReadAllText(SettingsPath)) ?? new()
                : new();
        }
        catch (Exception ex) when (ex is IOException or JsonException or UnauthorizedAccessException)
        {
            return new();
        }
    }

    public void Save()
    {
        Directory.CreateDirectory(Path.GetDirectoryName(SettingsPath)!);
        string temporaryPath = SettingsPath + ".tmp";
        File.WriteAllText(temporaryPath, JsonSerializer.Serialize(this), new UTF8Encoding(false));
        File.Move(temporaryPath, SettingsPath, true);
    }

    public string ReadApiKey()
    {
        if (string.IsNullOrEmpty(ProtectedApiKey)) return "";
        try
        {
            byte[] encrypted = Convert.FromBase64String(ProtectedApiKey);
            return Encoding.UTF8.GetString(Unprotect(encrypted));
        }
        catch (Exception ex) when (ex is FormatException or CryptographicException)
        {
            return "";
        }
    }

    public void SetApiKey(string value)
    {
        ProtectedApiKey = string.IsNullOrEmpty(value)
            ? ""
            : Convert.ToBase64String(Protect(Encoding.UTF8.GetBytes(value)));
    }

    /// <summary>读取当前 Windows 用户加密保存的可选翻译历史。</summary>
    public List<TranslationHistoryItem> ReadHistory()
    {
        if (!File.Exists(HistoryPath)) return [];
        try
        {
            byte[] encrypted = Convert.FromBase64String(File.ReadAllText(HistoryPath));
            return JsonSerializer.Deserialize<List<TranslationHistoryItem>>(Unprotect(encrypted)) ?? [];
        }
        catch (Exception ex) when (ex is IOException or FormatException or CryptographicException or JsonException)
        {
            return [];
        }
    }

    /// <summary>把翻译历史加密后写入本地用户配置目录。</summary>
    public void WriteHistory(List<TranslationHistoryItem> history)
    {
        Directory.CreateDirectory(Path.GetDirectoryName(HistoryPath)!);
        string temporaryPath = HistoryPath + ".tmp";
        string encrypted = Convert.ToBase64String(Protect(JsonSerializer.SerializeToUtf8Bytes(history)));
        File.WriteAllText(temporaryPath, encrypted, new UTF8Encoding(false));
        File.Move(temporaryPath, HistoryPath, true);
    }

    /// <summary>删除加密保存的翻译历史。</summary>
    public void ClearHistory()
    {
        if (File.Exists(HistoryPath)) File.Delete(HistoryPath);
    }

    private static byte[] Protect(byte[] data) => Transform(data, true);
    private static byte[] Unprotect(byte[] data) => Transform(data, false);

    private static byte[] Transform(byte[] data, bool protect)
    {
        var input = new DataBlob(data.Length, Marshal.AllocHGlobal(data.Length));
        Marshal.Copy(data, 0, input.Data, data.Length);
        try
        {
            DataBlob output;
            bool succeeded;
            if (protect)
                succeeded = CryptProtectData(ref input, null, IntPtr.Zero, IntPtr.Zero, IntPtr.Zero, 0, out output);
            else
                succeeded = CryptUnprotectData(ref input, IntPtr.Zero, IntPtr.Zero, IntPtr.Zero, IntPtr.Zero, 0, out output);
            if (!succeeded) throw new CryptographicException(Marshal.GetLastWin32Error());
            try
            {
                byte[] result = new byte[output.Size];
                Marshal.Copy(output.Data, result, 0, result.Length);
                return result;
            }
            finally { LocalFree(output.Data); }
        }
        finally { Marshal.FreeHGlobal(input.Data); }
    }

    internal sealed class ProviderSettings
    {
        public string BaseUrl { get; set; } = "";
        public string Model { get; set; } = "";
        public string PythonPath { get; set; } = "";
        public string ProtectedApiKey { get; set; } = "";
    }

    internal sealed record TranslationHistoryItem(DateTime TranslatedAt, string SourceLanguage,
        string TargetLanguage, string SourceText, string TranslatedText);

    [StructLayout(LayoutKind.Sequential)]
    private struct DataBlob(int size, IntPtr data)
    {
        public int Size = size;
        public IntPtr Data = data;
    }

    [DllImport("crypt32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool CryptProtectData(ref DataBlob input, string? description, IntPtr entropy, IntPtr reserved, IntPtr prompt, int flags, out DataBlob output);

    [DllImport("crypt32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool CryptUnprotectData(ref DataBlob input, IntPtr description, IntPtr entropy, IntPtr reserved, IntPtr prompt, int flags, out DataBlob output);

    [DllImport("kernel32.dll")]
    private static extern IntPtr LocalFree(IntPtr memory);
}
