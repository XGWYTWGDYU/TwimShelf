
import 'package:dynamic_color/dynamic_color.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'app/app_lock.dart';
import 'app/library.dart';
import 'app/prefs.dart';
import 'platform/apple_platform.dart';
import 'platform/quick_action.dart';
import 'screens/share_sheet_app.dart';
import 'app/shell.dart';
import 'app/status_bar.dart';
import 'l10n/app_locale.dart';
import 'l10n/l10n.dart';
import 'services/diagnostics.dart';
import 'platform/os.dart';
import 'widgets/menus.dart';

/// Android's share page, on its own see-through window over the app that shared.
@pragma('vm:entry-point')
Future<void> shareSheetMain(List<String> args) async {
  WidgetsFlutterBinding.ensureInitialized();
  Diagnostics.watch();
  await L10n.load();
  await Prefs.load();
  runApp(ShareSheetApp(id: args[0], root: args[1], theme: (b, system) => appTheme(b, system: system)));
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  Diagnostics.watch();
  await L10n.load();
  return _start();
}

Future<void> _start() async {
  await Prefs.load();
  AppLock.instance.start();
  ApplePlatform.instance.watch();
  // a platform that fails here only goes without the shortcut
  QuickAction.start().catchError((Object e) => Diagnostics.error('quick action', e));
  runApp(const TwimShelfApp());
}


/// Material 3 throughout, from the chosen colour (vivid rather than greyed surfaces), the
/// system's on Android 12+ when none is chosen.
ThemeData appTheme(Brightness b, {ColorScheme? system}) {
  final seed = Prefs.instance.seedColor;
  final scheme = seed == null && system != null
      ? system.harmonized()
      : schemeOf(seed == null ? defaultSeed : Color(seed), b);
  return ThemeData(
      useMaterial3: true,
      fontFamilyFallback: AppLocale.fontFallback,
      colorScheme: scheme,
      // MD3E floating pill toast: our own SnackBar on every platform (never Android system toast),
      // with a theme-colored tonal Undo button.
      snackBarTheme: SnackBarThemeData(
        behavior: SnackBarBehavior.floating,
        width: 420,
        elevation: 4,
        backgroundColor: scheme.inverseSurface,
        contentTextStyle: TextStyle(color: scheme.onInverseSurface, fontWeight: FontWeight.w500),
        actionTextColor: scheme.inversePrimary,
        actionBackgroundColor: scheme.inversePrimary.withValues(alpha: 0.16),
        shape: const StadiumBorder(),
      ),
      // Material 3 Expressive's shape scale: rounder menus (20), cards (20), sheets and
      // dialogs (28); menus open quickly and all at once
      popupMenuTheme: menuThemeOf(scheme),
      // dropdowns' menus too
      dropdownMenuTheme: DropdownMenuThemeData(menuStyle: MenuStyle(shape: WidgetStatePropertyAll(RoundedRectangleBorder(borderRadius: BorderRadius.circular(16))))),
      menuTheme: MenuThemeData(style: MenuStyle(shape: WidgetStatePropertyAll(RoundedRectangleBorder(borderRadius: BorderRadius.circular(16))))),
      cardTheme: CardThemeData(shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20))),
      dialogTheme: DialogThemeData(shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(28))),
      bottomSheetTheme: const BottomSheetThemeData(shape: RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(28)))),
      chipTheme: ChipThemeData(shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12))),
    );
}

/// A list ends where it ends: Android's overscroll stretches the page out of shape.
class _NoStretch extends MaterialScrollBehavior {
  const _NoStretch();
  @override
  Widget buildOverscrollIndicator(BuildContext context, Widget child, ScrollableDetails details) => child;
}

class TwimShelfApp extends StatefulWidget {
  const TwimShelfApp({super.key});

  @override
  State<TwimShelfApp> createState() => _TwimShelfAppState();
}

class _TwimShelfAppState extends State<TwimShelfApp> {
  late final Future<LibraryModel> _library = LibraryModel.open()
    ..catchError((Object e, StackTrace s) {
      Diagnostics.error('open', e, s);
      throw e;
    }).ignore();

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: Prefs.instance,
        builder: (context, _) => DynamicColorBuilder(
          // the wallpaper's colours on Android 12+ (only there: elsewhere the chosen colour)
          builder: (light, dark) => _app(OS.isAndroid ? light : null, OS.isAndroid ? dark : null),
        ),
      );

  Widget _app(ColorScheme? light, ColorScheme? dark) => MaterialApp(
        title: 'TwimShelf', // the product name, not translated
        theme: appTheme(Brightness.light, system: light),
        darkTheme: appTheme(Brightness.dark, system: dark),
        themeMode: const [ThemeMode.system, ThemeMode.light, ThemeMode.dark][Prefs.instance.brightness.clamp(0, 2)],
        debugShowCheckedModeBanner: false,
        scrollBehavior: const _NoStretch(),
        locale: AppLocale.current,
        supportedLocales: AppLocale.supported,
        localizationsDelegates: AppLocale.delegates,
        builder: (context, child) => AnnotatedRegion<SystemUiOverlayStyle>(
          value: statusBarOver(Theme.of(context).brightness),
          child: AppLockGate(lock: AppLock.instance, child: child!),
        ),
        home: FutureBuilder<LibraryModel>(
          future: _library,
          builder: (context, snap) {
            if (snap.hasError) {
              return Scaffold(body: Center(child: Text(L('app.openFailed'), textAlign: TextAlign.center)));
            }
            final lib = snap.data;
            if (lib == null) {
              return Scaffold(
                body: Center(child: Column(mainAxisSize: MainAxisSize.min, children: [
                  const CircularProgressIndicator(),
                  const SizedBox(height: 16),
                  Text(L('app.opening')),
                ])),
              );
            }
            return Shell(library: lib);
          },
        ),
      );
}
