import 'package:tl_core/tl_core.dart';

/// The post links in a text; websites, profile pages, credentials and non-web schemes are never
/// sent to the download flow (core/src/download/link.rs).
List<String> parseSharedPostLinks(String text) => Core.postLinks(text);
