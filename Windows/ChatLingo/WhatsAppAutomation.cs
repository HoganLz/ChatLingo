using System.Diagnostics;
using System.Windows.Automation;
using System.Windows;

namespace ChatLingo;

/// <summary>仅读取 WhatsApp 可访问性树，不访问私有数据库、不点击发送按钮。</summary>
internal sealed class WhatsAppAutomation
{
    private const int MaximumNodes = 2500;

    public WhatsAppSnapshot Capture()
    {
        AutomationElement? window = FindWhatsAppWindow();
        if (window == null) return new(false, false, null, [], null, "未检测到 WhatsApp 窗口。");

        try
        {
            Rect windowBounds = window.Current.BoundingRectangle;
            if (windowBounds.IsEmpty || windowBounds.Width < 300 || windowBounds.Height < 250)
                return new(true, false, window.Current.Name, [], null, "WhatsApp 窗口范围不可用。");

            var texts = new List<(string Text, Rect Bounds)>();
            var editors = new List<(AutomationElement Element, Rect Bounds)>();
            AutomationElementCollection nodes = window.FindAll(TreeScope.Descendants, System.Windows.Automation.Condition.TrueCondition);
            int limit = Math.Min(nodes.Count, MaximumNodes);
            string? composer = null;
            for (int i = 0; i < limit; i++)
            {
                try
                {
                    AutomationElement node = nodes[i];
                    string name = node.Current.Name?.Trim() ?? "";
                    Rect bounds = node.Current.BoundingRectangle;
                    if (string.IsNullOrWhiteSpace(name) || bounds.IsEmpty) continue;
                    if (node.Current.ControlType == ControlType.Edit && bounds.Bottom <= windowBounds.Bottom)
                        editors.Add((node, bounds));
                    if (node.Current.ControlType == ControlType.Text && name.Length >= 2 && bounds.Width > 12 && bounds.Height > 8)
                        texts.Add((name, bounds));
                }
                catch (ElementNotAvailableException) { }
                catch (InvalidOperationException) { }
            }
            var composerEditor = editors.OrderByDescending(item => item.Bounds.Bottom).FirstOrDefault();
            if (composerEditor.Element != null)
                composer = ReadValue(composerEditor.Element) ?? composerEditor.Element.Current.Name;

            Rect chatArea = new(windowBounds.Left, windowBounds.Top + windowBounds.Height * 0.12,
                windowBounds.Width, windowBounds.Height * 0.78);
            var visible = texts.Where(item =>
                    item.Bounds.Top >= chatArea.Top && item.Bounds.Bottom <= chatArea.Bottom &&
                    item.Bounds.Left >= chatArea.Left && item.Bounds.Right <= chatArea.Right)
                .GroupBy(item => (item.Text, X: Math.Round(item.Bounds.Left / 8), Y: Math.Round(item.Bounds.Top / 8)))
                .Select(group => group.First())
                .OrderBy(item => item.Bounds.Top)
                .ToList();

            if (visible.Count < 2)
                return new(true, false, window.Current.Name, [], composer, "当前聊天消息无法可靠读取，已保持手动模式。");

            double center = chatArea.Left + chatArea.Width / 2;
            var messages = visible.Select(item =>
            {
                double messageCenter = item.Bounds.Left + item.Bounds.Width / 2;
                double distance = Math.Abs(messageCenter - center);
                bool? incoming = distance < chatArea.Width * 0.08 ? null : messageCenter < center;
                return incoming.HasValue ? new VisibleWhatsAppMessage(item.Text, item.Bounds, incoming.Value) : null;
            }).Where(item => item != null).Cast<VisibleWhatsAppMessage>().ToArray();

            bool reliable = messages.Length >= 2 &&
                messages.Any(message => message.IsIncoming) &&
                messages.Any(message => !message.IsIncoming);
            return new(true, reliable, window.Current.Name, messages, composer,
                reliable ? "已读取当前聊天。" : "无法可靠区分消息方向，自动翻译已降级。");
        }
        catch (ElementNotAvailableException)
        {
            return new(true, false, null, [], null, "WhatsApp 界面正在变化，请稍后重试。");
        }
        catch (InvalidOperationException)
        {
            return new(true, false, null, [], null, "无法读取 WhatsApp 界面，已保持手动模式。");
        }
    }

    public bool ReplaceComposer(string text)
    {
        AutomationElement? window = FindWhatsAppWindow();
        if (window == null) return false;
        AutomationElementCollection nodes = window.FindAll(TreeScope.Descendants,
            new PropertyCondition(AutomationElement.ControlTypeProperty, ControlType.Edit));
        var editors = new List<(AutomationElement Element, double Bottom)>();
        foreach (AutomationElement node in nodes)
        {
            try { editors.Add((node, node.Current.BoundingRectangle.Bottom)); }
            catch (ElementNotAvailableException) { }
            catch (InvalidOperationException) { }
        }
        foreach (var editor in editors.OrderByDescending(item => item.Bottom))
        {
            try
            {
                if (!editor.Element.TryGetCurrentPattern(ValuePattern.Pattern, out object pattern) ||
                    pattern is not ValuePattern valuePattern || valuePattern.Current.IsReadOnly) continue;
                valuePattern.SetValue(text);
                return string.Equals(ReadValue(editor.Element), text, StringComparison.Ordinal);
            }
            catch (ElementNotAvailableException) { }
            catch (InvalidOperationException) { }
            catch (ArgumentException) { }
        }
        return false;
    }

    private static string? ReadValue(AutomationElement node)
    {
        try
        {
            return node.TryGetCurrentPattern(ValuePattern.Pattern, out object pattern) && pattern is ValuePattern value
                ? value.Current.Value
                : null;
        }
        catch (ElementNotAvailableException) { return null; }
    }

    private static AutomationElement? FindWhatsAppWindow()
    {
        AutomationElementCollection windows = AutomationElement.RootElement.FindAll(TreeScope.Children, System.Windows.Automation.Condition.TrueCondition);
        foreach (AutomationElement window in windows)
        {
            try
            {
                using Process process = Process.GetProcessById(window.Current.ProcessId);
                if (process.ProcessName.Contains("WhatsApp", StringComparison.OrdinalIgnoreCase))
                    return window;
            }
            catch (ArgumentException) { }
            catch (InvalidOperationException) { }
            catch (ElementNotAvailableException) { }
        }
        return null;
    }
}

internal sealed record VisibleWhatsAppMessage(string Text, Rect Bounds, bool IsIncoming);

internal sealed record WhatsAppSnapshot(
    bool IsRunning,
    bool DirectionReliable,
    string? WindowTitle,
    IReadOnlyList<VisibleWhatsAppMessage> Messages,
    string? ComposerText,
    string Status);
