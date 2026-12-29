// The post over the bottom of the viewer: its text, and where the media is among its own.
part of 'viewer_page.dart';

/// The post: the author, the text cut to three lines (a tap opens all of it and closes it again).
/// It draws no shade of its own: it sits in the viewer's or the player's.
class _Caption extends StatefulWidget {
  const _Caption({
    super.key,
    required this.item,
    this.trailingInset = 16,
    this.bottomInset = 12,
    this.showScrim = true,
    this.onExpandedChanged,
    this.header,
  });
  final FeedItem item;
  /// Above the author and the text: the post's strip (shown even when the post has no text).
  final Widget? header;
  final double trailingInset;
  final double bottomInset;
  final bool showScrim;
  final void Function(BuildContext? context, bool open)? onExpandedChanged;

  @override
  State<_Caption> createState() => _CaptionState();
}

class _CaptionState extends State<_Caption> {
  bool _open = false;

  void _toggle([bool? next]) {
    final open = next ?? !_open;
    if (open == _open) return;
    setState(() => _open = open);
    widget.onExpandedChanged?.call(context, open);
  }

  @override
  void dispose() {
    if (_open) widget.onExpandedChanged?.call(context, false);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final i = widget.item;
    final h = MediaQuery.sizeOf(context).height;
    final pad = MediaQuery.paddingOf(context);
    final author = [if (i.author_name != null) i.author_name!, if (i.screen_name != null) '@${i.screen_name}'].join('  ');
    const shadow = [Shadow(color: Color(0x73000000), blurRadius: 4, offset: Offset(0, 1))];
    const textStyle = TextStyle(color: Colors.white, fontSize: 14.5, height: 1.35, shadows: shadow);
    return DecoratedBox(
      decoration: widget.showScrim
          ? const BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                stops: [0.0, 0.38, 1.0],
                colors: [Color(0x00000000), Color(0x38000000), Color(0x7A000000)],
              ),
            )
          : const BoxDecoration(),
      child: Padding(
        padding: EdgeInsets.fromLTRB(
          widget.showScrim ? 16 + pad.left : 0,
          widget.showScrim ? 56 : 0,
          widget.showScrim ? widget.trailingInset + pad.right : 0,
          widget.bottomInset,
        ),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
          if (widget.header != null) ...[widget.header!, if (_ViewerPageState._hasCaption(i)) const SizedBox(height: 10)],
          if (_ViewerPageState._hasCaption(i)) Align(
          alignment: AlignmentDirectional.centerStart,
          child: GestureDetector(
            key: const ValueKey('postCaption'),
            behavior: HitTestBehavior.opaque,
            onTap: _toggle,
            child: ConstrainedBox(
              constraints: BoxConstraints(maxWidth: 680, maxHeight: _open ? h * 0.45 : double.infinity),
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
                if (author.isNotEmpty)
                  Text(author, style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w600, fontSize: 14, shadows: shadow)),
                if ((i.text ?? '').isNotEmpty) ...[
                  if (author.isNotEmpty) const SizedBox(height: 3),
                  Flexible(
                    child: _open
                        ? SingleChildScrollView(child: SelectableText(contextMenuBuilder: appTextMenu, i.text!, style: textStyle))
                        : Text(i.text!, maxLines: 3, overflow: TextOverflow.ellipsis, style: textStyle),
                  ),
                ],
                if (_open)
                  TextButton(
                    style: TextButton.styleFrom(foregroundColor: Colors.white70, padding: EdgeInsets.zero, minimumSize: Size.zero, tapTargetSize: MaterialTapTargetSize.shrinkWrap),
                    onPressed: () => _toggle(false),
                    child: Text(L('caption.less')),
                  ),
              ]),
            ),
          ),
        ),
        ]),
      ),
    );
  }
}

/// Above a post's text in the viewer: where the media on screen is among its post's. A post of
/// photos only shows them as small squares (tap one, or hold the row and slide along it, to go
/// to it); a post that also has videos shows a dot for each.
class _PostStrip extends StatelessWidget {
  const _PostStrip({super.key, required this.library, required this.items, required this.current, required this.onSelect});
  final LibraryModel library;
  final List<FeedItem> items;
  final int current;
  final void Function(int index) onSelect;

  static const double side = 40;
  static const double gap = 6;
  /// More squares than this would not fit a phone's width: dots instead.
  static const int maxThumbs = 7;

  bool get _thumbs => items.length <= maxThumbs && items.every((m) => m.kind == MediaKind.photo);

  void _pick(double x) {
    final i = ((x + gap / 2) / (side + gap)).floor().clamp(0, items.length - 1);
    if (i != current) {
      HapticFeedback.selectionClick();
      onSelect(i);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Semantics(
      key: const ValueKey('photoCounter'),
      label: '${current + 1} / ${items.length}',
      onIncrease: current < items.length - 1 ? () => onSelect(current + 1) : null,
      onDecrease: current > 0 ? () => onSelect(current - 1) : null,
      excludeSemantics: true,
      child: _thumbs ? _thumbRow() : _dotRow(),
    );
  }

  Widget _dotRow() => Row(mainAxisSize: MainAxisSize.min, children: [
        for (var i = 0; i < items.length; i++)
          GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: i == current ? null : () => onSelect(i),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 3.5, vertical: 8),
              child: AnimatedContainer(
                duration: const Duration(milliseconds: 150),
                width: 7,
                height: 7,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: Colors.white.withValues(alpha: i == current ? 1 : 0.4),
                  boxShadow: const [BoxShadow(color: Color(0x66000000), blurRadius: 2, offset: Offset(0, 1))],
                ),
              ),
            ),
          ),
      ]);

  Widget _thumbRow() => GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTapDown: (d) => _pick(d.localPosition.dx),
        onHorizontalDragStart: (d) => _pick(d.localPosition.dx),
        onHorizontalDragUpdate: (d) => _pick(d.localPosition.dx),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          for (var i = 0; i < items.length; i++) ...[
            if (i > 0) const SizedBox(width: gap),
            _thumb(items[i], i == current),
          ],
        ]),
      );

  Widget _thumb(FeedItem m, bool selected) {
    final peek = library.thumbsIfReady?.peek(m.media_id);
    final path = OffloadSupport.viewPath(m.media_id)?.path ?? m.path;
    return AnimatedOpacity(
      duration: const Duration(milliseconds: 120),
      opacity: selected ? 1 : 0.6,
      child: Container(
        width: side,
        height: side,
        foregroundDecoration: BoxDecoration(
          borderRadius: BorderRadius.circular(6),
          border: selected ? Border.all(color: Colors.white, width: 2) : null,
        ),
        decoration: BoxDecoration(color: Colors.white.withValues(alpha: 0.18), borderRadius: BorderRadius.circular(6)),
        clipBehavior: Clip.antiAlias,
        child: peek != null
            ? RawImage(image: peek, fit: BoxFit.cover)
            : Image(image: mediaImage(path, cacheWidth: 160, maxSide: 4096), fit: BoxFit.cover, gaplessPlayback: true, errorBuilder: (_, _, _) => const SizedBox()),
      ),
    );
  }
}
