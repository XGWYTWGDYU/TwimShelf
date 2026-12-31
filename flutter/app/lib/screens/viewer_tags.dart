import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:tl_core/tl_core.dart';

import '../actions/tag_picker.dart';
import '../app/library.dart';
import '../l10n/l10n.dart';
import '../widgets/text_menu.dart';

/// The post's media are not turned while its tags are open: the tags belong to the one on screen.
bool canTurnPages({required bool tagsOpen}) => !tagsOpen;

/// On a tablet the tags are a card in the middle; on a phone they come up from the bottom.
bool tagsInTheMiddle(Size screen) => screen.shortestSide >= 600;

/// The card in the middle of a tablet.
const tagsCard = Size(480, 560);

/// Half of the screen, and never less than a few tags need (a phone held sideways: nearly all).
double tagsHeightFor(double screen) => math.min(screen - 24, math.max(360, (screen * 0.5).roundToDouble()));

/// The viewer's tags over its media, sliding in and out; the media stays where it is, darker. From
/// the bottom they can be pulled up to nearly the whole screen and swept down, and they stand on
/// the keyboard while one is typed. A tap beside them closes them.
class ViewerTagsPlace extends StatefulWidget {
  const ViewerTagsPlace({super.key, required this.open, required this.slide, required this.onClose, required this.child});
  final bool open;
  final Duration slide;
  final VoidCallback onClose;
  final Widget child;

  @override
  State<ViewerTagsPlace> createState() => _ViewerTagsPlaceState();
}

class _ViewerTagsPlaceState extends State<ViewerTagsPlace> {
  /// How far a finger has moved the sheet's top down (less than 0: up) from where it rests.
  double _down = 0;
  bool _dragging = false;
  /// Let go, on its way to one of its two heights.
  bool _settling = false;
  /// Pulled up to nearly the whole screen.
  bool _tall = false;
  /// They are made when they open and go once they have slid away.
  late bool _there = widget.open;

  @override
  void didUpdateWidget(ViewerTagsPlace old) {
    super.didUpdateWidget(old);
    if (widget.open && !old.open) {
      _there = true;
      _tall = false;
      _down = 0;
    }
    if (!widget.open && widget.slide == Duration.zero) _there = false;
  }

  void _letGo(double velocity, double half, double whole) {
    final height = (_tall ? whole : half) - _down;
    final close = _tall ? height < half * 0.7 : velocity > 500 || height < half * 0.7;
    setState(() {
      _dragging = false;
      if (close) return;
      _settling = true;
      _tall = velocity < -500 || (velocity <= 500 && height > (half + whole) / 2);
      _down = 0;
    });
    if (close) widget.onClose();
  }

