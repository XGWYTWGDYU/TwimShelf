// 下载帖子: the running job (pause, resume, cancel, what failed), the download method and folder,
// links pasted one per line, a bookmarks JSON (Twitter Web Exporter) with its concurrency and
// interval, and the account cookies locked accounts need — the other apps' download page.
using CommunityToolkit.WinUI.Controls;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using TwimShelf.Controls;
using TwimShelf.Core;
using TwimShelf.Models;
using TwimShelf.Services;
using static TwimShelf.Services.Strings;

namespace TwimShelf.Pages;

public sealed partial class DownloadsSettings : SettingsSubpage
{
    readonly LibraryModel _library;
    DownloadService D => _library.Downloads;
    string? _batchPath, _batchName;
    int _batchCount;
    bool _batchOptionsExpanded;

    public override string Title => L("common.downloadPosts");

    public DownloadsSettings(LibraryModel library)
    {
        _library = library;
        D.Changed += OnChanged;
    }

    /// The Cookie being added (no account) or edited, open under its row; null when every row is closed.
    CookieEditor? _cookieDraft;

    /// The download's progress redraws the page, but never under someone typing in it.
    void OnChanged() => DispatcherQueue.TryEnqueue(() =>
    {
        if (_cookieDraft?.HasFocus ?? false) return;
        Build();
    });
    public override void Closed()
    {
        D.Changed -= OnChanged;
        _cookieDraft?.Release();
    }

    async Task Run(Func<Task> action)
    {
        try { await action(); }
        catch (DownloadServiceException e) { Dialogs.Toast(W, L(e.MessageKey)); }
        catch { Dialogs.Toast(W, L("common.couldNotStartDownload")); }
    }

