import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'l10n/l10n.dart';
import 'services/xdremux_service.dart';

/// Preset catalog entry for ColorOS 15/16/17 Master Filter / Film Filter tokens.
class OppoFilterPresetOption {
  final String filterType;
  final String zhLabel;
  final String enLabel;
  final int defaultSoftLightMode; // -1 = off, 0 = 朦胧黑柔, 1 = 柔美 HDF, 2 = 梦幻白柔

  const OppoFilterPresetOption({
    required this.filterType,
    required this.zhLabel,
    required this.enLabel,
    this.defaultSoftLightMode = -1,
  });

  String get label => t(zhLabel, enLabel);
}

const List<OppoFilterPresetOption> kOppoFilterPresets = [
  OppoFilterPresetOption(
    filterType: 'default',
    zhLabel: '原图 / 标准 (仅调色盘或柔光)',
    enLabel: 'Original / Standard (Palette or Soft-Light only)',
  ),
  OppoFilterPresetOption(
    filterType: 'qing_tou.bin',
    zhLabel: '清透 (Clear · 大师)',
    enLabel: 'Clear (Serenity · Master)',
  ),
  OppoFilterPresetOption(
    filterType: 'tong_hua.bin',
    zhLabel: '童话 (Fairy Tale · 大师)',
    enLabel: 'Fairy Tale (Master)',
    defaultSoftLightMode: 2,
  ),
  OppoFilterPresetOption(
    filterType: ' LengDiao.bin',
    zhLabel: '冷调 (Cool Tone · 大师)',
    enLabel: 'Cool Tone (Master)',
  ),
  OppoFilterPresetOption(
    filterType: 'R8.bin',
    zhLabel: '复古 (Retro · 大师)',
    enLabel: 'Retro (Master)',
  ),
  OppoFilterPresetOption(
    filterType: 'G4.bin',
    zhLabel: '正片 (Positive Film · 大师)',
    enLabel: 'Positive Film (Master)',
  ),
  OppoFilterPresetOption(
    filterType: 'B6.bin',
    zhLabel: '黑白 (Monochrome · 大师)',
    enLabel: 'Monochrome (Master)',
  ),
  OppoFilterPresetOption(
    filterType: 'mei_shi.bin',
    zhLabel: '美食 (Food · 大师)',
    enLabel: 'Food (Master)',
  ),
  OppoFilterPresetOption(
    filterType: 'hu_po.bin',
    zhLabel: '琥珀 (Amber · X10 胶片)',
    enLabel: 'Amber (X10 Film)',
  ),
  OppoFilterPresetOption(
    filterType: 'fuji_cc_normal_a_1.bin,fuji_cc_normal_d_1.bin',
    zhLabel: '经典正片 (Classic Chrome · 胶片)',
    enLabel: 'Classic Chrome (CC Film)',
  ),
  OppoFilterPresetOption(
    filterType: 'fuji_nc_normal_a_1.bin,fuji_nc_normal_d_1.bin',
    zhLabel: '经典负片 (Classic Neg · 胶片)',
    enLabel: 'Classic Neg (NC Film)',
  ),
  OppoFilterPresetOption(
    filterType: 'fuji_provia_hdr_normal_a_1.bin,fuji_provia_hdr_normal_d_1.bin',
    zhLabel: '标准正片 (Provia · 胶片)',
    enLabel: 'Provia Standard (Film)',
  ),
  OppoFilterPresetOption(
    filterType: 'portra400_hdr_normal_a_1.bin,portra400_hdr_normal_d_1.bin',
    zhLabel: '柯达 Portra 400 (X10 胶片)',
    enLabel: 'Kodak Portra 400 (X10 Film)',
  ),
  OppoFilterPresetOption(
    filterType: 'velvia100_hdr_normal_a_1.bin,velvia100_hdr_normal_d_1.bin',
    zhLabel: '富士 Velvia 100 (X10 胶片)',
    enLabel: 'Fujifilm Velvia 100 (X10 Film)',
  ),
  OppoFilterPresetOption(
    filterType:
        'cinestill_800t_hdr_normal_a_1.bin,cinestill_800t_hdr_normal_d_1.bin',
    zhLabel: 'CineStill 800T (钨丝灯胶片)',
    enLabel: 'CineStill 800T (Tungsten Film)',
  ),
  OppoFilterPresetOption(
    filterType: 'c200_hdr_normal_a_1.bin,c200_hdr_normal_d_1.bin',
    zhLabel: '复古胶片 (Fujicolor C200)',
    enLabel: 'Fujicolor C200 (Film)',
  ),
  OppoFilterPresetOption(
    filterType:
        'gold200_2026_hdr_normal_a_1.bin,gold200_2026_hdr_normal_d_1.bin',
    zhLabel: '暖金胶片 (Kodak Gold 200)',
    enLabel: 'Kodak Gold 200 (Film)',
  ),
  OppoFilterPresetOption(
    filterType: 'ektar100_hdr_normal_a_1.bin,ektar100_hdr_normal_d_1.bin',
    zhLabel: '风光胶片 (Kodak Ektar 100)',
    enLabel: 'Kodak Ektar 100 (Film)',
  ),
  OppoFilterPresetOption(
    filterType: 'neon_2020_a_1.bin,neon_2020_d_1.bin',
    zhLabel: '霓虹 (Neon · 人像)',
    enLabel: 'Neon (Portrait)',
    defaultSoftLightMode: 1,
  ),
  OppoFilterPresetOption(
    filterType: 'f_japan_a_1.bin,f_japan_d_1.bin',
    zhLabel: '清新 (Fresh · 人像)',
    enLabel: 'Fresh (Portrait)',
    defaultSoftLightMode: 1,
  ),
  OppoFilterPresetOption(
    filterType: 'f_cream_a_1.bin,f_cream_d_1.bin',
    zhLabel: '元气 (Vitality · 人像)',
    enLabel: 'Vitality (Portrait)',
    defaultSoftLightMode: 1,
  ),
  OppoFilterPresetOption(
    filterType: 'f_ins_a_1.bin,f_ins_d_1.bin',
    zhLabel: '质感 (Rich / Texture · 人像)',
    enLabel: 'Rich / Texture (Portrait)',
  ),
  OppoFilterPresetOption(
    filterType: 'f_back_4_a_1.bin,f_back_4_d_1.bin',
    zhLabel: '璀璨夜晚 (Dazzling Night · 人像)',
    enLabel: 'Dazzling Night (Portrait)',
  ),
];

