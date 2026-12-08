import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tl_core/tl_core.dart';
import 'package:twimshelf/app/library.dart';
import 'package:twimshelf/app/prefs.dart';
import 'package:twimshelf/l10n/l10n.dart';
import 'package:twimshelf/platform/apple_platform.dart';
import 'package:twimshelf/screens/browse_page.dart';
import 'package:twimshelf/screens/search_page.dart';
import 'package:twimshelf/search/query.dart';

class _Library extends ChangeNotifier implements LibraryModel {
  _Library({this.items = const []});
  final List<FeedItem> items;
  @override
  final revision = 0;
  @override
  final shuffleRequest = ValueNotifier(0);
  @override
  final revealRequest = ValueNotifier<FeedItem?>(null);
  @override
  final filterRequest = ValueNotifier<FeedFilter?>(null);
  @override
  final searchRequest = ValueNotifier<List<String>?>(null);
  @override
  void search(List<String> keys) => searchRequest.value = keys;
  @override
  FolderOverview? folders;
  final requests = <FeedRequest>[];

  @override
  Future<List<FeedItem>> feed(FeedRequest request) async {
    requests.add(request);
    return items;
  }

  @override
  void dispose() {
    shuffleRequest.dispose();
    revealRequest.dispose();
    filterRequest.dispose();
    searchRequest.dispose();
    super.dispose();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    await L10n.load(locale: const Locale('zh', 'CN'));
    SharedPreferences.setMockInitialValues({});
    await Prefs.load();
  });

  List<FeedItem> photos(int n) => List.generate(
        n,
        (i) => FeedItem(media_id: 'm$i', post_id: 'p$i', ordinal: 0, kind: MediaKind.photo, path: '/nonexistent/$i.jpg', width: 400, height: 500),
      );

  Future<_Library> pump(WidgetTester t, Size window, Widget Function(_Library) page, {Size? display, List<FeedItem> items = const []}) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = window;
    t.view.display.size = display ?? window;
    t.view.display.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    addTearDown(t.view.display.reset);
    addTearDown(() => ApplePlatform.instance.windowControls.value = Rect.zero);
    final library = _Library(items: items);
    addTearDown(library.dispose);
    await t.pumpWidget(MaterialApp(theme: ThemeData(platform: TargetPlatform.iOS), home: page(library)));
    await t.pumpAndSettle();
    return library;
  }

  Future<_Library> pumpBrowse(WidgetTester t, Size window, {Size? display, List<FeedItem> items = const []}) =>
      pump(t, window, (l) => BrowsePage(library: l), display: display, items: items);

  const downloadBtn = ValueKey('quickDownload');
  const randomTab = ValueKey('homeTabRandom');
  const byTimeTab = ValueKey('homeTabByTime');

  testWidgets('the home: two tabs (random, by time) and one download button; no search or sort button of its own', (t) async {
    Prefs.instance.feedByAdded = false;
    await pumpBrowse(t, const Size(390, 750), items: photos(6));
    expect(find.byKey(randomTab), findsOneWidget);
    expect(find.byKey(byTimeTab), findsOneWidget);
    expect(find.text(L('home.tab.random')), findsOneWidget);
    expect(find.text(L('home.tab.byTime')), findsOneWidget);
    expect(find.byKey(downloadBtn), findsOneWidget);
    expect(find.byKey(const ValueKey('sortByAdded')), findsNothing);
    expect(find.byKey(const ValueKey('searchButton')), findsNothing);
    expect(find.byType(TextField), findsNothing);
    // the download button sits at the top right, on the tabs' row
    final download = t.getCenter(find.byKey(downloadBtn));
    final tabs = t.getCenter(find.byKey(randomTab));
    expect(download.dx, greaterThan(390 - 60));
    expect((download.dy - tabs.dy).abs(), lessThan(4));
  });

  testWidgets('swiping sideways goes from the random page to the time page and back; the choice is kept', (t) async {
    Prefs.instance.feedByAdded = false;
    final library = await pumpBrowse(t, const Size(390, 750), items: photos(6));
    final tabs = t.widget<TabBar>(find.byKey(const ValueKey('homeTabs')));
    expect(tabs.controller!.index, 0);
    expect(library.requests.every((r) => !r.newest_first), isTrue, reason: 'the random page loads first');

    await t.fling(find.byKey(const ValueKey('homePages')), const Offset(-300, 0), 1000);
    await t.pumpAndSettle();
    expect(tabs.controller!.index, 1);
    expect(Prefs.instance.feedByAdded, isTrue);
    expect(library.requests.any((r) => r.newest_first), isTrue, reason: 'the time page asks for the newest first');

    await t.fling(find.byKey(const ValueKey('homePages')), const Offset(300, 0), 1000);
    await t.pumpAndSettle();
    expect(tabs.controller!.index, 0);
    expect(Prefs.instance.feedByAdded, isFalse);

    await t.tap(find.byKey(byTimeTab));
    await t.pumpAndSettle();
    expect(tabs.controller!.index, 1);
    expect(Prefs.instance.feedByAdded, isTrue);
    Prefs.instance.feedByAdded = false;
  });

  testWidgets('the home opens on the order last chosen', (t) async {
    Prefs.instance.feedByAdded = true;
    await pumpBrowse(t, const Size(390, 750));
    expect(t.widget<TabBar>(find.byKey(const ValueKey('homeTabs'))).controller!.index, 1);
    Prefs.instance.feedByAdded = false;
  });

  testWidgets('tablet widths keep the tabs and the download button', (t) async {
    await pumpBrowse(t, const Size(1100, 760), items: photos(6));
    expect(find.byKey(randomTab), findsOneWidget);
    expect(find.byKey(downloadBtn), findsOneWidget);
    t.view.physicalSize = const Size(790, 570);
    await t.pumpAndSettle();
    expect(find.byKey(byTimeTab), findsOneWidget);
    expect(find.byKey(downloadBtn), findsOneWidget);
  });

  testWidgets('nothing is frosted behind the bar, at the top or scrolled', (t) async {
    await pumpBrowse(t, const Size(390, 750), items: photos(12));
    expect(find.byType(BackdropFilter), findsNothing);
    await t.drag(find.byType(CustomScrollView).first, const Offset(0, -300));
    await t.pumpAndSettle();
    expect(find.byType(BackdropFilter), findsNothing);
    expect(find.byKey(downloadBtn), findsOneWidget);
  });

  testWidgets('the tabs and the download button clear iPadOS 26+ window controls', (t) async {
    ApplePlatform.instance.windowControls.value = const Rect.fromLTWH(0, 0, 80, 52);
    await pump(t, const Size(700, 760), (l) => MediaQuery(
          data: const MediaQueryData(size: Size(700, 760), padding: EdgeInsets.only(top: 52)),
          child: BrowsePage(library: l),
        ), display: const Size(1180, 820));
    expect(t.getTopLeft(find.byKey(downloadBtn)).dy, greaterThanOrEqualTo(52));
    expect(t.getTopLeft(find.byKey(randomTab)).dy, greaterThanOrEqualTo(52));
  });

  testWidgets('Material 3 search: no search button; ← and the results bar lead to the results', (t) async {
    await pump(t, const Size(390, 750), (l) => SearchPage(library: l), items: photos(3));
    const back = ValueKey('searchBack');
    const bar = ValueKey('searchResultsBar');
    expect(find.byKey(const ValueKey('searchGo')), findsNothing, reason: 'one magnifying glass, the field\'s');
    await t.tap(find.byType(TextField));
    await t.pump();
    expect(find.byKey(back), findsOneWidget, reason: 'editing: the magnifying glass becomes ←');
    expect(find.byKey(bar), findsNothing, reason: 'nothing searched for yet');
    await t.enterText(find.byType(TextField), 'cat');
    await t.pumpAndSettle();
    expect(find.byKey(const ValueKey('searchGo')), findsNothing);
    expect(find.byKey(bar), findsOneWidget, reason: 'the tonal 查看 N 条结果 bar above the suggestions');
    expect(find.byKey(const ValueKey('searchResults')), findsNothing, reason: 'the suggestions while typing');
    await t.tap(find.byKey(bar));
    await t.pumpAndSettle();
    expect(find.byKey(back), findsNothing, reason: 'the field is left: its magnifying glass again');
    expect(find.byKey(const ValueKey('searchResults')), findsOneWidget);
    expect(t.widget<TextField>(find.byType(TextField)).controller!.text, contains('cat'));
  });

  testWidgets('the search page: the field, nothing searched yet, then the cards of a search sent to it', (t) async {
    final library = await pump(t, const Size(390, 750), (l) => SearchPage(library: l), items: photos(3));
    expect(find.byType(TextField), findsOneWidget);
    // nothing searched yet: the filter sections, no cards (the empty-state text is gone)
    expect(find.byKey(const ValueKey('searchResults')), findsNothing);

    library.search([TokenQuery.termKey('cat')]);
    await t.pumpAndSettle();
    expect(library.searchRequest.value, isNull, reason: 'taken by the page');
    // a word goes into the field's text, not a capsule
    expect(find.byKey(ValueKey('capsule-${TokenQuery.termKey('cat')}')), findsNothing);
    expect(t.widget<TextField>(find.byType(TextField)).controller!.text, contains('cat'));
    expect(find.byKey(const ValueKey('searchResults')), findsOneWidget);
    expect(find.byKey(const ValueKey('searchExport')), findsOneWidget);

    // a filter (在浏览中查看) takes the search's place
    library.filterRequest.value = FeedFilter(favorite_only: true);
    await t.pumpAndSettle();
    expect(t.widget<TextField>(find.byType(TextField)).controller!.text, isNot(contains('cat')));
    expect(find.byKey(ValueKey('capsule-${SearchKeyword.favorite.key}')), findsOneWidget);
    expect(library.requests.last.filter.favorite_only, isTrue);
  });
}