    public override void Build()
    {
        Clear();
        var s = D.Status;
        var phase = D.Phase;
        var busy = phase is DownloadPhase.Running or DownloadPhase.Queued or DownloadPhase.Pausing;
        // links waiting with nothing running (it could not start): a way to start them
        // (also after a failure: the queued links stay, and can go again or be dropped)
        var waiting = (phase == DownloadPhase.Queued || (phase == DownloadPhase.Failed && D.Queue.Count > 0)) && s?.Running != true;
        // only while a download runs, waits or is paused, as on the Mac (no status panel of its own)
        if (busy || waiting || phase == DownloadPhase.Paused)
        {
            var state = phase switch
            {
                DownloadPhase.Running or DownloadPhase.Queued => L("settings.downloading"),
                DownloadPhase.Paused or DownloadPhase.Pausing => L("download.paused"),
                DownloadPhase.Cancelled or DownloadPhase.Cancelling => L("download.cancelled"),
                DownloadPhase.Failed => L("download.partial"),
                _ => s == null ? L("download.notYet") : L("download.done"),
            };
            var buttons = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
            if (waiting)
            {
                busy = false;
                if (phase == DownloadPhase.Queued) state = L("download.notYet");
                buttons.Children.Add(Btn(L("common.download"), () => _ = Run(D.Start), accent: true));
            }
            if (busy) buttons.Children.Add(Btn(L("settings.pause"), () => _ = Run(D.Pause)));
            if (phase == DownloadPhase.Paused) buttons.Children.Add(Btn(L("settings.resume"), () => _ = Run(D.Resume), accent: true));
            if (busy || waiting || phase == DownloadPhase.Paused) buttons.Children.Add(Btn(L("settings.cancelDownload"), () => _ = Run(D.Cancel)));
            var status = Card(state, s == null ? null : L("activity.downloadSummary", s.Done, s.Skipped, s.Failed, s.Total), "", buttons);
            Microsoft.UI.Xaml.Automation.AutomationProperties.SetAutomationId(status, "download-status");
            if (busy && s is { Total: > 0 })
                Add(new ProgressBar { Value = 100.0 * (s.Done + s.Skipped + s.Failed) / s.Total, Margin = new Thickness(2, 4, 2, 4) });
            if (phase == DownloadPhase.Paused) Footer(L("settings.paused.footer"));
        }
        if (D.ErrorKey != null) Add(new InfoBar { IsOpen = true, IsClosable = false, Severity = InfoBarSeverity.Error, Message = L(D.ErrorKey) });
        if (D.DamagedQueue != null) Add(new InfoBar { IsOpen = true, IsClosable = false, Severity = InfoBarSeverity.Warning, Message = D.DamagedQueue });
        BuildFailures();

        Header(L("settings.section.method"));
        // a menu, as 放入文件夹 beside it
        (DownloadRoute, string)[] routes = [(DownloadRoute.Auto, L("common.auto")), (DownloadRoute.Fx, L("settings.method.fx")), (DownloadRoute.Cookie, L("settings.method.cookie"))];
        Choice(L("settings.method"), D.Route switch { DownloadRoute.Fx => L("mac.method.fx"), DownloadRoute.Cookie => L("mac.method.cookie"), _ => L("mac.method.auto") }, "", routes, D.Route,
            v => { if (v != D.Route) { D.Route = v; Build(); } });
        var folder = new DropDownButton { Content = D.Folder ?? L("common.notIntoFolder") };
        var menu = new MenuFlyout();
        menu.Items.Add(FolderActions.Item(L("common.notIntoFolder"), null, () => { D.Folder = null; Build(); }));
        foreach (var f in _library.Folders?.Folders ?? []) { var n = f.Name; menu.Items.Add(FolderActions.Item(n, "", () => { D.Folder = n; Build(); })); }
        menu.Items.Add(new MenuFlyoutSeparator());
        menu.Items.Add(FolderActions.Item(L("common.newFolderEllipsis"), "", async () => { if (await MediaActions.PickFolder() is { } n) { D.Folder = n; Build(); } }));
        folder.Flyout = menu;
        Card(L("settings.intoFolder"), null, "", folder);
        Footer(L("settings.method.footer"));

        Header(L("settings.batch"));
        var pickBtn = new Button { Content = L("settings.batch.pick") };
        pickBtn.Click += (_, _) => _ = PickBatch();
        var batchOptions = new SettingsExpander
        {
            Header = _batchName ?? L("settings.batch.pick"),
            Description = _batchName != null ? L("mac.batch.count", _batchCount) : L("mac.batch.drop.detail"),
            HeaderIcon = Icon(_batchName != null ? "\uE8A5" : ""),
            Content = pickBtn,
            IsExpanded = _batchOptionsExpanded,
        };
        batchOptions.Expanded += (_, _) => _batchOptionsExpanded = true;
        batchOptions.Collapsed += (_, _) => _batchOptionsExpanded = false;
        batchOptions.Items.Add(new SettingsCard { Header = L("settings.batch.posts"), HeaderIcon = Icon(""), Content = new TextBlock { Text = _batchPath == null ? "—" : _batchCount.ToString() } });
        batchOptions.Items.Add(new SettingsCard { Header = L("settings.batch.concurrency"), Description = L("mac.batch.concurrency.detail"), HeaderIcon = Icon(""), Content = Stepper(D.Concurrency.ToString(), D.Concurrency > 1 ? () => { D.Concurrency--; Build(); } : null, D.Concurrency < 16 ? () => { D.Concurrency++; Build(); } : null) });
        batchOptions.Items.Add(new SettingsCard
        {
            Header = L("settings.batch.interval"),
            Description = L("mac.batch.interval.detail"),
            HeaderIcon = Icon(""),
            Content = Stepper(L("settings.batch.seconds", D.IntervalMs / 1000.0),
                D.IntervalMs > 0 ? () => { D.IntervalMs = Math.Clamp(D.IntervalMs - 250, 0, 10000); Build(); } : null,
                D.IntervalMs < 10000 ? () => { D.IntervalMs = Math.Clamp(D.IntervalMs + 250, 0, 10000); Build(); } : null),
        });
        Add(batchOptions);
        var batch = Btn(L("settings.batch.start"), () => _ = StartBatch(), accent: true);
        batch.IsEnabled = _batchCount > 0;
        Card(L("settings.batch.start"), null, "", batch);

        CookieSection();
    }

    static Button Btn(string text, Action click, bool accent = false)
    {
        var b = new Button { Content = text };
        if (accent) b.Style = (Style)Application.Current.Resources["AccentButtonStyle"];
        b.Click += (_, _) => click();
        return b;
    }

    static StackPanel Stepper(string value, Action? minus, Action? plus)
    {
        var p = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        p.Children.Add(new TextBlock { Text = value, VerticalAlignment = VerticalAlignment.Center, MinWidth = 40, TextAlignment = TextAlignment.Right });
        var m = new Button { Content = new FontIcon { Glyph = "", FontSize = 12 }, IsEnabled = minus != null };
        m.Click += (_, _) => minus?.Invoke();
        var pl = new Button { Content = new FontIcon { Glyph = "", FontSize = 12 }, IsEnabled = plus != null };
        pl.Click += (_, _) => plus?.Invoke();
        p.Children.Add(m);
        p.Children.Add(pl);
        return p;
    }

