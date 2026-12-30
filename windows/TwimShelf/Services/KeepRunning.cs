// 关闭窗口后继续运行: closing the window hides it, and downloads, sync and tagging go on. No tray icon:
// opening TwimShelf again (Start, a second click) brings the window back.
using System.Text.Json.Nodes;

namespace TwimShelf.Services;

public static class KeepRunning
{
    const string Key = "app.keepRunning";

    public static bool IsOn
    {
        get => Prefs.Instance.Raw(Key) is JsonValue v && v.TryGetValue<bool>(out var on) && on;
        set => Prefs.Instance.Set(Key, value);
    }

    /// Before it had a switch, it came with 开机自启: that is what it starts as, once.
    public static void Settle()
    {
        if (Prefs.Instance.Raw(Key) == null) Prefs.Instance.Set(Key, LaunchAtLogin.IsOn, notify: false);
    }
}
