import 'dart:async';
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';
import 'package:flutter/scheduler.dart';

import 'ui/material/coloros_shaders.dart';
import 'ui/motion/morph_overlay.dart';
import 'ui/motion/spring_physics.dart';
import 'ui/primitives/coloros_widgets.dart';
import 'ui/primitives/smooth_shape.dart';
import 'ui/theme/coloros_tokens.dart';

class _DemoPhoto {
  const _DemoPhoto({
    required this.id,
    required this.title,
    required this.badge,
    required this.inputMb,
    required this.outputMb,
    required this.colors,
  });

  final int id;
  final String title;
  final String badge;
  final double inputMb;
  final double outputMb;
  final List<Color> colors;
}

const List<_DemoPhoto> _demoPhotos = <_DemoPhoto>[
  _DemoPhoto(
    id: 0,
    title: 'IMG_2401.dng',
    badge: 'RAW',
    inputMb: 52.35,
    outputMb: 22.89,
    colors: [Color(0xFF283E51), Color(0xFF4B79A1), Color(0xFF9AC5F4)],
  ),
  _DemoPhoto(
    id: 1,
    title: 'IMG_2402.heic',
    badge: 'Ultra HDR',
    inputMb: 8.42,
    outputMb: 6.18,
    colors: [Color(0xFFDA4453), Color(0xFF89216B), Color(0xFFF6A6B2)],
  ),
  _DemoPhoto(
    id: 2,
    title: 'IMG_2403.dng',
    badge: 'RAW',
    inputMb: 48.10,
    outputMb: 20.64,
    colors: [Color(0xFF134E5E), Color(0xFF71B280), Color(0xFFDCE35B)],
  ),
  _DemoPhoto(
    id: 3,
    title: 'IMG_2404.heic',
    badge: 'Ultra HDR',
    inputMb: 7.95,
    outputMb: 5.40,
    colors: [Color(0xFFF7971E), Color(0xFFFFD200), Color(0xFFFF6E7F)],
  ),
  _DemoPhoto(
    id: 4,
    title: 'IMG_2405.dng',
    badge: 'RAW',
    inputMb: 54.80,
    outputMb: 24.15,
    colors: [Color(0xFF373B44), Color(0xFF4286F4), Color(0xFF7F7FD5)],
  ),
  _DemoPhoto(
    id: 5,
    title: 'IMG_2406.heic',
    badge: 'Ultra HDR',
    inputMb: 9.10,
    outputMb: 6.72,
    colors: [Color(0xFF8E2DE2), Color(0xFF4A00E0), Color(0xFF00C9FF)],
  ),
  _DemoPhoto(
    id: 6,
    title: 'IMG_2407.dng',
    badge: 'RAW',
    inputMb: 45.60,
    outputMb: 19.38,
    colors: [Color(0xFFEB3349), Color(0xFFF45C43), Color(0xFFFAD0C4)],
  ),
  _DemoPhoto(
    id: 7,
    title: 'IMG_2408.heic',
    badge: 'Ultra HDR',
    inputMb: 6.84,
    outputMb: 4.92,
    colors: [Color(0xFF0F2027), Color(0xFF203A43), Color(0xFF2C5364)],
  ),
];

class ColorOsDemoPage extends StatefulWidget {
  const ColorOsDemoPage({
    super.key,
    required this.isDark,
    required this.onToggleDark,
  });

  final bool isDark;
  final VoidCallback onToggleDark;

  @override
  State<ColorOsDemoPage> createState() => _ColorOsDemoPageState();
}

