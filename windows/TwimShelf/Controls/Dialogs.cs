// The app's dialogs (ContentDialog): a question with a field, a choice, a message, and work with
// progress. One at a time per window, as WinUI allows.
using System.Numerics;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using static TwimShelf.Services.Strings;

namespace TwimShelf.Controls;

public static class Dialogs
{
    static readonly SemaphoreSlim Gate = new(1, 1);

    static XamlRoot Root(Window w) => w.Content.XamlRoot;

    public static async Task<ContentDialogResult> ShowAsync(Window w, ContentDialog d)
    {
        // a window just shown has no XamlRoot until its content loads (a question at start-up)
        for (var i = 0; i < 100 && w.Content?.XamlRoot == null; i++) await Task.Delay(50);
        d.XamlRoot = Root(w);
        d.RequestedTheme = (w.Content as FrameworkElement)?.RequestedTheme ?? ElementTheme.Default;
        d.Style ??= (Style)Application.Current.Resources["DefaultContentDialogStyle"];
        await Gate.WaitAsync();
        try { return await d.ShowAsync(); }
        finally { Gate.Release(); }
    }

    /// A name or text: null when cancelled.
    public static async Task<string?> Prompt(Window w, string title, string placeholder, string initial = "", string? message = null, string? primary = null)
    {
        var box = new TextBox { PlaceholderText = placeholder, Text = initial, SelectionStart = 0, SelectionLength = initial.Length, MinWidth = 320 };
        var panel = new StackPanel { Spacing = 12 };
        if (message != null) panel.Children.Add(new TextBlock { Text = message, TextWrapping = TextWrapping.Wrap });
        panel.Children.Add(box);
        var d = new ContentDialog
        {
            Title = title,
            Content = panel,
            PrimaryButtonText = primary ?? L("common.ok"),
            CloseButtonText = L("common.cancel"),
            DefaultButton = ContentDialogButton.Primary,
        };
        box.KeyDown += (_, e) => { if (e.Key == Windows.System.VirtualKey.Enter) { d.Hide(); _done = true; } };
        _done = false;
        d.Opened += (_, _) => box.Focus(FocusState.Programmatic);
        var r = await ShowAsync(w, d);
        return r == ContentDialogResult.Primary || _done ? box.Text : null;
    }
    static bool _done;

    /// A question with one action (destructive ones say so in their text): true when chosen.
    public static async Task<bool> Confirm(Window w, string title, string message, string action, bool destructive = false)
    {
        var d = new ContentDialog
        {
            Title = title,
            Content = new TextBlock { Text = message, TextWrapping = TextWrapping.Wrap },
            PrimaryButtonText = action,
            CloseButtonText = L("common.cancel"),
            DefaultButton = destructive ? ContentDialogButton.Close : ContentDialogButton.Primary,
        };
        return await ShowAsync(w, d) == ContentDialogResult.Primary;
    }

    /// One of several actions: its index, or -1 when cancelled.
    /// The actions are buttons of their own, one under the other and as wide as the dialog: in
    /// the dialog's own button row each gets a third of it, and a longer label is cut off.
    public static async Task<int> Choose(Window w, string title, string message, params string[] actions)
    {
        var panel = new StackPanel { Spacing = 8 };
        panel.Children.Add(new TextBlock { Text = message, TextWrapping = TextWrapping.Wrap, Margin = new Thickness(0, 0, 0, 8) });
        var d = new ContentDialog { Title = title, Content = panel, CloseButtonText = L("common.cancel") };
        var chosen = -1;
        for (var i = 0; i < actions.Length; i++)
        {
            var index = i;
            var b = new Button
            {
                Content = new TextBlock { Text = actions[i], TextWrapping = TextWrapping.Wrap },
                HorizontalAlignment = HorizontalAlignment.Stretch,
                HorizontalContentAlignment = HorizontalAlignment.Left,
                Padding = new Thickness(12, 8, 12, 8),
            };
            if (i == 0) b.Style = (Style)Application.Current.Resources["AccentButtonStyle"];
            b.Click += (_, _) => { chosen = index; d.Hide(); };
            panel.Children.Add(b);
        }
        await ShowAsync(w, d);
        return chosen;
    }

