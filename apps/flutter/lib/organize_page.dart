import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

import 'ffi/xdremux_ffi.dart';
import 'l10n/l10n.dart';
import 'services/background_ffi.dart';
import 'services/organize_scan.dart';
import 'ui/primitives/coloros_button.dart';
import 'ui/primitives/coloros_chip.dart';
import 'ui/primitives/coloros_group_card.dart';
import 'ui/primitives/coloros_page_bar.dart';
import 'ui/theme/coloros_theme.dart';

/// Standalone "organize photos by capture mode" page.
///
/// Mirrors the upstream `categorize` command: scan HEIC/HEIF/JPEG files,
/// classify each by its OPPO UserComment capture-mode flags, preview the
/// plan, then copy into per-mode Chinese folders.
class OrganizePage extends StatefulWidget {
  const OrganizePage({super.key});

  /// Widget tests choose the directory to scan without a platform picker.
  /// Production leaves this null and uses [FilePicker.getDirectoryPath].
  @visibleForTesting
  static Future<String?> Function()? inputDirectoryPickerForTesting;

  @override
  State<OrganizePage> createState() => _OrganizePageState();
}

/// Select a single available stem for every file of the asset.
String organizeAvoidCollision(
  String subdir,
  String stem,
  String ext,
  Set<String> reserved, {
  String? keepPath,
  bool live = false,
}) {
  bool taken(String path) =>
      reserved.contains(path.toLowerCase()) ||
      FileSystemEntity.typeSync(path, followLinks: false) !=
          FileSystemEntityType.notFound;

  for (var i = 1; ; i++) {
    final base = i == 1 ? '$subdir/$stem' : '$subdir/$stem ($i)';
    final still = '$base$ext';
    if (i == 1 &&
        keepPath != null &&
        File(still).absolute.uri == File(keepPath).absolute.uri) {
      return still;
    }
    if (!taken(still) &&
        (!live || (!taken('$base.mov') && !taken('$base.MOV')))) {
      return still;
    }
  }
}

Future<void> _copyOriginal(String source, String target) async {
  final file = File(target);
  await file.create(exclusive: true);
  try {
    await File(source).openRead().pipe(file.openWrite());
  } catch (_) {
    await file.delete();
    rethrow;
  }
}

Future<Map<String, dynamic>> _copyPair(
  String photo,
  String movie,
  String toPhoto,
  String toMovie,
) => BackgroundFfi.run(
  () => XdRemuxFFI.publishLivePhotoPair(
    photo,
    movie,
    toPhoto,
    toMovie,
    replace: false,
  ),
  label: 'organize-pair-copy',
);

class _OrganizeItem {
  final String sourcePath;
  final String fileName;
  String? modeKey;
  String? folderName;
  String? status;
  String destinationPath = '';
  String copyState = 'pending'; // pending | copied | duplicate | failed
  String? error;

  /// Non-null when this image + a same-basename MOV form a validated
  /// Apple Live Photo pair. The MOV is copied together with the image.
  String? pairedVideoPath;

  /// Collision-avoided destination for the paired MOV. Computed together
  /// with the still's destination so the preview shows the final layout.
  String? pairedVideoDestination;
  bool get isLivePhoto => pairedVideoPath != null;

  String get displayName {
    if (destinationPath.isEmpty) return fileName;
    final photo = File(destinationPath).uri.pathSegments.last;
    final movie = pairedVideoDestination;
    if (movie != null) {
      return '$fileName → $photo + ${File(movie).uri.pathSegments.last}';
    }
    return photo == fileName ? fileName : '$fileName → $photo';
  }

  _OrganizeItem({required this.sourcePath, required this.fileName});
}

class _OrganizePageState extends State<OrganizePage> {
  final List<_OrganizeItem> _items = [];
  String? _inputDir;
  String? _outputDir;
  bool _explicitOutput = false;
  // Only files copied from this selection are excluded on a destination change.
  final _published = <Uri>{};
  bool _scanning = false;
  bool _copying = false;
  String _statusText = t(
    '选择包含 HEIC / JPEG 照片的目录开始扫描',
    'Choose a directory with HEIC / JPEG photos to start scanning',
  );

