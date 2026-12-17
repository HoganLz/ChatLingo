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

    public string Provider { get; set; } = "argos";
    public string BaseUrl { get; set; } = "";
    public string Model { get; set; } = "";
    public string PythonPath { get; set; } = "";
    public string SourceLanguage { get; set; } = "en";
    public string TargetLanguage { get; set; } = "zh-CN";
    public string ProtectedApiKey { get; set; } = "";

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
