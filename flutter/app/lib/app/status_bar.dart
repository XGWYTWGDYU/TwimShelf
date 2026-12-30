import 'package:flutter/services.dart';

/// The status bar's text over a ground of this brightness.
SystemUiOverlayStyle statusBarOver(Brightness ground) => SystemUiOverlayStyle(
      statusBarBrightness: ground,
      statusBarIconBrightness: ground == Brightness.dark ? Brightness.light : Brightness.dark,
    );
