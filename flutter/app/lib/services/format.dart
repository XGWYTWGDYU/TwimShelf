/// A size as systems show it: decimal units (1 GB = 10^9 bytes), one decimal below ten.
String formatBytes(int bytes) {
  const units = ['B', 'KB', 'MB', 'GB', 'TB']; // i18n-exempt: unit symbols
  var v = bytes.toDouble();
  var u = 0;
  while (v >= 1000 && u < units.length - 1) {
    v /= 1000;
    u++;
  }
  return '${u == 0 ? v.toStringAsFixed(0) : v.toStringAsFixed(v < 10 ? 1 : 0)} ${units[u]}';
}
