// 仅在空闲时标记: automatic tagging with a model on this computer waits until nobody has touched the
// keyboard and the mouse for five minutes, and makes way as soon as someone does. What waits is the
// core's rule (hold in core/src/tagging/mod.rs).
using System.Runtime.InteropServices;

namespace TwimShelf.AI;

static partial class IdleTagging
{
    public static readonly TimeSpan After = TimeSpan.FromMinutes(5);

    [StructLayout(LayoutKind.Sequential)]
    struct LastInput { public uint Size; public uint Tick; }

    [LibraryImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static partial bool GetLastInputInfo(ref LastInput info);

    /// Since the last key, click or movement, in any app (none known: somebody is there).
    public static TimeSpan Idle
    {
        get
        {
            var info = new LastInput { Size = (uint)Marshal.SizeOf<LastInput>() };
            // (both count milliseconds from the start of Windows and wrap together)
            return GetLastInputInfo(ref info) ? TimeSpan.FromMilliseconds(unchecked((uint)Environment.TickCount - info.Tick)) : TimeSpan.Zero;
        }
    }
}
