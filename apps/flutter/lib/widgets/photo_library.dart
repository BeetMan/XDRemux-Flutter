// Flutter OHOS 3.41 still ships Material in the framework.
// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import '../l10n/l10n.dart';
import '../ui/theme/coloros_text.dart';

enum LibrarySource { photos, files }

Future<LibrarySource?> chooseLibrarySource(BuildContext context) =>
    showModalBottomSheet<LibrarySource>(
      context: context,
      useSafeArea: true,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (context) => SafeArea(
        top: false,
        child: SingleChildScrollView(
          padding: const EdgeInsets.only(bottom: 12),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ListTile(
                leading: const Icon(Icons.photo_library_outlined),
                title: Text(t('从相册选择', 'Choose from Photos')),
                subtitle: Text(
                  t(
                    '可多选 HEIC、HEIF 或 JPEG 照片',
                    'Select one or more HEIC, HEIF or JPEG photos',
                  ),
                ),
                onTap: () => Navigator.pop(context, LibrarySource.photos),
              ),
              ListTile(
                leading: const Icon(Icons.folder_open_outlined),
                title: Text(t('从文件选择', 'Choose from files')),
                subtitle: Text(
                  t(
                    '添加照片或实况配对视频',
                    'Add photos or companion videos for Live Photos',
                  ),
                ),
                onTap: () => Navigator.pop(context, LibrarySource.files),
              ),
            ],
          ),
        ),
      ),
    );

/// An empty library has a single job: choose a source.
class EmptyPhotoLibrary extends StatelessWidget {
  const EmptyPhotoLibrary({
    super.key,
    required this.onFiles,
    this.onPhotos,
    required this.importing,
    required this.desktop,
    required this.message,
  });

  final VoidCallback onFiles;
  final VoidCallback? onPhotos;
  final bool importing;
  final bool desktop;
  final String message;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return LayoutBuilder(
      builder: (context, constraints) {
        final wide = constraints.maxWidth >= 700;
        final picture = SizedBox(
          width: wide ? 220 : 172,
          height: wide ? 180 : 140,
          child: const CustomPaint(painter: _PhotoStack()),
        );
        final actions = ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 344),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                t('转换 HDR 照片', 'Convert HDR photos'),
                style: theme.textTheme.headlineSmall?.copyWith(
                  fontWeight: FontWeight.w600,
                ),
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 10),
              Text(
                desktop
                    ? t(
                        '拖入 HEIC、JPEG 或实况照片，选择输出格式后即可转换。',
                        'Drop HEICs, JPEGs, or Live Photos here and choose an output format.',
                      )
                    : t(
                        '导入 HEIC、JPEG 或实况照片，\n导出 HEIC 或 ISO HDR JPEG。',
                        'Import HEICs, JPEGs, or Live Photos. Export HEIC or ISO HDR JPEG.',
                      ),
                textAlign: TextAlign.center,
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 28),
              FilledButton.icon(
                key: const Key('library-import'),
                onPressed: importing ? null : onPhotos ?? onFiles,
                icon: Icon(
                  importing
                      ? Icons.downloading_rounded
                      : Icons.add_photo_alternate_outlined,
                ),
                label: Text(
                  importing
                      ? t('正在导入…', 'Importing…')
                      : onPhotos == null
                      ? t('添加文件', 'Add files')
                      : t('从相册选择', 'Choose from Photos'),
                  textAlign: TextAlign.center,
                ),
              ),
              if (onPhotos != null) ...[
                const SizedBox(height: 10),
                OutlinedButton.icon(
                  icon: const Icon(Icons.folder_open_outlined),
                  label: Text(t('从文件选择', 'Choose from files')),
                  onPressed: importing ? null : onFiles,
                ),
              ],
              if (message.isNotEmpty) ...[
                const SizedBox(height: 16),
                Text(
                  message,
                  textAlign: TextAlign.center,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              ],
            ],
          ),
        );
        return Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 24),
            child: wide
                ? Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [picture, const SizedBox(width: 52), actions],
                  )
                : Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [picture, const SizedBox(height: 24), actions],
                  ),
          ),
        );
      },
    );
  }
}