    async Task PickBatch()
    {
        var path = await Pickers.OpenFile(W, ".json");
        if (path == null) return;
        try
        {
            var urls = await TlCore.Run(() => TlCore.BookmarkUrls(path));
            _batchPath = path;
            _batchName = Path.GetFileName(path);
            _batchCount = urls.Count;
            Build();
        }
        catch { Dialogs.Toast(W, L("settings.links.unrecognized")); }
    }

    async Task StartBatch()
    {
        if (_batchPath is not { } path) return;
        await Run(async () =>
        {
            await D.ImportBookmarks(path);
            await D.Start();
            _batchPath = _batchName = null;
            _batchCount = 0;
            Build();
        });
    }

    /// Multi-account X cookies (all equal, synced across devices), edited in place as in the iOS
    /// app: each account and 添加账号 Cookie is a row that opens its editor under it; one at a time.
    void CookieSection()
    {
        Header(L("settings.cookie.header"));
        List<CookieAccount> accounts;
        try { accounts = TlCore.CookiesList(); } catch { accounts = []; }
        // removed meanwhile (on another device): its editor goes with it
        if (_cookieDraft?.Account is { } open && !accounts.Any(a => a.Id == open.Id)) CloseCookieEditor();
        var adding = _cookieDraft != null && _cookieDraft.Account == null;

        if (accounts.Count == 0 && !adding) Card(L("cookie.noneAdded"), null, "");
        foreach (var acc in accounts)
            Add(CookieRow(DisplayName(acc), DetailLine(acc), Icon("\uE8D7"), acc, _cookieDraft?.Account?.Id == acc.Id));
        Add(CookieRow(L("cookie.add"), null, Icon("\uE710"), null, adding));
        Footer(L("cookie.multi.footer"));
    }

    /// A row that opens [account]'s editor (null: a new one) under it.
    SettingsExpander CookieRow(string header, string? description, IconElement icon, CookieAccount? account, bool open)
    {
        var ex = new SettingsExpander { Header = header, Description = description, HeaderIcon = icon, IsExpanded = open };
        if (open && _cookieDraft != null)
        {
            var card = new SettingsCard { ContentAlignment = ContentAlignment.Vertical, HorizontalContentAlignment = HorizontalAlignment.Stretch };
            card.Content = Detach.From(_cookieDraft);
            Detach.Owned(card, _cookieDraft);
            ex.Items.Add(card);
        }
        // (after IsExpanded is set: only the user's opening and closing count)
        ex.Expanded += (_, _) => DispatcherQueue.TryEnqueue(() => OpenCookieEditor(account));
        ex.Collapsed += (_, _) => DispatcherQueue.TryEnqueue(() =>
        {
            if (_cookieDraft != null && _cookieDraft.Account?.Id == account?.Id) { CloseCookieEditor(); Build(); }
        });
        return ex;
    }

    /// Opens [account]'s editor (null: a new one), closing any other.
    void OpenCookieEditor(CookieAccount? account)
    {
        if (_cookieDraft != null && _cookieDraft.Account?.Id == account?.Id) return;
        CloseCookieEditor();
        CookieEditor? editor = null;
        editor = new CookieEditor(account,
            changed: () => Build(),
            done: () => { if (_cookieDraft == editor) CloseCookieEditor(); Build(); },
            delete: account == null ? null : (Action)(() => _ = DeleteCookie(account)));
        _cookieDraft = editor;
        Build();
        editor.FocusFirstEmpty();
    }

    void CloseCookieEditor()
    {
        _cookieDraft?.Release();
        _cookieDraft = null;
    }

    async Task DeleteCookie(CookieAccount acc)
    {
        if (!await Dialogs.Confirm(W, L("cookie.delete.title", DisplayName(acc)), L("cookie.delete.message"), L("common.delete"), destructive: true)) return;
        try { TlCore.CookieDelete(acc.Id); }
        catch (Exception e) { await Dialogs.Alert(W, L("mac.deleteFailed"), e.Message); }
        CloseCookieEditor();
        Build();
    }

    static string DisplayName(CookieAccount a)
    {
        if (!string.IsNullOrWhiteSpace(a.Label)) return a.Label;
        if (!string.IsNullOrWhiteSpace(a.ScreenName)) return "@" + a.ScreenName;
        return L("cookie.unnamed");
    }

