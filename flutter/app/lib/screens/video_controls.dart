// The buttons of the video page and the viewer, and what a drag says it changes.
part of 'video_page.dart';

class _BarButton extends StatelessWidget {
  const _BarButton({super.key, required this.icon, this.color, this.tooltip, required this.onPressed});
  final IconData icon;
  final Color? color;
  final String? tooltip;
  final VoidCallback onPressed;
  @override
  Widget build(BuildContext context) => IconButton(
        color: color ?? Colors.white,
        iconSize: 20,
        visualDensity: VisualDensity.compact,
        constraints: const BoxConstraints(minWidth: 36, minHeight: 40),
        padding: EdgeInsets.zero,
        tooltip: tooltip,
        icon: Icon(icon),
        onPressed: onPressed,
      );
}

class _RoundButton extends StatelessWidget {
  const _RoundButton({super.key, required this.icon, required this.tooltip, required this.onPressed});
  final IconData icon;
  final String tooltip;
  final VoidCallback onPressed;
  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return IconButton(
      tooltip: tooltip,
      style: IconButton.styleFrom(
        backgroundColor: scheme.surfaceContainerHigh.withValues(alpha: 0.88),
        foregroundColor: scheme.onSurface,
        side: BorderSide(color: scheme.outlineVariant.withValues(alpha: 0.45)),
      ),
      icon: Icon(icon),
      onPressed: onPressed,
    );
  }
}

/// Top-centered Material 3 Expressive HUD reporting gesture feedback (speed, seek, brightness, volume, lock).
class _Hud extends StatelessWidget {
  const _Hud({required this.icon, this.text, this.level});
  final IconData icon;
  final String? text;
  final double? level;

  @override
  Widget build(BuildContext context) {
    final base = Theme.of(context).colorScheme;
    final scheme = base.brightness == Brightness.dark
        ? base
        : ColorScheme.fromSeed(seedColor: base.primary, brightness: Brightness.dark);
    final labelStyle = Theme.of(context).textTheme.labelLarge?.copyWith(
          color: scheme.onSurface,
          fontWeight: FontWeight.w600,
          letterSpacing: 0.1,
          fontFeatures: const [FontFeature.tabularFigures()],
        );
    return Material(
      key: const ValueKey('hud'),
      color: scheme.surfaceContainerHigh.withValues(alpha: 0.92),
      elevation: 6,
      shadowColor: Colors.black54,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: BorderSide(color: scheme.outlineVariant.withValues(alpha: 0.35)),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          Icon(icon, color: scheme.onSurface, size: 18),
          if (text != null) ...[const SizedBox(width: 8), Text(text!, style: labelStyle)],
          if (level != null) ...[
            const SizedBox(width: 12),
            SizedBox(
              width: 120,
              child: LinearProgressIndicator(
                value: level,
                color: scheme.primary,
                backgroundColor: scheme.surfaceContainerHighest,
                borderRadius: BorderRadius.circular(4),
                minHeight: 6,
              ),
            ),
          ],
        ]),
      ),
    );
  }
}

/// The viewers' tags button: a tag and how many the media has.
class ViewerTagsButton extends StatelessWidget {
  const ViewerTagsButton({super.key, required this.count, required this.open, required this.onPressed, this.color = Colors.white});
  final int count;
  final bool open;
  final Color color;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) => Tooltip(
        message: L('viewer.tags'),
        child: Semantics(
          button: true,
          expanded: open,
          label: L('format.labelValue', [L('viewer.tags'), '$count']),
          excludeSemantics: true,
          onTap: onPressed,
          child: InkResponse(
            onTap: onPressed,
            radius: 24,
            child: ConstrainedBox(
              constraints: const BoxConstraints(minWidth: 36, minHeight: 40),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 6),
                child: Row(mainAxisSize: MainAxisSize.min, mainAxisAlignment: MainAxisAlignment.center, children: [
                  Icon(open ? Icons.sell : Icons.sell_outlined, size: 20, color: color),
                  if (count > 0) ...[
                    const SizedBox(width: 4),
                    Text('$count', style: TextStyle(color: color, fontSize: 13, fontWeight: FontWeight.w600, fontFeatures: const [FontFeature.tabularFigures()])),
                  ],
                ]),
              ),
            ),
          ),
        ),
      );
}

/// The viewers' way back (photo and video alike): Material 3's back arrow in a tonal round
/// button, at the top left.
class ViewerBackButton extends StatelessWidget {
  const ViewerBackButton({super.key, required this.onPressed});
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) => IconButton.filledTonal(
        tooltip: L('viewer.close'),
        icon: const Icon(Icons.arrow_back),
        onPressed: onPressed,
      );
}