    /// Something new to take, skip or leave: 0, 1 or -1 (cancelled). All three are buttons in the
    /// dialog's own row; `details` (a release's text) is under the message and scrolls.
    public static async Task<int> Offer(Window w, string title, string message, string details, string take, string skip)
    {
        var panel = new StackPanel { Spacing = 12, MinWidth = 400 };
        panel.Children.Add(new TextBlock { Text = message, TextWrapping = TextWrapping.Wrap });
        if (details.Length > 0)
            panel.Children.Add(new ScrollViewer
            {
                MaxHeight = 320,
                Content = new TextBlock { Text = details, TextWrapping = TextWrapping.Wrap, IsTextSelectionEnabled = true, Margin = new Thickness(0, 0, 14, 0) },
            });
        var d = new ContentDialog
        {
            Title = title, Content = panel, PrimaryButtonText = take, SecondaryButtonText = skip,
            CloseButtonText = L("common.cancel"), DefaultButton = ContentDialogButton.Primary,
        };
        return await ShowAsync(w, d) switch { ContentDialogResult.Primary => 0, ContentDialogResult.Secondary => 1, _ => -1 };
    }

    public static async Task Alert(Window w, string title, string? message = null)
    {
        var d = new ContentDialog
        {
            Title = title,
            Content = message == null ? null : new ScrollViewer { Content = new TextBlock { Text = message, TextWrapping = TextWrapping.Wrap, IsTextSelectionEnabled = true }, MaxHeight = 480 },
            CloseButtonText = L("common.ok"),
            DefaultButton = ContentDialogButton.Close,
        };
        await ShowAsync(w, d);
    }

    /// Work that takes a while: a dialog with its progress (polled) and a Cancel when it can stop.
    public static async Task<T> Progress<T>(Window w, string title, Func<T> work, Func<string?>? progress = null, Action? cancel = null)
    {
        var text = new TextBlock { TextWrapping = TextWrapping.Wrap, Text = "" };
        var bar = new ProgressBar { IsIndeterminate = true, MinWidth = 320 };
        var d = new ContentDialog
        {
            Title = title,
            Content = new StackPanel { Spacing = 12, Children = { bar, text } },
            CloseButtonText = cancel != null ? L("common.cancel") : "",
        };
        if (cancel != null) d.CloseButtonClick += (_, a) => { a.Cancel = true; cancel(); d.IsEnabled = false; };
        var timer = w.DispatcherQueue.CreateTimer();
        timer.Interval = TimeSpan.FromMilliseconds(400);
        timer.Tick += (_, _) => { var t = progress?.Invoke(); if (t != null) text.Text = t; };
        timer.Start();
        var task = Task.Run(work);
        _ = task.ContinueWith(_ => w.DispatcherQueue.TryEnqueue(() => d.Hide()), TaskScheduler.Default);
        // work that ended before the dialog opened: hiding it then did nothing, and it has no button
        d.Opened += (_, _) => { if (task.IsCompleted) d.Hide(); };
        _ = ShowAsync(w, d);
        try { return await task; }
        finally { timer.Stop(); }
    }

    static (Panel Root, Border Toast, DispatcherQueueTimer Timer)? _activeToast;

    /// A Fluent-style rounded-rectangle toast at the bottom of the window, with an optional blue Undo button.
    public static void Toast(Window w, string message, string? action = null, Action? onAction = null)
    {
        if (w.Content is not Panel root) return;
        ShowCompactToast(w, root, message, action, onAction);
    }