    static string DetailLine(CookieAccount a)
    {
        var parts = new List<string>();
        if (!string.IsNullOrWhiteSpace(a.ScreenName) && !string.IsNullOrWhiteSpace(a.Label))
            parts.Add("@" + a.ScreenName);
        parts.Add(a.AuthToken.Length > 4 ? "••••" + a.AuthToken[^4..] : "••••");
        return string.Join(" · ", parts);
    }

    /// The editor under an account's row or 添加账号 Cookie, as in the iOS app: the three fields, what
    /// the last check found (in place, not in a dialog), and a bar with 检查 Cookie on the left and
    /// 取消 (a new one) or 删除 (an account) and 保存 on the right. 保存 waits for both tokens.
    sealed partial class CookieEditor : StackPanel
    {
        public CookieAccount? Account { get; private set; }
        readonly TextBox _label;
        readonly TextBox _auth;
        readonly TextBox _ct0;
        readonly FontIcon _statusIcon = new() { FontSize = 16, VerticalAlignment = VerticalAlignment.Top, Margin = new Thickness(0, 2, 0, 0) };
        readonly TextBlock _statusText = new() { TextWrapping = TextWrapping.Wrap };
        readonly StackPanel _status;
        readonly Button _check;
        readonly TextBlock _checkText = new();
        readonly ProgressRing _checkRing = new() { IsActive = false, Width = 16, Height = 16, Visibility = Visibility.Collapsed };
        readonly FontIcon _checkIcon = new() { Glyph = "\uEA18", FontSize = 14 };
        readonly Button _secondary;
        readonly Button _save;
        readonly Action _changed;
        string? _screenName;
        bool _checking;
        (bool Ok, string Text)? _result;

        public bool HasFocus => _label.FocusState != FocusState.Unfocused
            || _auth.FocusState != FocusState.Unfocused
            || _ct0.FocusState != FocusState.Unfocused;

        public CookieEditor(CookieAccount? account, Action changed, Action done, Action? delete)
        {
            Account = account;
            _screenName = account?.ScreenName;
            _changed = changed;
            Spacing = 12;
            Padding = new Thickness(0, 4, 0, 4);
            var mono = new Microsoft.UI.Xaml.Media.FontFamily("Cascadia Mono, Consolas");
            _label = new TextBox { Header = L("cookie.label"), Text = account?.Label ?? "" };
            _auth = new TextBox { Header = "auth_token", Text = account?.AuthToken ?? "", FontFamily = mono };
            _ct0 = new TextBox { Header = "ct0", Text = account?.Ct0 ?? "", FontFamily = mono };
            TextBox[] fields = [_label, _auth, _ct0];
            for (var i = 0; i < fields.Length; i++)
            {
                var next = i + 1 < fields.Length ? fields[i + 1] : null;
                fields[i].KeyDown += (_, e) =>
                {
                    if (e.Key != Windows.System.VirtualKey.Enter) return;
                    e.Handled = true;
                    if (next != null) next.Focus(FocusState.Keyboard); else Save(done);
                };
                Children.Add(fields[i]);
            }
            foreach (var f in new[] { _auth, _ct0 })
                f.TextChanged += (_, _) =>
                {
                    // what was checked is not what is typed now
                    if (_result != null) { _result = null; _screenName = Account?.ScreenName; }
                    Update();
                };

            _status = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 10, Visibility = Visibility.Collapsed, Children = { _statusIcon, _statusText } };
            Children.Add(_status);

            // 检查 Cookie: a plain button, not the accent colour (that is 保存's)
            _check = new Button
            {
                Content = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6, Children = { _checkRing, _checkIcon, _checkText } },
            };
            _check.Click += (_, _) => _ = Check();
            _secondary = new Button { Content = delete == null ? L("common.cancel") : L("common.delete") };
            if (delete != null) _secondary.Foreground = (Microsoft.UI.Xaml.Media.Brush)Application.Current.Resources["SystemFillColorCriticalBrush"];
            _secondary.Click += (_, _) => (delete ?? done)();
            _save = new Button { Content = L("common.save"), Style = (Style)Application.Current.Resources["AccentButtonStyle"] };
            _save.Click += (_, _) => Save(done);

