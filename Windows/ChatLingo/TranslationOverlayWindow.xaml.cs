using System.Windows;
using System.Windows.Media;

namespace ChatLingo;

/// <summary>在 WhatsApp 原消息附近显示译文，不会操作聊天输入框或发送消息。</summary>
internal partial class TranslationOverlayWindow : Window
{
    public TranslationOverlayWindow(string translation, Rect messageBounds, IReadOnlyList<Rect> messageFrames, string direction)
    {
        InitializeComponent();
        TranslationText.Text = translation;
        DirectionText.Text = direction;
        Loaded += (_, _) =>
        {
            DpiScale dpi = VisualTreeHelper.GetDpi(this);
            Rect bubble = new(messageBounds.Left / dpi.DpiScaleX, messageBounds.Top / dpi.DpiScaleY,
                messageBounds.Width / dpi.DpiScaleX, messageBounds.Height / dpi.DpiScaleY);
            Rect[] obstacles = messageFrames.Select(frame => new Rect(
                frame.Left / dpi.DpiScaleX, frame.Top / dpi.DpiScaleY,
                frame.Width / dpi.DpiScaleX, frame.Height / dpi.DpiScaleY)).ToArray();
            Rect[] candidates =
            [
                new(bubble.Left, bubble.Bottom + 6, ActualWidth, ActualHeight),
                new(bubble.Right + 8, bubble.Top, ActualWidth, ActualHeight),
                new(bubble.Left - ActualWidth - 8, bubble.Top, ActualWidth, ActualHeight),
                new(bubble.Left, bubble.Top - ActualHeight - 6, ActualWidth, ActualHeight)
            ];
            Rect screen = new(SystemParameters.VirtualScreenLeft + 8, SystemParameters.VirtualScreenTop + 8,
                SystemParameters.VirtualScreenWidth - 16, SystemParameters.VirtualScreenHeight - 16);
            int placementIndex = Array.FindIndex(candidates, candidate =>
                screen.Contains(candidate) && !obstacles.Any(obstacle => obstacle.IntersectsWith(candidate)));
            if (placementIndex < 0)
            {
                Close();
                return;
            }
            Left = candidates[placementIndex].Left;
            Top = candidates[placementIndex].Top;
        };
    }
}
