// Flutter OHOS 3.41 still ships Material in the framework.
// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import '../l10n/l10n.dart';
import '../models/app_models.dart';
import '../services/photo_preview.dart';
import '../ui/primitives/coloros_chip.dart';
import '../ui/primitives/coloros_sidebar_item.dart';
import 'queue_photo_labels.dart';
import 'queue_photo_thumbnail.dart';

/// The sidebar and the full-screen viewer select from the same queue.
class PhotoSidebar extends StatefulWidget {
  const PhotoSidebar({
    super.key,
    required this.items,
    required this.selectedId,
    required this.onSelect,
  });

  final List<QueueItem> items;
  final String selectedId;
  final ValueChanged<QueueItem> onSelect;

  @override
  State<PhotoSidebar> createState() => _PhotoSidebarState();
}

class _PhotoSidebarState extends State<PhotoSidebar> {
  final _scroll = ScrollController(keepScrollOffset: false);
  double _extent = 0;

  @override
  void didUpdateWidget(PhotoSidebar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.selectedId != oldWidget.selectedId ||
        widget.items.length != oldWidget.items.length) {
      _revealSelection();
    }
  }

  void _revealSelection() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scroll.hasClients) return;
      final index = widget.items.indexWhere((e) => e.id == widget.selectedId);
      if (index < 0) return;
      final position = _scroll.position;
      final top = index * _extent;
      final bottom = top + _extent - position.viewportDimension;
      if (top < position.pixels || bottom > position.pixels) {
        final target = top < position.pixels ? top : bottom;
        _scroll.jumpTo(target.clamp(0.0, position.maxScrollExtent));
      }
    });
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final extent =
        80.0 +
        (MediaQuery.textScalerOf(context).scale(14) - 14).clamp(0, 7) * 3;
    if (_extent != extent) {
      _extent = extent;
      _revealSelection();
    }
    return Material(
      color: theme.cardColor,
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 18, 18, 14),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    t('照片库', 'Library'),
                    style: theme.textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                ColorOsChip('${widget.items.length}'),
              ],
            ),
          ),
          Expanded(
            child: ListView.builder(
              controller: _scroll,
              padding: const EdgeInsets.fromLTRB(10, 0, 10, 12),
              itemExtent: extent,
              itemCount: widget.items.length,
              itemBuilder: (context, index) {
                final item = widget.items[index];
                final selected = item.id == widget.selectedId;
                final output = previewOutputPath(item);
                return Padding(
                  padding: const EdgeInsets.symmetric(vertical: 3),
                  child: Tooltip(
                    message: item.fileName,
                    child: ColorOsSidebarItem(
                      key: ValueKey('sidebar-photo-${item.id}'),
                      selected: selected,
                      onPressed: () => widget.onSelect(item),
                      leading: ClipRRect(
                        borderRadius: BorderRadius.circular(12),
                        child: SizedBox.square(
                          dimension: 54,
                          child: QueuePhotoThumbnail(
                            inputPath: item.inputPath,
                            outputPath: output,
                            isConverted: output != null,
                            showToggle: false,
                          ),
                        ),
                      ),
                      title: item.fileName,
                      subtitle: Text(
                        [
                          item.status.displayName,
                          if (item.hasCustomPhotoSettings) t('自定义', 'Custom'),
                          QueueSourceLabels.summary(item),
                        ].join(' · '),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: photoStatusColor(theme, item.status),
                        ),
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}