class _PhotoStack extends CustomPainter {
  const _PhotoStack();

  @override
  void paint(Canvas canvas, Size size) {
    canvas.scale(size.width / 172, size.height / 140);
    void printFrame(double x, double y, double angle, Color tint) {
      canvas.save();
      canvas.translate(x, y);
      canvas.rotate(angle);
      const frame = Rect.fromLTWH(-53, -43, 106, 86);
      final border = Path()
        ..addRRect(RRect.fromRectAndRadius(frame, const Radius.circular(18)));
      canvas.drawShadow(border, const Color(0x55375779), 6, false);
      canvas.drawPath(border, Paint()..color = tint);
      canvas.restore();
    }

    printFrame(70, 61, -0.24, const Color(0xFF91C7FF));
    printFrame(101, 64, 0.21, const Color(0xFFFFCE86));
    printFrame(85, 81, -0.04, Colors.white);
    canvas.save();
    canvas.translate(85, 81);
    canvas.rotate(-0.04);
    const area = Rect.fromLTWH(-48, -38, 96, 76);
    canvas.clipRRect(RRect.fromRectAndRadius(area, const Radius.circular(14)));
    final sky = const LinearGradient(
      begin: Alignment.topCenter,
      end: Alignment.bottomCenter,
      colors: [Color(0xFF61BFFF), Color(0xFFE1F5FF)],
    ).createShader(area);
    canvas.drawRect(area, Paint()..shader = sky);
    canvas.drawCircle(
      const Offset(21, -15),
      10,
      Paint()..color = const Color(0xFFFFF5BF),
    );
    final peak = Path()
      ..moveTo(-48, 15)
      ..lineTo(-25, -9)
      ..quadraticBezierTo(-21, -13, -16, -8)
      ..lineTo(31, 38)
      ..lineTo(-48, 38)
      ..close();
    canvas.drawPath(peak, Paint()..color = const Color(0xFF4688F9));
    final hill = Path()
      ..moveTo(-48, 38)
      ..cubicTo(-14, 29, 17, -4, 48, 3)
      ..lineTo(48, 38)
      ..close();
    canvas.drawPath(hill, Paint()..color = const Color(0xFF165BC9));
    canvas.restore();
  }

  @override
  bool shouldRepaint(_PhotoStack oldDelegate) => false;
}

class PhotoLibraryHeading extends StatelessWidget {
  const PhotoLibraryHeading({
    super.key,
    required this.count,
    required this.output,
    required this.onSettings,
  });

  final int count;
  final String output;
  final VoidCallback onSettings;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final title = Semantics(
      header: true,
      child: Text(
        t('$count 张照片', count == 1 ? '1 photo' : '$count photos'),
        key: const Key('library-count'),
        style: theme.textTheme.titleMedium?.copyWith(
          fontFeatures: ColorOsText.counterFeatures,
        ),
      ),
    );
    Widget settings({required bool stacked}) => TextButton.icon(
      key: const Key('library-defaults'),
      onPressed: onSettings,
      style: TextButton.styleFrom(
        minimumSize: const Size(48, 48),
        padding: const EdgeInsets.symmetric(horizontal: 8),
        foregroundColor: theme.colorScheme.onSurfaceVariant,
      ),
      icon: const Icon(Icons.tune, size: 17),
      label: Text(
        stacked ? output : t('默认 · $output', 'Default · $output'),
        semanticsLabel: t(
          '默认转换设置，$output',
          'Default conversion settings, $output',
        ),
        textAlign: stacked ? TextAlign.start : TextAlign.end,
      ),
    );
    return LayoutBuilder(
      builder: (context, constraints) {
        final stacked =
            MediaQuery.textScalerOf(context).scale(14) * 21 >
            constraints.maxWidth;
        if (stacked) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [title, settings(stacked: true)],
          );
        }
        return Row(
          children: [
            title,
            const SizedBox(width: 8),
            Expanded(
              child: Align(
                alignment: Alignment.centerRight,
                child: settings(stacked: false),
              ),
            ),
          ],
        );
      },
    );
  }
}