  @override
  Widget build(BuildContext context) {
    if (!_there) return const SizedBox.shrink();
    final scheme = Theme.of(context).colorScheme;
    final mq = MediaQuery.of(context);
    final middle = tagsInTheMiddle(mq.size);
    final keys = mq.viewInsets.bottom;
    final body = Material(
      key: const ValueKey('viewerTagsPanel'),
      color: scheme.surfaceContainerLow,
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(borderRadius: middle ? BorderRadius.circular(28) : const BorderRadius.vertical(top: Radius.circular(28))),
      child: middle
          ? widget.child
          : Padding(
              padding: EdgeInsets.only(left: mq.padding.left, right: mq.padding.right, bottom: keys > 0 ? 0 : mq.padding.bottom),
              child: Column(children: [
                Container(
                  width: 32,
                  height: 4,
                  margin: const EdgeInsets.only(top: 10),
                  decoration: BoxDecoration(color: scheme.onSurfaceVariant.withValues(alpha: 0.4), borderRadius: BorderRadius.circular(2)),
                ),
                Expanded(child: widget.child),
              ]),
            ),
    );
    final whole = mq.size.height - mq.padding.top - 8;
    final half = math.min(tagsHeightFor(mq.size.height), whole);
    // it opens from outside the screen
    return Positioned.fill(
      child: TweenAnimationBuilder<double>(
        tween: Tween(begin: widget.slide == Duration.zero ? 1 : 0, end: widget.open ? 1 : 0),
        duration: widget.slide,
        curve: Curves.easeOutCubic,
        onEnd: () {
          if (!widget.open && mounted) setState(() => _there = false);
        },
        child: body,
        builder: (context, shown, child) => Stack(children: [
          Positioned.fill(
            child: IgnorePointer(
              ignoring: !widget.open,
              child: Semantics(
                button: true,
                label: L('viewer.tags.close'),
                child: GestureDetector(
                  key: const ValueKey('viewerTagsBarrier'),
                  behavior: HitTestBehavior.opaque,
                  excludeFromSemantics: true,
                  onTap: widget.onClose,
                  // (a sweep beside them is not the viewer's)
                  onPanStart: (_) {},
                  child: ColoredBox(color: Colors.black.withValues(alpha: 0.4 * shown)),
                ),
              ),
            ),
          ),
          if (middle)
            Positioned.fill(
              top: mq.padding.top + 8,
              bottom: math.max(mq.padding.bottom, keys) + 8,
              child: Center(
                child: Transform.translate(
                  offset: Offset(0, mq.size.height * (1 - shown)),
                  child: SizedBox.fromSize(size: tagsCard, child: child),
                ),
              ),
            )
          else
            AnimatedPositioned(
              // (with a finger and with the keyboard at once)
              duration: _settling ? widget.slide : Duration.zero,
              onEnd: () => _settling = false,
              curve: Curves.easeOutCubic,
              left: 0,
              right: 0,
              height: _heightNow(half, whole, keys),
              bottom: keys - math.max(0, _tall ? _down - (whole - half) : _down) * shown - _heightNow(half, whole, keys) * (1 - shown),
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onVerticalDragStart: (_) {
                  _dragging = true;
                  _settling = false;
                },
                onVerticalDragUpdate: (d) => setState(() => _down = math.max(_tall ? 0 : half - whole, _down + d.delta.dy)),
                onVerticalDragEnd: (d) => _letGo(d.velocity.pixelsPerSecond.dy, half, whole),
                onVerticalDragCancel: () {
                  if (_dragging) _letGo(0, half, whole);
                },
                child: child,
              ),
            ),
        ]),
      ),
    );
  }

  /// Never less than half: further down it goes off the screen as it is.
  double _heightNow(double half, double whole, double keys) => math.min(math.max(half, (_tall ? whole : half) - _down), whole - keys);
}

/// The tags of the media on screen: adding (to it or to its whole post), approving the AI's,
/// removing, and taking the last steps back.
class ViewerTags extends StatefulWidget {
  const ViewerTags({super.key, required this.library, required this.item, required this.tags, required this.onChanged, required this.onClose});
  final LibraryModel library;
  final FeedItem item;
  final List<TagView> tags;
  /// The tags of the post's media, as they are after a change.
  final ValueChanged<Map<String, List<TagView>>> onChanged;
  final VoidCallback onClose;

  @override
  State<ViewerTags> createState() => _ViewerTagsState();
}

class _ViewerTagsState extends State<ViewerTags> {
  TagAdder? _adder;
  final _field = TextEditingController();
  final _typing = FocusNode();
  final _undo = <(String, VoidCallback)>[];
  bool _failed = false;

  static bool _isAI(TagView t) => t.origin & 2 != 0;
  static bool _isUser(TagView t) => t.origin & 1 != 0;

  @override
  void initState() {
    super.initState();
    widget.library.addListener(_read);
    _load();
  }

  Future<void> _load() async {
    try {
      final all = await coreRunAsync(Core.allTags);
      if (!mounted) return;
      final scope = Core.postScope(widget.item.post_id);
      setState(() => _adder = TagAdder(media: widget.item, scope: scope, all: all)..query = _field.text);
    } catch (_) {
      // (its tags still show; adding says what is wrong)
    }
  }

  @override
  void dispose() {
    widget.library.removeListener(_read);
    _field.dispose();
    _typing.dispose();
    super.dispose();
  }