/// Studio page for inspecting & injecting ColorOS `\0jxrs` filter/palette tails
/// (`filter.info` + `src.image`) and converting `.cube` <-> `.MS-LUT`.
class OppoFilterLabPage extends StatefulWidget {
  final String? initialPhotoPath;

  const OppoFilterLabPage({super.key, this.initialPhotoPath});

  @override
  State<OppoFilterLabPage> createState() => _OppoFilterLabPageState();
}

class _OppoFilterLabPageState extends State<OppoFilterLabPage> {
  // Section 1: Tail Inspector & Non-Destructive Injector
  String? _photoPath;
  bool _inspecting = false;
  bool _injecting = false;
  Map<String, dynamic>? _tailReport;
  String? _injectedOutputPath;

  String _selectedFilterType = 'qing_tou.bin';
  bool _customFilterIdMode = false;
  late final TextEditingController _customFilterIdController;
  double _filterStrength = 100;
  // -1 = off, 0 = 朦胧 (1/4 Black Mist), 1 = 柔美 (Ricoh HDF), 2 = 梦幻 (White Mist)
  int _softLightSelection = -1;
  bool _isPalette = false;
  double _paletteTone = 0;
  double _paletteSaturation = 0;
  bool _embedSrcImage = true;

  // Section 2: .cube <-> .MS-LUT Baker
  String? _lutInputPath;
  bool _lutConverting = false;
  bool _cubeToMslutMode = true;
  int _lutGridSize = 32;
  bool _gamutMapP3 = true;
  Map<String, dynamic>? _lutResult;