  static const _supportedExt = {'.heic', '.heif', '.jpg', '.jpeg'};
  static String get _assetLayoutPrefix => t('静态照片', 'Still Photos');
  static String get _liveLayoutPrefix => t('实况照片', 'Live Photos');

  /// Photos classified ahead of the one being added. Small: each probe holds
  /// a whole photo in memory while it parses it.
  static const _scanLookahead = 3;

  /// Minimum interval between progress rebuilds while a scan runs.
  static const _scanRefreshMs = 150;

  Future<void> _pickInputDir() async {
    final pickForTesting = OrganizePage.inputDirectoryPickerForTesting;
    final dir = pickForTesting != null
        ? await pickForTesting()
        : await FilePicker.getDirectoryPath(
            dialogTitle: t(
              '选择要整理的照片目录',
              'Choose the photo directory to organize',
            ),
          );
    if (dir == null || !mounted) return;
    if (dir != _inputDir) _published.clear();
    _inputDir = dir;
    if (!_explicitOutput) _outputDir = dir;
    await _scanDirectory(Directory(dir));
  }

  Future<void> _pickOutputDir() async {
    final dir = await FilePicker.getDirectoryPath(
      dialogTitle: t('选择分类输出目录', 'Choose the categorized output directory'),
    );
    if (!mounted || dir == null) return;
    if (_inBundle(Directory(dir))) {
      setState(
        () => _statusText = t(
          '请选择实况包以外的目录',
          'Choose a folder outside a Live Photo bundle',
        ),
      );
      return;
    }
    _explicitOutput = true;
    if (dir == _outputDir) return;
    final input = _inputDir;
    _outputDir = dir;
    // A different destination changes which subtrees can supply a MOV.
    if (input != null) await _scanDirectory(Directory(input));
  }

  bool _inBundle(Directory dir) =>
      dir.uri.pathSegments.any((s) => s.toLowerCase().endsWith('.pvt'));

  Stream<File> _photosAndMovies(Directory dir, Uri output) async* {
    await for (final entry in dir.list(followLinks: false)) {
      if (entry is File) {
        if (!_published.contains(entry.absolute.uri)) yield entry;
      } else if (entry is Directory &&
          entry.absolute.uri != output &&
          !_inBundle(entry)) {
        yield* _photosAndMovies(entry, output);
      }
    }
  }