            var bar = new Grid { Margin = new Thickness(0, 6, 0, 0) };
            bar.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
            bar.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            bar.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
            var right = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8, Children = { _secondary, _save } };
            Grid.SetColumn(right, 2);
            bar.Children.Add(_check);
            bar.Children.Add(right);
            Children.Add(bar);
            Update();
        }

        (string Auth, string Ct0)? Tokens
        {
            get
            {
                var a = _auth.Text.Trim();
                var c = _ct0.Text.Trim();
                return a.Length == 0 || c.Length == 0 ? null : (a, c);
            }
        }

        void Update()
        {
            if (_result is { } r)
            {
                _statusIcon.Glyph = r.Ok ? "\uE73E" : "\uE7BA";
                _statusIcon.Foreground = (Microsoft.UI.Xaml.Media.Brush)Application.Current.Resources[r.Ok ? "SystemFillColorSuccessBrush" : "SystemFillColorCriticalBrush"];
                _statusText.Text = r.Text;
                _status.Visibility = Visibility.Visible;
            }
            else _status.Visibility = Visibility.Collapsed;
            _checkText.Text = _checking ? L("settings.cookie.checking") : L("settings.cookie.check");
            _checkRing.IsActive = _checking;
            _checkRing.Visibility = _checking ? Visibility.Visible : Visibility.Collapsed;
            _checkIcon.Visibility = _checking ? Visibility.Collapsed : Visibility.Visible;
            _check.IsEnabled = !_checking;
            _secondary.IsEnabled = !_checking;
            _save.IsEnabled = !_checking && Tokens != null;
        }

        async Task Check()
        {
            if (Tokens is not { } t) { await Dialogs.Alert(W, L("cookie.fillBoth"), null); return; }
            var (a, c) = t;
            _checking = true;
            _result = null;
            Update();
            // a network request of up to ~30 s: never on the UI thread
            CookieCheck r;
            try { r = await Task.Run(() => TlCore.CheckCookies(a, c)); }
            catch (Exception e) { r = new CookieCheck { Error = e.Message }; }
            _checking = false;
            if (r.Error == null && !string.IsNullOrWhiteSpace(r.ScreenName))
            {
                _screenName = r.ScreenName;
                _result = (true, L("cookie.signedIn", r.ScreenName));
                // a saved account learns whom it signs in as right away
                if (Account != null)
                {
                    try { Account = TlCore.CookieSave(Account.Id, _label.Text, a, c, _screenName); _changed(); } catch { }
                }
            }
            else
            {
                var detail = r.Error ?? r.Name;
                _result = (false, string.IsNullOrWhiteSpace(detail) ? L("cookie.invalid") : L("cookie.invalid") + "\n" + detail);
            }
            Update();
        }

        void Save(Action done)
        {
            if (Tokens is not { } t) { _ = Dialogs.Alert(W, L("cookie.fillBoth"), null); return; }
            var (a, c) = t;
            try
            {
                TlCore.CookieSave(Account?.Id, _label.Text, a, c, _screenName);
                Dialogs.Toast(W, L("settings.cookie.saved"));
                done();
            }
            catch (Exception e) { _ = Dialogs.Alert(W, L("settings.cookie.notSaved"), e.Message); }
        }

        /// The first empty field of a new one (the name of an account), once it is on screen.
        public void FocusFirstEmpty()
        {
            var target = Account == null ? (new[] { _label, _auth, _ct0 }.FirstOrDefault(f => f.Text.Length == 0) ?? _label) : _label;
            if (target.IsLoaded) target.Focus(FocusState.Programmatic);
            else
            {
                void OnLoaded(object s, RoutedEventArgs e) { target.Loaded -= OnLoaded; target.Focus(FocusState.Programmatic); }
                target.Loaded += OnLoaded;
            }
        }

        public void Release() => Detach.From(this);
    }

    // MARK: failed links

    // i18n-keys: download.reason.*
    static readonly HashSet<string> KnownReasons = ["private", "maybe_private", "needs_cookie", "cookie_rejected", "gone", "no_media", "rate_limited", "network", "bad_link"];
    static readonly HashSet<string> CookieReasons = ["private", "maybe_private", "needs_cookie", "cookie_rejected"];
    bool _allFailures;
    const int FirstFailures = 8;

    /// The links that failed (kept in the library until retried or deleted): why, what can be done
    /// (for a private post: the cookie of an account that can see it, under 账号 Cookie below), the
    /// link and the core's message, each retried or deleted on its own or all at once.
    void BuildFailures()
    {
        List<FailedLink> failures;
        try { failures = TlCore.DownloadFailures(); } catch { return; }
        if (failures.Count == 0) return;
        Header(L("download.failed.summary", failures.Count));
        var all = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        var retryAll = new Button { Content = L("download.failed.retryAll") };
        retryAll.Click += (_, _) => _ = Retry(null);
        var removeAll = new Button { Content = L("download.failed.removeAll") };
        var count = failures.Count;
        removeAll.Click += async (_, _) =>
        {
            if (await Dialogs.Confirm(W, L("download.failed.removeAll"), L("download.failed.removeAll.confirm", count), L("download.failed.removeAll"), destructive: true)) Remove(null);
        };
        all.Children.Add(retryAll);
        all.Children.Add(removeAll);
        Card(L("download.failed.title"), L("download.failed.footer"), "", all);
        var secondary = (Microsoft.UI.Xaml.Media.Brush)Application.Current.Resources["TextFillColorSecondaryBrush"];
        foreach (var f in _allFailures ? failures : failures.Take(FirstFailures).ToList())
        {
            var code = KnownReasons.Contains(f.Reason) ? f.Reason : "other";
            var when = DateTimeOffset.FromUnixTimeSeconds(f.At).ToLocalTime().ToString("yyyy-MM-dd HH:mm");
            var description = new StackPanel { Spacing = 2 };
            description.Children.Add(new TextBlock { Text = L($"download.reason.{code}.hint"), TextWrapping = TextWrapping.Wrap });
            description.Children.Add(new TextBlock { Text = f.Url, IsTextSelectionEnabled = true, TextTrimming = TextTrimming.CharacterEllipsis, Foreground = secondary });
            description.Children.Add(new TextBlock { Text = L("download.failed.details", f.Message) + " · " + when, IsTextSelectionEnabled = true, TextWrapping = TextWrapping.Wrap, Foreground = secondary });
            var url = f.Url;
            var retry = new Button { Content = L("download.failed.retry") };
            retry.Click += (_, _) => _ = Retry([url]);
            var more = new Button { Content = new FontIcon { Glyph = "", FontSize = 14 } };
            Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(more, L("grid.more"));
            var menu = new MenuFlyout();
            if (url.StartsWith("http", StringComparison.OrdinalIgnoreCase) && Uri.TryCreate(url, UriKind.Absolute, out var uri))
            {
                var open = new MenuFlyoutItem { Text = L("download.failed.openPost"), Icon = new FontIcon { Glyph = "" } };
                open.Click += (_, _) => _ = Windows.System.Launcher.LaunchUriAsync(uri);
                menu.Items.Add(open);
            }
            var copy = new MenuFlyoutItem { Text = L("download.failed.copyLink"), Icon = new FontIcon { Glyph = "" } };
            copy.Click += (_, _) =>
            {
                var data = new Windows.ApplicationModel.DataTransfer.DataPackage();
                data.SetText(url);
                Windows.ApplicationModel.DataTransfer.Clipboard.SetContent(data);
                Windows.ApplicationModel.DataTransfer.Clipboard.Flush();
            };
            menu.Items.Add(copy);
            menu.Items.Add(new MenuFlyoutSeparator());
            var delete = new MenuFlyoutItem { Text = L("download.failed.remove"), Icon = new FontIcon { Glyph = "" } };
            delete.Click += (_, _) => Remove([url]);
            menu.Items.Add(delete);
            more.Flyout = menu;
            var buttons = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
            buttons.Children.Add(retry);
            buttons.Children.Add(more);
            Add(new SettingsCard
            {
                Header = L($"download.reason.{code}"),
                Description = description,
                HeaderIcon = Icon(CookieReasons.Contains(code) ? "" : ""),
                Content = buttons,
            });
        }
        if (failures.Count > FirstFailures)
        {
            var toggle = new HyperlinkButton { Content = _allFailures ? L("download.failed.showLess") : L("download.failed.showAll", failures.Count) };
            toggle.Click += (_, _) => { _allFailures = !_allFailures; Build(); };
            Add(toggle);
        }
    }

    async Task Retry(IReadOnlyList<string>? urls)
    {
        try
        {
            var n = TlCore.RetryDownloads(urls, D.Concurrency, D.IntervalMs);
            if (urls == null || n > 1) Dialogs.Toast(W, L("download.failed.retried", n));
            await D.Poll();
        }
        catch (Exception e) { Dialogs.Toast(W, L("common.couldNotStartDownload") + ": " + e.Message); }
        Build();
    }

    void Remove(IReadOnlyList<string>? urls)
    {
        try { TlCore.ForgetDownloads(urls); }
        catch (Exception e) { Dialogs.Toast(W, e.Message); }
        Build();
    }
}