  @override
  void initState() {
    super.initState();
    _customFilterIdController = TextEditingController(text: 'qing_tou.bin');
    if (widget.initialPhotoPath != null &&
        widget.initialPhotoPath!.isNotEmpty) {
      _photoPath = widget.initialPhotoPath;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _inspectCurrentPhoto();
      });
    }
  }

  @override
  void dispose() {
    _customFilterIdController.dispose();
    super.dispose();
  }

  Future<void> _pickPhoto() async {
    final picked = await FilePicker.pickFiles(
      type: FileType.custom,
      allowedExtensions: const ['jpg', 'jpeg', 'heic', 'heif'],
    );
    final path = picked.isEmpty ? null : picked.single.path;
    if (path == null || !mounted) return;
    setState(() {
      _photoPath = path;
      _injectedOutputPath = null;
    });
    await _inspectCurrentPhoto();
  }

  Future<void> _inspectCurrentPhoto() async {
    final path = _photoPath;
    if (path == null || _inspecting) return;
    setState(() => _inspecting = true);
    try {
      final report = await XdRemuxService.inspectOppoFilterTail(path);
      if (!mounted) return;
      setState(() {
        _tailReport = report;
        final fi = report['filterInfo'];
        if (fi is Map) {
          final ft = (fi['filterType'] as String?) ?? 'default';
          final known = kOppoFilterPresets.any((p) => p.filterType == ft);
          _selectedFilterType = known ? ft : 'qing_tou.bin';
          _customFilterIdMode = !known && ft.isNotEmpty;
          _customFilterIdController.text = ft;
          _filterStrength = ((fi['filterStrength'] as num?)?.toInt() ?? 100)
              .clamp(0, 100)
              .toDouble();
          final isSl = fi['isSoftLight'] == true;
          final slType = ((fi['softLightType'] as num?)?.toInt() ?? 0).clamp(
            0,
            2,
          );
          _softLightSelection = isSl ? slType : -1;
          _isPalette = fi['isPalette'] == true;
          _paletteTone = ((fi['paletteTone'] as num?)?.toInt() ?? 0)
              .clamp(-100, 100)
              .toDouble();
          _paletteSaturation = ((fi['paletteSaturation'] as num?)?.toInt() ?? 0)
              .clamp(-100, 100)
              .toDouble();
        }
      });
    } finally {
      if (mounted) setState(() => _inspecting = false);
    }
  }

  String _defaultInjectedOutputPath(String inputPath) {
    final file = File(inputPath);
    final name = file.uri.pathSegments.last;
    final dot = name.lastIndexOf('.');
    final stem = dot > 0 ? name.substring(0, dot) : name;
    final ext = dot > 0 ? name.substring(dot) : '.jpg';
    return '${file.parent.path}${Platform.pathSeparator}${stem}_oppo_filter$ext';
  }

  Future<void> _runInjectTail() async {
    final input = _photoPath;
    if (input == null || _injecting) return;
    final effectiveFilterType = _customFilterIdMode
        ? _customFilterIdController.text.trim()
        : _selectedFilterType;
    final output = _defaultInjectedOutputPath(input);
    setState(() => _injecting = true);
    try {
      final isSoftLight = _softLightSelection >= 0;
      final softLightType = isSoftLight ? _softLightSelection : 0;
      final res = await XdRemuxService.injectOppoFilterTail(
        inputPath: input,
        outputPath: output,
        filterType: effectiveFilterType.isEmpty
            ? 'default'
            : effectiveFilterType,
        strength: _filterStrength.round(),
        softLightType: softLightType,
        isSoftLight: isSoftLight,
        isPalette: _isPalette,
        paletteTone: _paletteTone.round(),
        paletteSaturation: _paletteSaturation.round(),
        embedSrcImage: _embedSrcImage,
      );
      if (!mounted) return;
      if (res['success'] == true) {
        final refreshed = await XdRemuxService.inspectOppoFilterTail(output);
        if (!mounted) return;
        setState(() {
          _injectedOutputPath = output;
          _tailReport = refreshed;
        });
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              t(
                '已写入无损滤镜尾块：${File(output).uri.pathSegments.last}',
                'Injected non-destructive filter tail: ${File(output).uri.pathSegments.last}',
              ),
            ),
          ),
        );
      } else {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              res['errorMessage']?.toString() ??
                  t('注入 OPPO 滤镜尾块失败', 'Failed to inject OPPO filter tail'),
            ),
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _injecting = false);
    }
  }

  Future<void> _pickLutInput() async {
    final exts = _cubeToMslutMode
        ? const ['cube']
        : const ['ms-lut', 'bin', 'lut'];
    final picked = await FilePicker.pickFiles(
      type: FileType.custom,
      allowedExtensions: exts,
    );
    final path = picked.isEmpty ? null : picked.single.path;
    if (path == null || !mounted) return;
    setState(() {
      _lutInputPath = path;
      _lutResult = null;
    });
  }

  String _defaultLutOutputPath(String inputPath) {
    final file = File(inputPath);
    final name = file.uri.pathSegments.last;
    final dot = name.lastIndexOf('.');
    final stem = dot > 0 ? name.substring(0, dot) : name;
    final targetExt = _cubeToMslutMode ? '.MS-LUT' : '.cube';
    return '${file.parent.path}${Platform.pathSeparator}$stem$targetExt';
  }

  Future<void> _runLutConversion() async {
    final input = _lutInputPath;
    if (input == null || _lutConverting) return;
    final output = _defaultLutOutputPath(input);
    setState(() => _lutConverting = true);
    try {
      final res = _cubeToMslutMode
          ? await XdRemuxService.convertCubeToMsLut(
              cubePath: input,
              mslutPath: output,
              targetDimension: _lutGridSize,
              oklchP3GamutMap: _gamutMapP3,
            )
          : await XdRemuxService.convertMsLutToCube(
              mslutPath: input,
              cubePath: output,
            );
      if (!mounted) return;
      setState(() => _lutResult = res);
      final ok = res['success'] == true;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            ok
                ? t(
                    'LUT 转换完成：${File(output).uri.pathSegments.last}',
                    'LUT converted: ${File(output).uri.pathSegments.last}',
                  )
                : (res['errorMessage']?.toString() ??
                      t('LUT 转换失败', 'LUT conversion failed')),
          ),
        ),
      );
    } finally {
      if (mounted) setState(() => _lutConverting = false);
    }
  }

  String _formatFilterDisplayName(Map<String, dynamic> fi) {
    final zh = fi['filterNameZh'] as String?;
    final en = fi['filterNameEn'] as String?;
    final raw = (fi['filterType'] as String?) ?? '';
    final localized = t(zh ?? '', en ?? '');
    if (localized.isNotEmpty) return '$localized ($raw)';
    return raw.isEmpty ? '-' : raw;
  }

  String _formatSoftLightDisplayName(Map<String, dynamic> fi) {
    final isSl = fi['isSoftLight'] == true;
    if (!isSl) return t('关闭 (Off)', 'Off');
    final slType = (fi['softLightType'] as num?)?.toInt() ?? 0;
    return switch (slType) {
      0 => t('朦胧 (1/4 黑柔 Black Mist)', 'Hazy (1/4 Black Pro-Mist)'),
      1 => t('柔美 (Ricoh HDF 高光扩散)', 'Delicate (Ricoh HDF)'),
      2 => t('梦幻 (白柔 Orton Glow)', 'Dreamy (White Mist / Orton)'),
      _ => 'Type #$slType',
    };
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(
        title: Text(t('OPPO 滤镜与调色盘工坊', 'OPPO Filter & Palette Studio')),
      ),
      body: SelectionArea(
        child: ListView(
          padding: const EdgeInsets.all(20),
          children: [
            _buildIntroBanner(theme),
            const SizedBox(height: 16),
            _buildTailInspectorInjectorCard(theme),
            const SizedBox(height: 16),
            _buildLutConverterCard(theme),
          ],
        ),
      ),
    );
  }

  Widget _buildIntroBanner(ThemeData theme) {
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: theme.colorScheme.secondaryContainer.withValues(alpha: 0.45),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(
          color: theme.colorScheme.secondary.withValues(alpha: 0.25),
        ),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(Icons.palette_outlined, color: theme.colorScheme.secondary),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  t(
                    'ColorOS 15/16/17 大师滤镜 · 大师调色盘 · .MS-LUT 工具箱',
                    'ColorOS 15/16/17 Master Filter · AI Palette · .MS-LUT Toolkit',
                  ),
                  style: theme.textTheme.titleSmall?.copyWith(
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  t(
                    '支持无损解析与注入 OPPO \\0jxrs 扩展尾块（filter.info + src.image + master.mode.preset.info），让任意 JPEG/HEIC 在 OPPO/一加系统相册中点亮可二次调节的大师滤镜与调色盘，并提供带 Display P3 <-> Rec.709 OkLCh 色域映射的 .cube <-> .MS-LUT 双向烘焙。',
                    'Non-destructively inspect and inject OPPO \\0jxrs tail blocks (filter.info + src.image + master.mode.preset.info) for native ColorOS Gallery re-editing, plus .cube <-> .MS-LUT conversion with Display P3 <-> Rec.709 OkLCh gamut mapping.',
                  ),
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildTailInspectorInjectorCard(ThemeData theme) {
    final report = _tailReport;
    final hasTail =
        report?['hasOppoTail'] == true || report?['hasTail'] == true;
    final hasSrcImage = report?['hasSrcImage'] == true;
    final srcImageLen = (report?['srcImageLen'] as num?)?.toInt() ?? 0;
    final entries = (report?['entries'] as List?) ?? const [];
    final fi = report?['filterInfo'] is Map
        ? Map<String, dynamic>.from(report!['filterInfo'] as Map)
        : null;
    final mp = report?['masterPreset'] is Map
        ? Map<String, dynamic>.from(report!['masterPreset'] as Map)
        : null;

    return Card(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(Icons.auto_fix_high, color: theme.colorScheme.primary),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    t(
                      '1. 相册滤镜与调色盘无损检视 / 注入器 (filter.info + src.image)',
                      '1. ColorOS Filter & Palette Inspector / Non-Destructive Injector',
                    ),
                    style: theme.textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  child: Text(
                    _photoPath ??
                        t(
                          '请选择一张 JPEG 或 HEIC 照片以检视或注入 OPPO 滤镜尾块',
                          'Pick a JPEG or HEIC photo to inspect or inject an OPPO filter tail',
                        ),
                    style: theme.textTheme.bodySmall?.copyWith(
                      fontFamily: _photoPath != null ? 'monospace' : null,
                    ),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                const SizedBox(width: 8),
                OutlinedButton.icon(
                  onPressed: _inspecting || _injecting ? null : _pickPhoto,
                  icon: const Icon(Icons.folder_open, size: 18),
                  label: Text(t('选择照片', 'Pick photo')),
                ),
              ],
            ),
            if (_inspecting) ...[
              const SizedBox(height: 12),
              const LinearProgressIndicator(),
            ],
            if (report != null) ...[
              const SizedBox(height: 12),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: theme.colorScheme.surfaceContainerHighest.withValues(
                    alpha: 0.55,
                  ),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Wrap(
                      spacing: 8,
                      runSpacing: 6,
                      children: [
                        _buildStatusBadge(
                          theme,
                          hasTail
                              ? t('已检出 \\0jxrs 尾块', '\\0jxrs Tail Present')
                              : t('无 \\0jxrs 尾块', 'No \\0jxrs Tail'),
                          hasTail ? Colors.green : Colors.grey,
                        ),
                        _buildStatusBadge(
                          theme,
                          hasSrcImage
                              ? t(
                                  '含 src.image 原图 (${(srcImageLen / 1024).toStringAsFixed(0)} KB)',
                                  'Has src.image (${(srcImageLen / 1024).toStringAsFixed(0)} KB)',
                                )
                              : t('无 src.image', 'No src.image'),
                          hasSrcImage ? Colors.teal : Colors.orange,
                        ),
                        if (fi != null)
                          _buildStatusBadge(
                            theme,
                            '${fi['isPalette'] == true ? t('大师调色盘', 'AI Palette') : t('大师滤镜', 'Master Filter')} · ${_formatFilterDisplayName(fi)}',
                            Colors.indigo,
                          ),
                        if (mp != null)
                          _buildStatusBadge(
                            theme,
                            '${t('大师预设', 'Master Preset')} · ${mp['presetTitle'] ?? ''}',
                            Colors.deepPurple,
                          ),
                      ],
                    ),
                    if (entries.isNotEmpty) ...[
                      const SizedBox(height: 8),
                      Text(
                        '${t('尾块条目', 'Tail Entries')}: ${entries.map((e) => '${e['name']} (${e['length']}B)').join(', ')}',
                        style: theme.textTheme.labelSmall?.copyWith(
                          fontFamily: 'monospace',
                        ),
                      ),
                    ],
                    if (fi != null) ...[
                      const SizedBox(height: 6),
                      Text(
                        '${t('滤镜详情', 'Filter Info')}: '
                        '${_formatFilterDisplayName(fi)}, '
                        'strength=${fi['filterStrength']}%, '
                        'softLight=${_formatSoftLightDisplayName(fi)}, '
                        'palette=${fi['isPalette']} (tone=${fi['paletteTone']}, sat=${fi['paletteSaturation']}), '
                        'CCT=${fi['colorTemperature']}K, '
                        'Lux=${(fi['luxIndex'] as num?)?.toStringAsFixed(1) ?? '-'}',
                        style: theme.textTheme.bodySmall,
                      ),
                    ],
                  ],
                ),
              ),
            ],
            const Divider(height: 28),
            Text(
              t(
                '无损写入 / 更新 ColorOS 滤镜与调色盘参数',
                'Non-Destructively Inject / Update ColorOS Filter & Palette',
              ),
              style: theme.textTheme.titleSmall?.copyWith(
                fontWeight: FontWeight.w700,
              ),
            ),
            const SizedBox(height: 10),
            Row(
              children: [
                Expanded(
                  child: DropdownButtonFormField<String>(
                    initialValue: _selectedFilterType,
                    isExpanded: true,
                    decoration: InputDecoration(
                      labelText: t('预设滤镜 (Filter Preset)', 'Filter Preset'),
                      border: const OutlineInputBorder(),
                      isDense: true,
                    ),
                    items: kOppoFilterPresets
                        .map(
                          (preset) => DropdownMenuItem<String>(
                            value: preset.filterType,
                            child: Text(
                              preset.label,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        )
                        .toList(),
                    onChanged: _customFilterIdMode
                        ? null
                        : (val) {
                            if (val == null) return;
                            final match = kOppoFilterPresets
                                .where((p) => p.filterType == val)
                                .firstOrNull;
                            setState(() {
                              _selectedFilterType = val;
                              if (match != null) {
                                _softLightSelection =
                                    match.defaultSoftLightMode;
                              }
                            });
                          },
                  ),
                ),
                const SizedBox(width: 12),
                FilterChip(
                  label: Text(t('自定义标识', 'Custom Token')),
                  selected: _customFilterIdMode,
                  onSelected: (v) => setState(() => _customFilterIdMode = v),
                ),
              ],
            ),
            if (_customFilterIdMode) ...[
              const SizedBox(height: 10),
              TextField(
                controller: _customFilterIdController,
                decoration: InputDecoration(
                  labelText: t(
                    '自定义 filterType 字符串 (如 qing_tou.bin)',
                    'Custom filterType string (e.g. qing_tou.bin)',
                  ),
                  border: const OutlineInputBorder(),
                  isDense: true,
                ),
              ),
            ],
            const SizedBox(height: 12),
            Row(
              children: [
                SizedBox(
                  width: 130,
                  child: Text(
                    '${t('滤镜强度', 'Strength')}: ${_filterStrength.round()}%',
                    style: theme.textTheme.bodySmall,
                  ),
                ),
                Expanded(
                  child: Slider(
                    value: _filterStrength,
                    min: 0,
                    max: 100,
                    divisions: 100,
                    label: '${_filterStrength.round()}%',
                    onChanged: (v) => setState(() => _filterStrength = v),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 4),
            DropdownButtonFormField<int>(
              initialValue: _softLightSelection,
              decoration: InputDecoration(
                labelText: t('大师柔光档位 (Soft-Light Mode)', 'Soft-Light Mode'),
                border: const OutlineInputBorder(),
                isDense: true,
              ),
              items: [
                DropdownMenuItem(
                  value: -1,
                  child: Text(t('关闭 (Off)', 'Off')),
                ),
                DropdownMenuItem(
                  value: 1,
                  child: Text(
                    t('柔美 · 档位 1 (Ricoh HDF 高光扩散)', 'Delicate · 1 (Ricoh HDF)'),
                  ),
                ),
                DropdownMenuItem(
                  value: 0,
                  child: Text(
                    t(
                      '朦胧 · 档位 0 (1/4 黑柔 Tiffen Black Pro-Mist)',
                      'Hazy · 0 (1/4 Black Pro-Mist)',
                    ),
                  ),
                ),
                DropdownMenuItem(
                  value: 2,
                  child: Text(
                    t(
                      '梦幻 · 档位 2 (白柔 Orton Glow)',
                      'Dreamy · 2 (Orton White Mist)',
                    ),
                  ),
                ),
              ],
              onChanged: (v) {
                if (v != null) setState(() => _softLightSelection = v);
              },
            ),
            const SizedBox(height: 8),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(
                t(
                  '开启 ColorOS 16 大师调色盘标记 (AI Palette)',
                  'Enable ColorOS 16 AI Palette Mode',
                ),
              ),
              subtitle: Text(
                t(
                  '写入调色盘影调与饱和度偏移，可在相册“调色盘”界面识别',
                  'Writes palette tone and saturation offsets for ColorOS Gallery AI Palette',
                ),
              ),
              value: _isPalette,
              onChanged: (v) => setState(() => _isPalette = v),
            ),
            if (_isPalette) ...[
              Row(
                children: [
                  SizedBox(
                    width: 140,
                    child: Text(
                      '${t('调色盘影调', 'Palette Tone')}: ${_paletteTone.round()}',
                      style: theme.textTheme.bodySmall,
                    ),
                  ),
                  Expanded(
                    child: Slider(
                      value: _paletteTone,
                      min: -100,
                      max: 100,
                      divisions: 200,
                      onChanged: (v) => setState(() => _paletteTone = v),
                    ),
                  ),
                ],
              ),
              Row(
                children: [
                  SizedBox(
                    width: 140,
                    child: Text(
                      '${t('调色盘饱和度', 'Palette Sat')}: ${_paletteSaturation.round()}',
                      style: theme.textTheme.bodySmall,
                    ),
                  ),
                  Expanded(
                    child: Slider(
                      value: _paletteSaturation,
                      min: -100,
                      max: 100,
                      divisions: 200,
                      onChanged: (v) => setState(() => _paletteSaturation = v),
                    ),
                  ),
                ],
              ),
            ],
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(
                t(
                  '嵌入原图作为 src.image（支持系统相册无损“还原原图”）',
                  'Embed clean photo as src.image (enables Gallery "Revert to Original")',
                ),
              ),
              subtitle: Text(
                t(
                  '若原文件尚无 src.image，将当前纯净主图打包进尾块，确保相册可随时撤销或更换滤镜',
                  'Packages the clean base image into src.image if absent so ColorOS Gallery can revert or switch filters',
                ),
              ),
              value: _embedSrcImage,
              onChanged: (v) => setState(() => _embedSrcImage = v),
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                FilledButton.icon(
                  onPressed: _photoPath == null || _injecting
                      ? null
                      : _runInjectTail,
                  icon: _injecting
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.save_alt),
                  label: Text(
                    t(
                      '生成带 OPPO 滤镜尾块的照片',
                      'Generate Photo with OPPO Filter Tail',
                    ),
                  ),
                ),
                if (_injectedOutputPath != null) ...[
                  const SizedBox(width: 12),
                  Expanded(
                    child: Text(
                      '${t('已输出', 'Output')}: $_injectedOutputPath',
                      style: theme.textTheme.bodySmall?.copyWith(
                        fontFamily: 'monospace',
                        color: Colors.green.shade700,
                      ),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  IconButton(
                    tooltip: t('复制输出路径', 'Copy output path'),
                    icon: const Icon(Icons.copy, size: 18),
                    onPressed: () {
                      Clipboard.setData(
                        ClipboardData(text: _injectedOutputPath!),
                      );
                      ScaffoldMessenger.of(context).showSnackBar(
                        SnackBar(
                          content: Text(t('已复制输出路径', 'Copied output path')),
                        ),
                      );
                    },
                  ),
                ],
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildLutConverterCard(ThemeData theme) {
    final res = _lutResult;
    return Card(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(Icons.grain, color: theme.colorScheme.primary),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    t(
                      '2. .cube <-> .MS-LUT 色彩管理烘焙工作台',
                      '2. .cube <-> .MS-LUT Color-Managed 3D LUT Studio',
                    ),
                    style: theme.textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            SegmentedButton<bool>(
              segments: [
                ButtonSegment(
                  value: true,
                  icon: const Icon(Icons.transform),
                  label: Text(t('.cube → .MS-LUT', '.cube → .MS-LUT')),
                ),
                ButtonSegment(
                  value: false,
                  icon: const Icon(Icons.unarchive_outlined),
                  label: Text(t('.MS-LUT → .cube', '.MS-LUT → .cube')),
                ),
              ],
              selected: {_cubeToMslutMode},
              onSelectionChanged: (s) {
                setState(() {
                  _cubeToMslutMode = s.first;
                  _lutInputPath = null;
                  _lutResult = null;
                });
              },
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  child: Text(
                    _lutInputPath ??
                        (_cubeToMslutMode
                            ? t(
                                '请选择一个标准 Adobe .cube 3D LUT 文件',
                                'Select an Adobe .cube 3D LUT file',
                              )
                            : t(
                                '请选择一个 OPPO .MS-LUT 或 .bin 滤镜文件',
                                'Select an OPPO .MS-LUT or .bin LUT file',
                              )),
                    style: theme.textTheme.bodySmall?.copyWith(
                      fontFamily: _lutInputPath != null ? 'monospace' : null,
                    ),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                const SizedBox(width: 8),
                OutlinedButton.icon(
                  onPressed: _lutConverting ? null : _pickLutInput,
                  icon: const Icon(Icons.file_open_outlined, size: 18),
                  label: Text(t('选择 LUT 文件', 'Pick LUT file')),
                ),
              ],
            ),
            if (_cubeToMslutMode) ...[
              const SizedBox(height: 12),
              Row(
                children: [
                  Text(
                    t('目标网格尺寸 (Grid Size):', 'Target Grid Size:'),
                    style: theme.textTheme.bodySmall,
                  ),
                  const SizedBox(width: 12),
                  SegmentedButton<int>(
                    segments: const [
                      ButtonSegment(value: 32, label: Text('32³ (98,324 B)')),
                      ButtonSegment(value: 17, label: Text('17³ (14,759 B)')),
                    ],
                    selected: {_lutGridSize},
                    onSelectionChanged: (s) =>
                        setState(() => _lutGridSize = s.first),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(
                  t(
                    '启用 OPPO Display P3 <-> Rec.709 CSS Color 4 OkLCh 色域映射',
                    'Enable OPPO Display P3 <-> Rec.709 CSS Color 4 OkLCh Gamut Mapping',
                  ),
                ),
                subtitle: Text(
                  t(
                    '防止为 sRGB/Rec.709 设计的 .cube 滤镜在 OPPO 广色域管线中发生高饱和霓虹溢色',
                    'Prevents sRGB/Rec.709 .cube LUTs from oversaturating in OPPO Display P3 pipelines',
                  ),
                ),
                value: _gamutMapP3,
                onChanged: (v) => setState(() => _gamutMapP3 = v),
              ),
            ],
            const SizedBox(height: 8),
            Row(
              children: [
                FilledButton.icon(
                  onPressed: _lutInputPath == null || _lutConverting
                      ? null
                      : _runLutConversion,
                  icon: _lutConverting
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.autorenew),
                  label: Text(
                    _cubeToMslutMode
                        ? t('烘焙为 .MS-LUT', 'Bake to .MS-LUT')
                        : t('导出为 .cube', 'Export to .cube'),
                  ),
                ),
                if (res != null && res['success'] == true) ...[
                  const SizedBox(width: 12),
                  Expanded(
                    child: Text(
                      '${t('已生成', 'Generated')}: ${res['outputPath'] ?? _defaultLutOutputPath(_lutInputPath!)}',
                      style: theme.textTheme.bodySmall?.copyWith(
                        fontFamily: 'monospace',
                        color: Colors.green.shade700,
                      ),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ],
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildStatusBadge(ThemeData theme, String text, MaterialColor color) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: color.withValues(alpha: 0.4)),
      ),
      child: Text(
        text,
        style: theme.textTheme.labelSmall?.copyWith(
          color: color.shade700,
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }
}