  Future<void> _scanDirectory(Directory dir) async {
    setState(() {
      _items.clear();
      _statusText = t('扫描中…', 'Scanning…');
      _scanning = true;
    });
    final files = <File>[];
    final movs = <String, List<File>>{};
    try {
      if (!_inBundle(dir)) {
        final output = Directory(_outputDir!).absolute.uri;
        await for (final file in _photosAndMovies(dir, output)) {
          if (!mounted) return;
          final name = file.uri.pathSegments.last.toLowerCase();
          final dot = name.lastIndexOf('.');
          if (dot < 1) continue;
          final ext = name.substring(dot);
          if (_supportedExt.contains(ext)) {
            files.add(file);
          } else if (ext == '.mov') {
            (movs[name.substring(0, dot)] ??= []).add(file);
          }
        }
      }
    } on FileSystemException catch (e) {
      if (!mounted) return;
      setState(() {
        _scanning = false;
        _statusText = t('扫描失败：$e', 'Scan failed: $e');
      });
      return;
    }
    if (!mounted) return;

    if (files.isEmpty) {
      setState(() {
        _scanning = false;
        _statusText = t(
          '该目录下没有找到 HEIC / JPEG 照片',
          'No HEIC / JPEG photos found in this directory',
        );
      });
      return;
    }

    // Classify a few photos ahead on background isolates, but add them
    // strictly in listing order, so the plan (and its collision suffixes) is
    // the same as when every photo was classified on the UI isolate.
    final probes = List<Future<OrganizeScanResult>?>.filled(files.length, null);
    Future<OrganizeScanResult> probeAt(int i) {
      final file = files[i];
      final name = file.uri.pathSegments.last;
      final stem = name.substring(0, name.lastIndexOf('.')).toLowerCase();
      final candidates = movs[stem] ?? const <File>[];
      return probes[i] ??= OrganizeScanProbe.run(
        file.path,
        movies: [
          for (final m in candidates)
            if (m.parent.path == file.parent.path) m.path,
          for (final m in candidates)
            if (m.parent.path != file.parent.path) m.path,
        ],
      );
    }

    final stopwatch = Stopwatch()..start();
    var lastRefreshMs = 0;
    for (var index = 0; index < files.length; index++) {
      for (
        var ahead = index;
        ahead < files.length && ahead < index + _scanLookahead;
        ahead++
      ) {
        probeAt(ahead);
      }
      final probe = await probeAt(index);
      probes[index] = null;
      // Closed mid-scan: stop; probes already in flight finish on their own.
      if (!mounted) return;
      final file = files[index];
      final item = _OrganizeItem(
        sourcePath: file.path,
        fileName: file.uri.pathSegments.last,
      );
      final result = probe.classification;
      if (result != null) {
        item.modeKey = result['modeKey'] as String?;
        item.folderName = result['folderName'] as String?;
        item.status = result['status'] as String?;
      } else {
        item.status = 'unreadable-image';
      }
      item.pairedVideoPath = probe.livePhotoMovPath;
      _items.add(item);
      // Show photos as they are classified, without a rebuild per photo.
      if (stopwatch.elapsedMilliseconds - lastRefreshMs >= _scanRefreshMs) {
        lastRefreshMs = stopwatch.elapsedMilliseconds;
        setState(
          () => _statusText = t(
            '扫描中… ${index + 1}/${files.length}',
            'Scanning… ${index + 1}/${files.length}',
          ),
        );
      }
    }

    _recomputeDestinations();
    setState(() {
      _scanning = false;
      final categorized = _items.where((i) => i.modeKey != null).length;
      final live = _items.where((i) => i.isLivePhoto).length;
      _statusText = t(
        '共 ${_items.length} 张照片，$categorized 张可分类，$live 组实况照片',
        '${_items.length} photos, $categorized categorizable, $live Live Photo pairs',
      );
    });
  }

  void _recomputeDestinations() {
    final root = _outputDir;
    if (root == null) return;
    // Lower-cased destinations already planned, shared rather than copied per
    // photo: a fresh copy each time made planning quadratic (~0.2 s for 5000
    // photos on an M-series Mac, on the UI isolate).
    final reserved = <String>{};
    for (final item in _items) {
      // Asset-type level: 静态照片 / 实况照片 (upstream v1.4 layout).
      final assetPrefix = item.isLivePhoto
          ? _liveLayoutPrefix
          : _assetLayoutPrefix;
      final subdir = [
        root.endsWith(Platform.pathSeparator)
            ? root.substring(0, root.length - 1)
            : root,
        assetPrefix,
        ?item.folderName,
      ].join(Platform.pathSeparator);
      final dot = item.fileName.lastIndexOf('.');
      final stem = dot > 0 ? item.fileName.substring(0, dot) : item.fileName;
      final ext = dot > 0 ? item.fileName.substring(dot) : '';
      final destination = Directory(subdir).absolute.uri;
      final inPlace =
          File(item.sourcePath).parent.absolute.uri == destination &&
          (!item.isLivePhoto ||
              File(item.pairedVideoPath!).parent.absolute.uri == destination);
      final candidate = organizeAvoidCollision(
        subdir,
        stem,
        ext,
        reserved,
        keepPath: inPlace ? item.sourcePath : null,
        live: item.isLivePhoto,
      );
      reserved.add(candidate.toLowerCase());
      item.destinationPath = candidate;
      item.error = null;
      item.copyState = inPlace ? 'duplicate' : 'pending';
      if (item.isLivePhoto) {
        final movie = inPlace
            ? item.pairedVideoPath!
            : '${candidate.substring(0, candidate.length - ext.length)}.mov';
        reserved.add(movie.toLowerCase());
        item.pairedVideoDestination = movie;
      }
    }
  }