    static void ShowCompactToast(Window w, Panel root, string message, string? action = null, Action? onAction = null)
    {
        if (_activeToast is { } prev)
        {
            prev.Timer.Stop();
            prev.Root.Children.Remove(prev.Toast);
            _activeToast = null;
        }
        var hasAction = !string.IsNullOrEmpty(action) && onAction != null;
        var text = new TextBlock
        {
            Text = message,
            TextAlignment = hasAction ? TextAlignment.Left : TextAlignment.Center,
            VerticalAlignment = VerticalAlignment.Center,
            TextWrapping = TextWrapping.Wrap,
            MaxWidth = hasAction ? 300 : 388,
            Foreground = (Brush)Application.Current.Resources["TextFillColorPrimaryBrush"],
        };
        UIElement content = text;
        Border? toastRef = null;
        DispatcherQueueTimer? timerRef = null;
        void DismissNow()
        {
            timerRef?.Stop();
            if (toastRef != null)
            {
                root.Children.Remove(toastRef);
                if (_activeToast?.Toast == toastRef) _activeToast = null;
            }
        }
        if (hasAction)
        {
            var blue = Windows.UI.Color.FromArgb(0xFF, 0x00, 0x78, 0xD4);
            var btn = new Button
            {
                Content = action,
                Foreground = new SolidColorBrush(blue),
                Background = new SolidColorBrush(Windows.UI.Color.FromArgb(0x22, 0x00, 0x78, 0xD4)),
                BorderThickness = new Thickness(0),
                CornerRadius = new CornerRadius(6),
                Padding = new Thickness(10, 4, 10, 4),
                FontWeight = Microsoft.UI.Text.FontWeights.SemiBold,
                VerticalAlignment = VerticalAlignment.Center,
            };
            btn.Click += (_, _) => { DismissNow(); onAction!(); };
            var row = new StackPanel
            {
                Orientation = Orientation.Horizontal,
                Spacing = 12,
                VerticalAlignment = VerticalAlignment.Center,
            };
            row.Children.Add(text);
            row.Children.Add(btn);
            content = row;
        }
        var toast = new Border
        {
            HorizontalAlignment = HorizontalAlignment.Center,
            VerticalAlignment = VerticalAlignment.Bottom,
            Margin = new Thickness(24),
            MaxWidth = 460,
            Padding = new Thickness(16, 10, hasAction ? 12 : 16, 10),
            CornerRadius = new CornerRadius(8),
            Background = (Brush)Application.Current.Resources["AcrylicInAppFillColorDefaultBrush"],
            BorderBrush = (Brush)Application.Current.Resources["SurfaceStrokeColorFlyoutBrush"],
            BorderThickness = new Thickness(1),
            Shadow = new ThemeShadow(),
            Translation = new Vector3(0, 0, 32),
            IsHitTestVisible = hasAction,
            Opacity = 0,
            OpacityTransition = new ScalarTransition { Duration = TimeSpan.FromMilliseconds(160) },
            Child = content,
        };
        toastRef = toast;
        if (root is Grid grid)
        {
            if (grid.RowDefinitions.Count > 1) Grid.SetRowSpan(toast, grid.RowDefinitions.Count);
            if (grid.ColumnDefinitions.Count > 1) Grid.SetColumnSpan(toast, grid.ColumnDefinitions.Count);
        }
        Canvas.SetZIndex(toast, 1000);
        toast.Loaded += (_, _) => toast.Opacity = 1;
        root.Children.Add(toast);

        var t = w.DispatcherQueue.CreateTimer();
        timerRef = t;
        t.Interval = TimeSpan.FromSeconds(hasAction ? 5.5 : 3.5);
        t.IsRepeating = false;
        t.Tick += (_, _) =>
        {
            toast.Opacity = 0;
            var remove = w.DispatcherQueue.CreateTimer();
            remove.Interval = TimeSpan.FromMilliseconds(180);
            remove.IsRepeating = false;
            remove.Tick += (_, _) =>
            {
                root.Children.Remove(toast);
                if (_activeToast?.Toast == toast) _activeToast = null;
            };
            remove.Start();
        };
        _activeToast = (root, toast, t);
        t.Start();
    }
}
