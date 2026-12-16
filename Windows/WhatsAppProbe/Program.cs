using System.Diagnostics;
using System.Windows.Automation;

// 只读取当前打开的 WhatsApp 窗口；内容默认不输出。
if (!OperatingSystem.IsWindows())
{
    Console.Error.WriteLine("此工具只能在 Windows 上运行。");
    return 1;
}

bool showText = args.Contains("--show-text", StringComparer.Ordinal);
var root = AutomationElement.RootElement;
var windows = root.FindAll(TreeScope.Children, Condition.TrueCondition);
var matches = new List<AutomationElement>();
foreach (AutomationElement window in windows)
{
    try
    {
        using var process = Process.GetProcessById(window.Current.ProcessId);
        if (process.ProcessName.Contains("WhatsApp", StringComparison.OrdinalIgnoreCase))
            matches.Add(window);
    }
    catch (ArgumentException) { }
    catch (InvalidOperationException) { }
    catch (ElementNotAvailableException) { }
}
if (matches.Count == 0)
{
    Console.Error.WriteLine("没有找到正在运行的 WhatsApp 窗口。请打开 WhatsApp 后重试。");
    return 2;
}

Console.WriteLine($"找到 {matches.Count} 个 WhatsApp 窗口。文本显示：{(showText ? "开启" : "关闭")}");
foreach (var window in matches)
{
    PrintTree(window, 0, showText);
}
return 0;

// 限制深度和节点数，避免大型界面长时间遍历；不会点击、写入或发送消息。
static void PrintTree(AutomationElement root, int depth, bool showText)
{
    const int maxDepth = 12;
    const int maxNodes = 3000;
    int count = 0;
    var stack = new Stack<(AutomationElement Node, int Depth)>();
    stack.Push((root, depth));
    while (stack.Count > 0 && count < maxNodes)
    {
        var (node, level) = stack.Pop();
        try
        {
            var current = node.Current;
            string text = showText ? $" name={current.Name} automationId={current.AutomationId}" : $" nameLength={current.Name?.Length ?? 0}";
            Console.WriteLine($"{new string(' ', level * 2)}{current.ControlType.ProgrammaticName}{text} patterns={string.Join(',', node.GetSupportedPatterns().Select(p => p.ProgrammaticName))}");
            count++;
            if (level >= maxDepth) continue;
            var children = node.FindAll(TreeScope.Children, Condition.TrueCondition);
            for (int i = children.Count - 1; i >= 0; i--) stack.Push((children[i], level + 1));
        }
        catch (ElementNotAvailableException) { }
    }
    if (stack.Count > 0) Console.WriteLine("节点过多，输出已截断。");
}