  /// The tags may have changed, here or elsewhere (an AI at work).
  void _read() {
    if (!mounted) return;
    try {
      _adder?.refresh();
      widget.onChanged({
        for (final id in {widget.item.media_id, ...?_adder?.scope.ids}) id: Core.mediaTagViews(id),
      });
    } catch (_) {}
  }

  void _change(VoidCallback write) {
    try {
      write();
      _failed = false;
    } catch (_) {
      _failed = true;
    }
    if (!mounted) return;
    setState(() {});
    _read();
    widget.library.refresh();
  }

  void _add(String label) {
    final adder = _adder;
    if (adder == null) return setState(() => _failed = true);
    _change(() {
      final added = adder.add(label);
      if (added != null) _undo.add((L('tag.added', [added]), () => adder.undo(added)));
      _field.clear();
      adder.query = '';
    });
  }

  void _approve(List<TagView> list) => _change(() {
        for (final t in list) {
          Core.addTag(t.label, widget.item.media_id);
        }
      });

  void _remove(TagView t) {
    final id = widget.item.media_id;
    _change(() {
      Core.removeTag(t.label, id);
      _undo.add((
        L('tag.deleted', [t.label]),
        () {
          // the same origin back (yours, AI, or approved)
          if (_isAI(t)) Core.addTag(t.label, id, ai: true);
          if (_isUser(t)) Core.addTag(t.label, id);
        },
      ));
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final pending = widget.tags.where((t) => _isAI(t) && !_isUser(t)).toList();
    final mine = widget.tags.where(_isUser).toList();
    final adder = _adder;
    final typed = adder?.typed ?? '';
    return CallbackShortcuts(
      bindings: {const SingleActivator(LogicalKeyboardKey.escape): widget.onClose},
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 8, 8, 4),
          child: Row(children: [
            Expanded(child: Text(L('viewer.tags'), style: theme.textTheme.titleMedium)),
            IconButton(key: const ValueKey('viewerTagsClose'), tooltip: L('viewer.tags.close'), icon: const Icon(Icons.close, size: 20), onPressed: widget.onClose),
          ]),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: TextField(
            key: const ValueKey('viewerTagField'),
            contextMenuBuilder: appTextMenu,
            controller: _field,
            focusNode: _typing,
            autocorrect: false,
            textInputAction: TextInputAction.done,
            decoration: InputDecoration(
              isDense: true,
              prefixIcon: const Icon(Icons.add, size: 20),
              hintText: L('card.addTag'),
              filled: true,
              border: const OutlineInputBorder(borderSide: BorderSide.none, borderRadius: BorderRadius.all(Radius.circular(12))),
            ),
            onChanged: (v) => setState(() => _adder?.query = v),
            // (the keyboard stays: another can be typed at once)
            onEditingComplete: () {},
            onSubmitted: (v) {
              if (TagAdder.clean(v).isEmpty) {
                _typing.unfocus();
              } else {
                _add(v);
              }
            },
          ),
        ),
        if (_failed) Padding(padding: const EdgeInsets.fromLTRB(20, 6, 20, 0), child: Text(L('tagPicker.error'), style: TextStyle(color: scheme.error))),
        if (adder != null && !adder.loose && adder.scope.ids.length > 1)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 10, 16, 0),
            child: SegmentedButton<bool>(
              key: const ValueKey('viewerTagScope'),
              showSelectedIcon: false,
              style: const ButtonStyle(visualDensity: VisualDensity.compact, padding: WidgetStatePropertyAll(EdgeInsets.symmetric(horizontal: 6))),
              segments: [
                ButtonSegment(value: false, label: Text(L('tagPicker.thisMedia'), maxLines: 1, overflow: TextOverflow.ellipsis)),
                ButtonSegment(value: true, label: Text(L('tagPicker.wholePost', [adder.scope.ids.length]), maxLines: 1, overflow: TextOverflow.ellipsis)),
              ],
              selected: {adder.wholePost},
              onSelectionChanged: (s) => setState(() => adder.wholePost = s.first),
            ),
          ),
        Expanded(
          child: ListView(padding: const EdgeInsets.symmetric(vertical: 8), children: [
            if (adder != null && typed.isNotEmpty) ...[
              if (adder.canCreate)
                ListTile(
                  key: const ValueKey('viewerTagCreate'),
                  dense: true,
                  leading: Icon(Icons.add_circle, color: scheme.primary),
                  title: Text(L('tagPicker.create', [typed]), style: TextStyle(color: scheme.primary)),
                  onTap: () => _add(typed),
                ),
              for (final t in adder.suggestions.take(8))
                ListTile(
                  key: ValueKey('viewerTagSuggestion-${t.label}'),
                  dense: true,
                  leading: Icon(t.user > 0 ? Icons.sell_outlined : Icons.auto_awesome, size: 20, color: t.user > 0 ? scheme.primary : scheme.tertiary),
                  title: Text(t.label, maxLines: 1, overflow: TextOverflow.ellipsis),
                  trailing: adder.wholePost ? Text(L('tagPicker.tagged', [adder.taggedCount(t.label), adder.targets.length]), style: theme.textTheme.bodySmall) : null,
                  onTap: () => _add(t.label),
                ),
              const Divider(height: 17),
            ],
            if (pending.isNotEmpty) ...[
              _title(theme, L('viewer.tags.pending'),
                  action: TextButton(
                    key: const ValueKey('viewerTagsApproveAll'),
                    style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
                    onPressed: () => _approve(pending),
                    child: Text(L('viewer.tags.approveAll')),
                  )),
              for (final t in pending) _row(theme, t, approving: true),
            ],
            if (mine.isNotEmpty) ...[
              _title(theme, L('viewer.tags.mine')),
              for (final t in mine) _row(theme, t),
            ],
            if (widget.tags.isEmpty && typed.isEmpty)
              Padding(padding: const EdgeInsets.all(24), child: Text(L('viewer.tags.empty'), textAlign: TextAlign.center, style: TextStyle(color: scheme.onSurfaceVariant))),
          ]),
        ),
        if (_undo.isNotEmpty)
          DecoratedBox(
            decoration: BoxDecoration(border: Border(top: BorderSide(color: scheme.outlineVariant.withValues(alpha: 0.5)))),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(20, 0, 8, 0),
              child: Row(children: [
                Expanded(child: Text(_undo.last.$1, maxLines: 2, overflow: TextOverflow.ellipsis)),
                TextButton(key: const ValueKey('viewerTagsUndo'), onPressed: () => _change(_undo.removeLast().$2), child: Text(L('common.undo'))),
              ]),
            ),
          ),
      ]),
    );
  }

  Widget _title(ThemeData theme, String text, {Widget? action}) => Padding(
        padding: const EdgeInsets.fromLTRB(20, 4, 8, 0),
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 36),
          child: Row(children: [
            Expanded(child: Semantics(header: true, child: Text(text, style: theme.textTheme.labelLarge?.copyWith(color: theme.colorScheme.onSurfaceVariant)))),
            ?action,
          ]),
        ),
      );

  Widget _row(ThemeData theme, TagView t, {bool approving = false}) => Padding(
        key: ValueKey('viewerTag-${t.label}'),
        padding: const EdgeInsets.fromLTRB(20, 0, 8, 0),
        child: Row(children: [
          Container(
            width: 8,
            height: 8,
            margin: const EdgeInsets.only(right: 12),
            decoration: BoxDecoration(shape: BoxShape.circle, color: _isAI(t) ? (_isUser(t) ? Colors.green : Colors.purpleAccent) : Colors.blue),
          ),
          Expanded(child: Text(t.label, maxLines: 1, overflow: TextOverflow.ellipsis)),
          if (approving)
            IconButton(
              key: ValueKey('viewerTagApprove-${t.label}'),
              tooltip: L('format.labelValue', [L('card.menu.approve'), t.label]),
              icon: const Icon(Icons.check, size: 20, color: Colors.green),
              onPressed: () => _approve([t]),
            ),
          IconButton(
            key: ValueKey('viewerTagDelete-${t.label}'),
            tooltip: L('format.labelValue', [L('card.menu.deleteTag'), t.label]),
            icon: Icon(Icons.close, size: 20, color: theme.colorScheme.onSurfaceVariant),
            onPressed: () => _remove(t),
          ),
        ]),
      );
}