  Future<void> _executeCopy() async {
    if (_outputDir == null || _copying) return;
    setState(() {
      _copying = true;
      _statusText = t('复制中…', 'Copying…');
    });
    var copied = 0, failed = 0, skipped = 0;
    for (final item in _items) {
      if (!mounted) return;
      if (item.copyState == 'duplicate' || item.copyState == 'copied') {
        skipped++;
        continue;
      }
      item.error = null;
      try {
        final dest = File(item.destinationPath);
        await dest.parent.create(recursive: true);
        if (item.isLivePhoto) {
          final result = await _copyPair(
            item.sourcePath,
            item.pairedVideoPath!,
            dest.path,
            item.pairedVideoDestination!,
          );
          if (result['success'] != true) {
            throw FileSystemException(
              result['targetExists'] == true
                  ? t('目标已存在，请重新扫描', 'Destination exists. Scan again.')
                  : result['errorMessage']?.toString() ??
                        t('实况复制失败', 'Live Photo copy failed'),
              dest.path,
            );
          }
        } else {
          await _copyOriginal(item.sourcePath, dest.path);
        }
        _published.add(dest.absolute.uri);
        if (item.isLivePhoto) {
          _published.add(File(item.pairedVideoDestination!).absolute.uri);
        }
        item.copyState = 'copied';
        copied++;
      } catch (e) {
        item.copyState = 'failed';
        item.error = e.toString();
        failed++;
      }
      if (mounted && (copied + failed + skipped) % 20 == 0) {
        setState(
          () => _statusText = t(
            '复制中… $copied 完成 / $failed 失败',
            'Copying… $copied done / $failed failed',
          ),
        );
      }
    }
    if (!mounted) return;
    setState(() {
      _copying = false;
      _statusText = t(
        '完成：$copied 张已复制，$skipped 张跳过，$failed 张失败',
        'Done: $copied copied, $skipped skipped, $failed failed',
      );
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final uncategorizedKey = t('（未分类）', 'Uncategorized');
    final grouped = <String, List<_OrganizeItem>>{};
    for (final item in _items) {
      grouped
          .putIfAbsent(item.folderName ?? uncategorizedKey, () => [])
          .add(item);
    }
    final sortedKeys = grouped.keys.toList()
      ..sort((a, b) {
        if (a == uncategorizedKey) return 1;
        if (b == uncategorizedKey) return -1;
        return a.compareTo(b);
      });

    final busy = _scanning || _copying;
    final pickSource = ColorOsButton(
      icon: Icons.drive_folder_upload,
      tone: ColorOsButtonTone.secondary,
      label: t('选择照片目录', 'Choose photo directory'),
      onPressed: busy ? null : _pickInputDir,
    );
    final pickOutput = ColorOsButton(
      icon: Icons.output,
      tone: ColorOsButtonTone.secondary,
      label: t('选择输出目录', 'Choose output directory'),
      onPressed: _inputDir == null || busy ? null : _pickOutputDir,
    );
    final start = ColorOsButton(
      icon: Icons.copy_all,
      label: t('开始整理', 'Start organizing'),
      busy: _copying,
      onPressed: _items.isEmpty || busy ? null : _executeCopy,
    );
    final status = Text(_statusText, style: theme.textTheme.bodySmall);
    final preview = _items.isEmpty
        ? Center(
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (_scanning)
                    const CircularProgressIndicator()
                  else
                    Icon(
                      Icons.folder_copy_outlined,
                      size: 54,
                      color: ColorOsTokens.of(theme).accent,
                    ),
                  const SizedBox(height: 12),
                  Text(
                    _scanning
                        ? t('扫描中…', 'Scanning…')
                        : t('尚未加载照片', 'No photos loaded yet'),
                    style: theme.textTheme.titleMedium,
                  ),
                ],
              ),
            ),
          )
        : ListView.builder(
            key: const Key('organize-groups'),
            padding: const EdgeInsets.all(16),
            itemCount: sortedKeys.length,
            itemBuilder: (context, index) {
              final key = sortedKeys[index];
              return _ModeGroupCard(title: key, items: grouped[key]!);
            },
          );