class _ColorOsDemoPageState extends State<ColorOsDemoPage>
    with TickerProviderStateMixin {
  int _selectedTab = 0;
  bool _phoneViewport = true;

  // Settings toggles
  bool _losslessJxl = true;
  bool _preserveGainMap = true;
  bool _reversibleDenoise = false;
  int _previewMode = 0;
  static const _previewModes = ['无损 JXL', '保留原始 JPEG', '移除预览'];

  // Gallery selection & live counter simulation
  final Set<int> _selectedIds = <int>{0, 2};
  double _progress = 0.42;
  Timer? _progressTimer;
  int _importedCount = 8;

  // Overlay keys & controllers
  final GlobalKey _stageKey = GlobalKey();
  final GlobalKey _settingsBtnKey = GlobalKey();
  final GlobalKey _addBtnKey = GlobalKey();
  final GlobalKey _clearRowKey = GlobalKey();
  final GlobalKey _infoBtnKey = GlobalKey();
  final Map<int, GlobalKey> _resultCardKeys = <int, GlobalKey>{};

  late final SourceMorphController _settingsMorph;
  late final SourceMorphController _confirmMorph;
  late final SourceMorphController _detailMorph;

  Rect _settingsOrigin = Rect.zero;
  Rect _confirmOrigin = Rect.zero;
  Rect _detailOrigin = Rect.zero;
  _DemoPhoto? _detailPhoto;

  @override
  void initState() {
    super.initState();
    _settingsMorph = SourceMorphController(vsync: this);
    _confirmMorph = SourceMorphController(vsync: this);
    _detailMorph = SourceMorphController(vsync: this);
  }

  @override
  void dispose() {
    _progressTimer?.cancel();
    _settingsMorph.dispose();
    _confirmMorph.dispose();
    _detailMorph.dispose();
    super.dispose();
  }

  Rect? _rectInStage(GlobalKey key) {
    final stageBox =
        _stageKey.currentContext?.findRenderObject() as RenderBox?;
    final box = key.currentContext?.findRenderObject() as RenderBox?;
    if (stageBox == null || box == null || !box.hasSize) return null;
    final topLeft = box.localToGlobal(Offset.zero, ancestor: stageBox);
    return topLeft & box.size;
  }

  Size _stageSize() {
    final box = _stageKey.currentContext?.findRenderObject() as RenderBox?;
    if (box == null || !box.hasSize) return const Size(412, 860);
    return box.size;
  }

  Rect _settingsTargetRect(Size stage) {
    final w = math.min(stage.width - 36.0, 360.0);
    const h = 420.0;
    return Rect.fromLTWH(
      (stage.width - w) * 0.5,
      math.max(76.0, stage.height - h - 98.0),
      w,
      h,
    );
  }

  Rect _confirmTargetRect(Size stage) {
    final w = math.min(stage.width - 24.0, 364.0);
    const h = 236.0;
    return Rect.fromLTWH(
      (stage.width - w) * 0.5,
      stage.height - h - 22.0,
      w,
      h,
    );
  }

  Rect _detailTargetRect(Size stage) {
    final w = math.min(stage.width - 32.0, 372.0);
    const h = 336.0;
    return Rect.fromCenter(
      center: Offset(stage.width * 0.5, stage.height * 0.48),
      width: w,
      height: h,
    );
  }

  void _openSettingsPanel() {
    final stage = _stageSize();
    final target = _settingsTargetRect(stage);
    _settingsOrigin =
        _rectInStage(_settingsBtnKey) ??
        Rect.fromLTWH(20, stage.height - 76, 48, 48);
    if (!_settingsMorph.isVisible) {
      _settingsMorph.snap(
        SurfaceFrame.ofRect(_settingsOrigin, _settingsOrigin.shortestSide * 0.5, 0),
      );
    }
    _settingsMorph.animateTo(
      SurfaceFrame.ofRect(target, 32, 1),
      open: true,
    );
  }

  void _closeSettingsPanel() {
    _settingsOrigin = _rectInStage(_settingsBtnKey) ?? _settingsOrigin;
    _settingsMorph.animateTo(
      SurfaceFrame.ofRect(_settingsOrigin, _settingsOrigin.shortestSide * 0.5, 0),
      open: false,
    );
  }

  void _openConfirmDialog({GlobalKey? originKey}) {
    final stage = _stageSize();
    final target = _confirmTargetRect(stage);
    _confirmOrigin =
        (originKey != null ? _rectInStage(originKey) : null) ??
        Rect.fromCenter(
          center: Offset(stage.width * 0.5, target.center.dy + 28),
          width: target.width * 0.90,
          height: target.height * 0.90,
        );
    if (!_confirmMorph.isVisible) {
      _confirmMorph.snap(
        SurfaceFrame.ofRect(_confirmOrigin, 34, 0),
      );
    }
    _confirmMorph.animateTo(
      SurfaceFrame.ofRect(target, 38, 1),
      open: true,
    );
  }

  void _closeConfirmDialog() {
    final stage = _stageSize();
    final target = _confirmTargetRect(stage);
    final closeRect = Rect.fromCenter(
      center: Offset(stage.width * 0.5, target.center.dy + 28),
      width: target.width * 0.90,
      height: target.height * 0.90,
    );
    _confirmMorph.animateTo(
      SurfaceFrame.ofRect(closeRect, 34, 0),
      open: false,
    );
  }

  void _openDetail(_DemoPhoto photo, GlobalKey cardKey) {
    setState(() => _detailPhoto = photo);
    final stage = _stageSize();
    final target = _detailTargetRect(stage);
    _detailOrigin =
        _rectInStage(cardKey) ??
        Rect.fromCenter(
          center: Offset(stage.width * 0.5, stage.height * 0.5),
          width: stage.width - 36,
          height: 84,
        );
    _detailMorph.snap(SurfaceFrame.ofRect(_detailOrigin, 24, 0));
    _detailMorph.animateTo(SurfaceFrame.ofRect(target, 32, 1), open: true);
  }

  void _closeDetail() {
    final photo = _detailPhoto;
    final key = photo != null ? _resultCardKeys[photo.id] : null;
    final origin = (key != null ? _rectInStage(key) : null) ?? _detailOrigin;
    _detailMorph.animateTo(SurfaceFrame.ofRect(origin, 24, 0), open: false);
  }

  void _toggleSimulation() {
    if (_progressTimer != null) {
      _progressTimer?.cancel();
      _progressTimer = null;
      setState(() => _importedCount++);
      return;
    }
    setState(() {
      _importedCount++;
      _progress = 0.0;
    });
    _progressTimer = Timer.periodic(const Duration(milliseconds: 70), (timer) {
      if (!mounted) {
        timer.cancel();
        return;
      }
      setState(() {
        _progress += 0.025;
        if (_progress >= 1.0) {
          _progress = 1.0;
          timer.cancel();
          _progressTimer = null;
        }
      });
    });
  }

  @override
  Widget build(BuildContext context) {
    final tokens = ColorOsTokens.of(context);
    final screenW = MediaQuery.sizeOf(context).width;
    final isWide = screenW > 520;

    return Scaffold(
      backgroundColor: isWide
          ? (tokens.isDark ? const Color(0xFF0B0B0D) : const Color(0xFFE3E5E9))
          : tokens.backgroundWithCard,
      body: SafeArea(
        child: Column(
          children: [
            if (isWide)
              Padding(
                padding: const EdgeInsets.only(top: 10, bottom: 6),
                child: _ViewportTogglePill(
                  phoneViewport: _phoneViewport,
                  onChanged: (v) => setState(() => _phoneViewport = v),
                ),
              ),
            Expanded(
              child: Center(
                child: AnimatedContainer(
                  duration: const Duration(milliseconds: 260),
                  curve: Curves.easeOutCubic,
                  width: (isWide && _phoneViewport) ? 412 : double.infinity,
                  decoration: (isWide && _phoneViewport)
                      ? BoxDecoration(
                          borderRadius: BorderRadius.circular(42),
                          border: Border.all(
                            color: tokens.isDark
                                ? const Color(0x26FFFFFF)
                                : const Color(0x22000000),
                            width: 1,
                          ),
                          boxShadow: [
                            BoxShadow(
                              color: Colors.black.withValues(
                                alpha: tokens.isDark ? 0.65 : 0.16,
                              ),
                              blurRadius: 36,
                              offset: const Offset(0, 14),
                            ),
                          ],
                        )
                      : null,
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(
                      (isWide && _phoneViewport) ? 41 : 0,
                    ),
                    child: _buildStage(tokens),
                  ),
                ),
              ),
            ),
            if (isWide && _phoneViewport) const SizedBox(height: 12),
          ],
        ),
      ),
    );
  }

  Widget _buildStage(ColorOsTokens tokens) {
    final titleText = _selectedTab == 0 ? 'HDR Lab' : '结果';
    final selectedInput = _demoPhotos
        .where((p) => _selectedIds.contains(p.id))
        .fold<double>(0, (sum, p) => sum + p.inputMb);
    final selectedOutput = _demoPhotos
        .where((p) => _selectedIds.contains(p.id))
        .fold<double>(0, (sum, p) => sum + p.outputMb);
    final pctSaved = selectedInput > 0
        ? ((1 - selectedOutput / selectedInput) * 100).clamp(0.0, 99.9).toDouble()
        : 0.0;

    return ColoredBox(
      color: tokens.backgroundWithCard,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final stageSize = Size(constraints.maxWidth, constraints.maxHeight);
          return Stack(
            key: _stageKey,
            fit: StackFit.expand,
            children: [
              // Main scrolling content underneath floating top & bottom bars.
              AnimatedSwitcher(
                duration: const Duration(milliseconds: 220),
                child: _selectedTab == 0
                    ? _buildLabTab(
                        tokens,
                        selectedInput,
                        selectedOutput,
                        pctSaved,
                      )
                    : _buildResultsTab(tokens),
              ),

              // Floating top bar with VisualBaselineTitle + Light/Dark OLED & Info circles.
              Positioned(
                top: 0,
                left: 0,
                right: 0,
                child: Container(
                  padding: const EdgeInsets.fromLTRB(22, 16, 18, 12),
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      colors: [
                        tokens.backgroundWithCard.withValues(alpha: 0.94),
                        tokens.backgroundWithCard.withValues(alpha: 0.65),
                        tokens.backgroundWithCard.withValues(alpha: 0.0),
                      ],
                    ),
                  ),
                  child: Row(
                    children: [
                      Expanded(
                        child: VisualBaselineTitle(
                          text: titleText,
                          style: ColorOsText.displayS(tokens.labelPrimary),
                        ),
                      ),
                      ColorOsIconCircle(
                        icon: widget.isDark
                            ? Icons.light_mode_rounded
                            : Icons.dark_mode_rounded,
                        tooltip: widget.isDark ? '切换浅色' : '切换深色 OLED',
                        size: 42,
                        enableDragDeform: false,
                        onTap: widget.onToggleDark,
                      ),
                      const SizedBox(width: 8),
                      KeyedSubtree(
                        key: _infoBtnKey,
                        child: ColorOsIconCircle(
                          icon: Icons.info_outline_rounded,
                          tooltip: '渲染后端信息',
                          size: 42,
                          enableDragDeform: false,
                          onTap: () => _openConfirmDialog(
                            originKey: _infoBtnKey,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),

              // Floating bottom capsule bar sharing a single BackdropGroup.
              Positioned(
                left: 0,
                right: 0,
                bottom: 0,
                child: ColorOsFloatingBottomBar(
                  selectedIndex: _selectedTab,
                  settingsKey: _settingsBtnKey,
                  addKey: _addBtnKey,
                  onSelect: (i) => setState(() => _selectedTab = i),
                  onSettingsTap: _openSettingsPanel,
                  onAddTap: _toggleSimulation,
                ),
              ),

              // Interruptible morphing Settings Panel.
              MorphOverlayHost(
                controller: _settingsMorph,
                targetRect: _settingsTargetRect(stageSize),
                isDark: tokens.isDark,
                preset: ColorOsGlassPreset.floatingPanel,
                onDismiss: _closeSettingsPanel,
                onReopen: _openSettingsPanel,
                child: _buildSettingsOverlayBody(tokens),
              ),

              // Interruptible morphing Concentric Confirm Dialog.
              MorphOverlayHost(
                controller: _confirmMorph,
                targetRect: _confirmTargetRect(stageSize),
                isDark: tokens.isDark,
                preset: ColorOsGlassPreset.dialog,
                onDismiss: _closeConfirmDialog,
                onReopen: () => _openConfirmDialog(),
                child: ColorOsConcentricConfirmBody(
                  title: '清空当前队列？',
                  message: ColorOsText.formatMixedText(
                    '将移除已选${_selectedIds.length}项待转换素材，不影响系统相册原图。'
                    '外圆角 38 dp = 内胶囊 24 dp + 边距 14 dp。',
                  ),
                  negativeText: '取消',
                  positiveText: '清空队列',
                  destructive: true,
                  onCancel: _closeConfirmDialog,
                  onConfirm: () {
                    setState(_selectedIds.clear);
                    _closeConfirmDialog();
                  },
                ),
              ),

              // Interruptible morphing Result Detail sheet.
              if (_detailPhoto != null)
                MorphOverlayHost(
                  controller: _detailMorph,
                  targetRect: _detailTargetRect(stageSize),
                  isDark: tokens.isDark,
                  preset: ColorOsGlassPreset.floatingPanel,
                  onDismiss: _closeDetail,
                  onReopen: () {
                    final p = _detailPhoto;
                    final k = p != null ? _resultCardKeys[p.id] : null;
                    if (p != null && k != null) _openDetail(p, k);
                  },
                  child: _buildDetailOverlayBody(tokens, _detailPhoto!),
                ),
            ],
          );
        },
      ),
    );
  }

  Widget _buildLabTab(
    ColorOsTokens tokens,
    double selectedInput,
    double selectedOutput,
    double pctSaved,
  ) {
    return ListView(
      key: const ValueKey('tab_lab'),
      padding: const EdgeInsets.fromLTRB(18, 86, 18, 108),
      children: [
        // Live status summary pill
        ClipPath(
          clipper: const SmoothRoundedClipper(radius: 20),
          child: ColoredBox(
            color: tokens.card,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          ColorOsText.formatMixedText(
                            _selectedIds.isEmpty
                                ? '轻点或横滑照片网格触发 Duffing 波浪多选'
                                : '已选${_selectedIds.length}项 · 预计减小 ${pctSaved.toStringAsFixed(1)}%',
                          ),
                          style: ColorOsText.bodyS(tokens.labelSecondary),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          selectedInput > 0
                              ? ColorOsText.formatMixedText(
                                  '${selectedInput.toStringAsFixed(2)} MB → ${selectedOutput.toStringAsFixed(2)} MB',
                                )
                              : ColorOsText.formatMixedText(
                                  '当前队列共$_importedCount项 · 着色器${ColorOsShaders.instance.isReady ? "已就绪" : "降级回退"}',
                                ),
                          style: ColorOsText.metricInline(
                            tokens.labelPrimary,
                            size: 16,
                          ),
                        ),
                      ],
                    ),
                  ),
                  Text(
                    '${(_progress * 100).round()}%',
                    style: ColorOsText.tabularCounter(
                      tokens.primary,
                      size: 15,
                      weight: FontWeight.w600,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),

        const ColorOsGroupHeader(title: 'DUFFING 弹性多选网格（点击或横向扫选）'),
        _DuffingPhotoGrid(
          photos: _demoPhotos,
          selectedIds: _selectedIds,
          onToggle: (id) {
            setState(() {
              if (!_selectedIds.add(id)) _selectedIds.remove(id);
            });
          },
          onSwipeSelect: (id) {
            if (_selectedIds.add(id)) setState(() {});
          },
        ),

        const ColorOsGroupHeader(title: '编码与预览选项'),
        ColorOsGroupCard(
          children: [
            ColorOsSwitchRow(
              title: '无损 JPEG XL DNG',
              subtitle: '写入 DNG 1.7.1 (Compression=52546)',
              value: _losslessJxl,
              onChanged: (v) => setState(() => _losslessJxl = v),
            ),
            const ColorOsDivider(),
            ColorOsSwitchRow(
              title: '保留 HDR Gain Map',
              subtitle: '兼容 ISO 21496-1 与 Ultra HDR',
              value: _preserveGainMap,
              onChanged: (v) => setState(() => _preserveGainMap = v),
            ),
            const ColorOsDivider(),
            ColorOsSwitchRow(
              title: '可逆降噪载荷',
              subtitle: '支持逐 bit 还原原始 Bayer 数据',
              value: _reversibleDenoise,
              onChanged: (v) => setState(() => _reversibleDenoise = v),
            ),
            const ColorOsDivider(),
            ColorOsSettingRow(
              title: '内嵌预览策略',
              value: _previewModes[_previewMode],
              showSpinnerArrows: true,
              onTap: () => setState(
                () => _previewMode = (_previewMode + 1) % _previewModes.length,
              ),
            ),
          ],
        ),

        const ColorOsGroupHeader(title: '同心圆角弹窗演示'),
        ColorOsGroupCard(
          children: [
            KeyedSubtree(
              key: _clearRowKey,
              child: ColorOsSettingRow(
                title: '清空队列（同心弹窗演示）',
                titleColor: tokens.error,
                showChevron: true,
                onTap: () => _openConfirmDialog(originKey: _clearRowKey),
              ),
            ),
          ],
        ),
      ],
    );
  }

  Widget _buildResultsTab(ColorOsTokens tokens) {
    return ListView(
      key: const ValueKey('tab_results'),
      padding: const EdgeInsets.fromLTRB(18, 86, 18, 108),
      children: [
        const ColorOsGroupHeader(title: '排版对照：比例数字 vs 等宽计数器'),
        ColorOsGroupCard(
          children: [
            Padding(
              padding: const EdgeInsets.all(18),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '行内比例数字（-0.011em 紧字距）',
                    style: ColorOsText.bodyS(tokens.labelSecondary),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    ColorOsText.formatMixedText('52.35 MB → 22.89 MB（减小 56.3%）'),
                    style: ColorOsText.metricInline(
                      tokens.labelPrimary,
                      size: 18,
                    ),
                  ),
                  const SizedBox(height: 14),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Text(
                        '等宽实时进度（tnum 防抖动）',
                        style: ColorOsText.bodyS(tokens.labelSecondary),
                      ),
                      Text(
                        '${(_progress * 100).round().toString().padLeft(3, '0')}%',
                        style: ColorOsText.tabularCounter(
                          tokens.primary,
                          size: 14,
                          weight: FontWeight.w600,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  ClipRRect(
                    borderRadius: BorderRadius.circular(4),
                    child: LinearProgressIndicator(
                      value: _progress,
                      minHeight: 5,
                      backgroundColor: tokens.chipGroupBg,
                      valueColor: AlwaysStoppedAnimation<Color>(tokens.primary),
                    ),
                  ),
                  const SizedBox(height: 10),
                  Text(
                    ColorOsText.formatMixedText(
                      '点击右下角「+」体验弹性果冻按钮并启动进度模拟',
                    ),
                    style: ColorOsText.bodyS(tokens.labelTertiary),
                  ),
                ],
              ),
            ),
          ],
        ),
        const ColorOsGroupHeader(title: '点击卡片 → 一镜到底展开详情'),
        for (final photo in _demoPhotos.take(4)) ...[
          _buildResultCard(tokens, photo),
          const SizedBox(height: 10),
        ],
      ],
    );
  }

  Widget _buildResultCard(ColorOsTokens tokens, _DemoPhoto photo) {
    final cardKey = _resultCardKeys.putIfAbsent(photo.id, GlobalKey.new);
    final saved = ((1 - photo.outputMb / photo.inputMb) * 100).toStringAsFixed(
      1,
    );
    return KeyedSubtree(
      key: cardKey,
      child: GestureDetector(
        onTap: () => _openDetail(photo, cardKey),
        child: ClipPath(
          clipper: const SmoothRoundedClipper(radius: 24),
          child: ColoredBox(
            color: tokens.card,
            child: Padding(
              padding: const EdgeInsets.all(14),
              child: Row(
                children: [
                  ClipPath(
                    clipper: const SmoothRoundedClipper(radius: 14),
                    child: Container(
                      width: 56,
                      height: 56,
                      decoration: BoxDecoration(
                        gradient: LinearGradient(
                          begin: Alignment.topLeft,
                          end: Alignment.bottomRight,
                          colors: photo.colors,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 14),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          photo.title,
                          style: ColorOsText.headlineXs(tokens.labelPrimary),
                        ),
                        const SizedBox(height: 3),
                        Text(
                          ColorOsText.formatMixedText(
                            '${photo.inputMb.toStringAsFixed(2)} MB → ${photo.outputMb.toStringAsFixed(2)} MB · 省 $saved%',
                          ),
                          style: ColorOsText.metricInline(
                            tokens.labelSecondary,
                            size: 13,
                          ),
                        ),
                      ],
                    ),
                  ),
                  Text(
                    photo.badge,
                    style: ColorOsText.bodyS(tokens.primary).copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildSettingsOverlayBody(ColorOsTokens tokens) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(18, 18, 18, 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  '悬浮毛玻璃设置面板',
                  style: ColorOsText.headlineS(tokens.labelPrimary),
                ),
              ),
              IconButton(
                onPressed: _closeSettingsPanel,
                icon: Icon(Icons.close_rounded, color: tokens.labelSecondary),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            ColorOsText.formatMixedText(
              '使用 6 轴闭合解析弹簧从底部齿轮按钮展开。关闭动画途中轻点卡片可无缝反向弹回。',
            ),
            style: ColorOsText.bodyS(tokens.labelSecondary),
          ),
          const SizedBox(height: 14),
          ColorOsGroupCard(
            cornerRadius: 22,
            color: tokens.isDark
                ? const Color(0x20FFFFFF)
                : const Color(0x99FFFFFF),
            children: [
              ColorOsSwitchRow(
                title: '无损 JPEG XL',
                value: _losslessJxl,
                onChanged: (v) => setState(() => _losslessJxl = v),
              ),
              const ColorOsDivider(),
              ColorOsSwitchRow(
                title: '保留 Gain Map',
                value: _preserveGainMap,
                onChanged: (v) => setState(() => _preserveGainMap = v),
              ),
              const ColorOsDivider(),
              ColorOsSettingRow(
                title: '浅色 / 深色 OLED',
                value: widget.isDark ? '深色 OLED' : '浅色磨砂',
                showChevron: true,
                onTap: widget.onToggleDark,
              ),
            ],
          ),
          const Spacer(),
          Text(
            ColorOsShaders.instance.isReady
                ? 'GPU GLSL Shaders: sdf_shadow + bevel_rim + coui_glass'
                : 'Fallback Renderer (shader unavailable)',
            style: ColorOsText.tabularCounter(tokens.labelTertiary, size: 11),
            textAlign: TextAlign.center,
          ),
        ],
      ),
    );
  }

  Widget _buildDetailOverlayBody(ColorOsTokens tokens, _DemoPhoto photo) {
    final saved = ((1 - photo.outputMb / photo.inputMb) * 100).toStringAsFixed(
      1,
    );
    return Padding(
      padding: const EdgeInsets.all(20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          ClipPath(
            clipper: const SmoothRoundedClipper(radius: 20),
            child: Container(
              height: 138,
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                  colors: photo.colors,
                ),
              ),
              alignment: Alignment.bottomLeft,
              padding: const EdgeInsets.all(14),
              child: Text(
                photo.badge,
                style: ColorOsText.headlineXs(Colors.white),
              ),
            ),
          ),
          const SizedBox(height: 16),
          Text(
            photo.title,
            style: ColorOsText.headlineS(tokens.labelPrimary),
          ),
          const SizedBox(height: 6),
          Text(
            ColorOsText.formatMixedText(
              '原始体积 ${photo.inputMb.toStringAsFixed(2)} MB → 无损输出 ${photo.outputMb.toStringAsFixed(2)} MB（体积减小 $saved%）',
            ),
            style: ColorOsText.metricInline(tokens.labelSecondary, size: 14),
          ),
          const Spacer(),
          GestureDetector(
            onTap: _closeDetail,
            child: ClipPath(
              clipper: const SmoothRoundedClipper(radius: 24),
              child: ColoredBox(
                color: tokens.buttonSubBg,
                child: SizedBox(
                  height: 48,
                  child: Center(
                    child: Text(
                      '收起详情',
                      style: ColorOsText.buttonMedium(tokens.labelPrimary),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _ViewportTogglePill extends StatelessWidget {
  const _ViewportTogglePill({
    required this.phoneViewport,
    required this.onChanged,
  });

  final bool phoneViewport;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    final tokens = ColorOsTokens.of(context);
    return ClipPath(
      clipper: const SmoothRoundedClipper(radius: 20),
      child: ColoredBox(
        color: tokens.card,
        child: Padding(
          padding: const EdgeInsets.all(4),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              _seg(tokens, '手机视口 (412 dp)', phoneViewport, () => onChanged(true)),
              _seg(tokens, '桌面自适应', !phoneViewport, () => onChanged(false)),
            ],
          ),
        ),
      ),
    );
  }

  Widget _seg(
    ColorOsTokens tokens,
    String label,
    bool active,
    VoidCallback onTap,
  ) {
    return GestureDetector(
      onTap: onTap,
      child: ClipPath(
        clipper: const SmoothRoundedClipper(radius: 16),
        child: ColoredBox(
          color: active ? tokens.primary : Colors.transparent,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
            child: Text(
              label,
              style: ColorOsText.bodyS(
                active ? Colors.white : tokens.labelSecondary,
              ).copyWith(fontWeight: FontWeight.w500),
            ),
          ),
        ),
      ),
    );
  }
}

/// Interactive 8-tile photo grid driven by [DuffingCellController] with zero
/// `setState` during ripple motion.
class _DuffingPhotoGrid extends StatefulWidget {
  const _DuffingPhotoGrid({
    required this.photos,
    required this.selectedIds,
    required this.onToggle,
    required this.onSwipeSelect,
  });

  final List<_DemoPhoto> photos;
  final Set<int> selectedIds;
  final ValueChanged<int> onToggle;
  final ValueChanged<int> onSwipeSelect;

  @override
  State<_DuffingPhotoGrid> createState() => _DuffingPhotoGridState();
}

class _DuffingPhotoGridState extends State<_DuffingPhotoGrid>
    with SingleTickerProviderStateMixin {
  final DuffingCellController _controller = DuffingCellController();
  final ValueNotifier<int> _frameTick = ValueNotifier<int>(0);
  late final Ticker _ticker;
  int? _lastHovered;
  bool _movedBeyondSlop = false;
  Offset _downPos = Offset.zero;
  double _nowMs = 0.0;
  Duration _lastElapsed = Duration.zero;
  Size _gridSize = Size.zero;

  static const int _cols = 4;
  static const double _gap = 8.0;

  @override
  void initState() {
    super.initState();
    _ticker = createTicker((elapsed) {
      final dtMs = _lastElapsed == Duration.zero
          ? 16.6
          : (elapsed - _lastElapsed).inMicroseconds / 1000.0;
      _lastElapsed = elapsed;
      _nowMs += dtMs;
      _controller.advance(_nowMs);
      _frameTick.value++;
      if (!_controller.hasRunningAnimations) {
        _ticker.stop();
        _lastElapsed = Duration.zero;
      }
    });
  }

  @override
  void dispose() {
    _ticker.dispose();
    _frameTick.dispose();
    super.dispose();
  }

  int? _hitTest(Offset local) {
    if (_gridSize.width <= 0 || _gridSize.height <= 0) return null;
    final cellW = (_gridSize.width - _gap * (_cols - 1)) / _cols;
    final cellH = cellW * 1.12;
    final col = (local.dx / (cellW + _gap)).floor();
    final row = (local.dy / (cellH + _gap)).floor();
    if (col < 0 || col >= _cols || row < 0 || row >= 2) return null;
    final idx = row * _cols + col;
    if (idx < 0 || idx >= widget.photos.length) return null;
    return widget.photos[idx].id;
  }

  void _ensureTicker() {
    if (!_ticker.isActive) {
      _lastElapsed = Duration.zero;
      _ticker.start();
    }
  }

  @override
  Widget build(BuildContext context) {
    final tokens = ColorOsTokens.of(context);
    return LayoutBuilder(
      builder: (context, constraints) {
        final cellW = (constraints.maxWidth - _gap * (_cols - 1)) / _cols;
        final cellH = cellW * 1.12;
        final totalH = cellH * 2 + _gap;
        _gridSize = Size(constraints.maxWidth, totalH);

        return Listener(
          onPointerDown: (e) {
            _downPos = e.localPosition;
            _movedBeyondSlop = false;
            final id = _hitTest(e.localPosition);
            _lastHovered = id;
            if (id != null) {
              _controller.begin(id, e.localPosition.dx, e.localPosition.dy, _nowMs);
              _frameTick.value++;
              _ensureTicker();
            }
          },
          onPointerMove: (e) {
            final d = e.localPosition - _downPos;
            if (!_movedBeyondSlop &&
                math.sqrt(d.dx * d.dx + d.dy * d.dy) > 10.0) {
              _movedBeyondSlop = true;
              if (_lastHovered != null) widget.onSwipeSelect(_lastHovered!);
            }
            final id = _hitTest(e.localPosition);
            _controller.move(id, e.localPosition.dx, e.localPosition.dy, _nowMs);
            if (_movedBeyondSlop && id != null && id != _lastHovered) {
              widget.onSwipeSelect(id);
            }
            _lastHovered = id;
            _frameTick.value++;
            _ensureTicker();
          },
          onPointerUp: (_) {
            if (!_movedBeyondSlop && _lastHovered != null) {
              widget.onToggle(_lastHovered!);
            }
            _controller.end(_nowMs);
            _lastHovered = null;
            _ensureTicker();
          },
          onPointerCancel: (_) {
            _controller.end(_nowMs);
            _lastHovered = null;
            _ensureTicker();
          },
          child: SizedBox(
            height: totalH,
            child: ValueListenableBuilder<int>(
              valueListenable: _frameTick,
              builder: (context, _, _) {
                final ordered = List<_DemoPhoto>.from(widget.photos)
                  ..sort((a, b) {
                    final za = _controller.poseFor(a.id).zIndex;
                    final zb = _controller.poseFor(b.id).zIndex;
                    return za.compareTo(zb);
                  });

                return Stack(
                  clipBehavior: Clip.none,
                  children: [
                    for (final photo in ordered)
                      _buildTile(tokens, photo, cellW, cellH),
                  ],
                );
              },
            ),
          ),
        );
      },
    );
  }

  Widget _buildTile(
    ColorOsTokens tokens,
    _DemoPhoto photo,
    double cellW,
    double cellH,
  ) {
    final col = photo.id % _cols;
    final row = photo.id ~/ _cols;
    final pose = _controller.poseFor(photo.id);
    final selected = widget.selectedIds.contains(photo.id);

    return Positioned(
      left: col * (cellW + _gap),
      top: row * (cellH + _gap),
      width: cellW,
      height: cellH,
      child: Transform(
        alignment: Alignment.center,
        transform: Matrix4.identity()
          ..translateByDouble(pose.offsetXDp, pose.offsetYDp, 0.0, 1.0)
          ..rotateZ(pose.tiltDegrees * math.pi / 180.0)
          ..scaleByDouble(pose.scale, pose.scale, 1.0, 1.0),
        child: Container(
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(16),
            boxShadow: pose.elevationDp > 0.2
                ? [
                    BoxShadow(
                      color: Colors.black.withValues(alpha: 0.26 * pose.lift),
                      blurRadius: pose.elevationDp * 1.4,
                      offset: Offset(0, pose.elevationDp * 0.5),
                    ),
                  ]
                : null,
          ),
          child: ClipPath(
            clipper: const SmoothRoundedClipper(radius: 16),
            child: Stack(
              fit: StackFit.expand,
              children: [
                DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                      colors: photo.colors,
                    ),
                  ),
                ),
                // Format pill
                Positioned(
                  left: 6,
                  top: 6,
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 6,
                      vertical: 2,
                    ),
                    decoration: BoxDecoration(
                      color: Colors.black.withValues(alpha: 0.42),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Text(
                      photo.badge == 'Ultra HDR' ? 'HDR' : photo.badge,
                      style: const TextStyle(
                        fontSize: 9.5,
                        fontWeight: FontWeight.w600,
                        color: Colors.white,
                      ),
                    ),
                  ),
                ),
                // Selection check badge
                Positioned(
                  right: 6,
                  bottom: 6,
                  child: Container(
                    width: 22,
                    height: 22,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: selected
                          ? tokens.primary
                          : Colors.black.withValues(alpha: 0.26),
                      border: Border.all(
                        color: Colors.white.withValues(alpha: 0.92),
                        width: 1.5,
                      ),
                    ),
                    child: selected
                        ? const Icon(
                            Icons.check_rounded,
                            size: 14,
                            color: Colors.white,
                          )
                        : null,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
