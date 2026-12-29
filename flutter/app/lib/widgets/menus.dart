import 'package:flutter/material.dart';

import '../actions/media_actions.dart' show menuAnimation;

const _menuRadius = 20.0, _menuPadding = 6.0;

/// Every menu's look: round corners, and rows whose highlight is round with them.
PopupMenuThemeData menuThemeOf(ColorScheme scheme) => PopupMenuThemeData(
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(_menuRadius)),
      menuPadding: const EdgeInsets.all(_menuPadding),
      color: scheme.surfaceContainer,
      elevation: 3,
    );

/// `showMenu`, cut to the menu's round corners: a long one scrolled its rows over them.
Future<T?> showAppMenu<T>({
  required BuildContext context,
  required RelativeRect position,
  required List<PopupMenuEntry<T>> items,
  BoxConstraints? constraints,
}) =>
    showMenu<T>(
      context: context,
      position: position,
      items: items,
      constraints: constraints,
      popUpAnimationStyle: menuAnimation,
      clipBehavior: Clip.antiAlias,
    );

/// A row of a menu. Flutter's own lights up as a square block under the finger.
class MenuEntry<T> extends PopupMenuItem<T> {
  const MenuEntry({super.key, super.value, super.enabled, super.height, super.child});

  /// One of a few to choose from, with a check at the chosen one.
  MenuEntry.checked({super.key, super.value, super.height, required bool checked, required Widget child})
      : super(
          child: Row(children: [
            SizedBox(width: 32, child: checked ? Builder(builder: (context) => Icon(Icons.done, size: 20, color: Theme.of(context).colorScheme.onSurface)) : null),
            Flexible(child: child),
          ]),
        );

  @override
  PopupMenuItemState<T, MenuEntry<T>> createState() => _MenuEntryState<T>();
}

class _MenuEntryState<T> extends PopupMenuItemState<T, MenuEntry<T>> {
  // (the row's highlight is drawn on the Material around it: this one has the row's shape)
  @override
  Widget build(BuildContext context) => Material(
        type: MaterialType.transparency,
        clipBehavior: Clip.antiAlias,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(_menuRadius - _menuPadding)),
        child: super.build(context),
      );
}