    Widget path(String label, String value) => Padding(
      padding: const EdgeInsets.only(top: 6, bottom: 10),
      child: Tooltip(
        message: value,
        child: Text(
          '$label · $value',
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: theme.textTheme.bodySmall?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ),
      ),
    );
    final source = _inputDir == null
        ? null
        : path(t('来源', 'Source'), _inputDir!);
    final output = _outputDir == null
        ? null
        : path(t('输出', 'Output'), _outputDir!);
    return Scaffold(
      appBar: colorOsPageBar(
        context,
        title: t('按拍摄模式整理', 'Organize by capture mode'),
      ),
      body: SafeArea(
        child: LayoutBuilder(
          builder: (context, constraints) {
            final wide =
                constraints.maxWidth >= 900 &&
                constraints.maxHeight >= 440 &&
                MediaQuery.textScalerOf(context).scale(16) <= 24;
            if (wide) {
              return Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  SizedBox(
                    width: 348,
                    child: SingleChildScrollView(
                      primary: false,
                      padding: const EdgeInsets.fromLTRB(16, 16, 0, 16),
                      child: ColorOsGroupCard(
                        key: const Key('organize-controls'),
                        children: [
                          Text(
                            t('照片目录', 'Folders'),
                            style: theme.textTheme.titleMedium,
                          ),
                          const SizedBox(height: 16),
                          pickSource,
                          ?source,
                          const SizedBox(height: 10),
                          pickOutput,
                          ?output,
                          const Divider(height: 32),
                          status,
                          const SizedBox(height: 16),
                          start,
                        ],
                      ),
                    ),
                  ),
                  Expanded(child: preview),
                ],
              );
            }
            return Column(
              children: [
                ConstrainedBox(
                  constraints: BoxConstraints(
                    maxHeight: constraints.maxHeight * .58,
                  ),
                  child: SingleChildScrollView(
                    primary: false,
                    padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        ColorOsButtonGroup(
                          children: [pickSource, pickOutput, start],
                        ),
                        const SizedBox(height: 12),
                        ?output,
                        status,
                      ],
                    ),
                  ),
                ),
                Expanded(child: preview),
              ],
            );
          },
        ),
      ),
    );
  }
}

class _ModeGroupCard extends StatelessWidget {
  final String title;
  final List<_OrganizeItem> items;

  const _ModeGroupCard({required this.title, required this.items});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Card(
      margin: const EdgeInsets.only(bottom: 12),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(title, style: theme.textTheme.titleMedium),
                ),
                const SizedBox(width: 8),
                ColorOsChip(t('${items.length} 张', '${items.length} photos')),
              ],
            ),
            const SizedBox(height: 8),
            ...items
                .take(8)
                .map(
                  (item) => Padding(
                    padding: const EdgeInsets.symmetric(vertical: 2),
                    child: Row(
                      children: [
                        Icon(
                          item.copyState == 'copied'
                              ? Icons.check_circle
                              : item.copyState == 'failed'
                              ? Icons.error
                              : item.copyState == 'duplicate'
                              ? Icons.skip_next
                              : Icons.circle_outlined,
                          size: 14,
                          color: item.copyState == 'copied'
                              ? ColorOsTokens.of(theme).success
                              : item.copyState == 'failed'
                              ? theme.colorScheme.error
                              : theme.colorScheme.onSurfaceVariant,
                        ),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Tooltip(
                            message: [
                              item.destinationPath,
                              ?item.pairedVideoDestination,
                            ].join('\n'),
                            child: Text(
                              item.displayName,
                              style: theme.textTheme.bodySmall,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        ),
                        if (item.copyState == 'failed' && item.error != null)
                          Tooltip(
                            message: item.error!,
                            child: const Icon(Icons.info_outline, size: 14),
                          ),
                      ],
                    ),
                  ),
                ),
            if (items.length > 8)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text(
                  t('… 共 ${items.length} 张', '… ${items.length} total'),
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}
