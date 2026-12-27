import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import 'ui/material.dart';
import 'ui/material/coloros_shaders.dart';
import 'ui/motion/duffing_grid.dart';
import 'ui/motion/morph_overlay.dart';
import 'ui/primitives/coloros_action.dart';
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

enum _Panel { settings, confirm, detail, info }

enum _ImportState { idle, running, paused }

class _ColorOsDemoPageState extends State<ColorOsDemoPage>
    with TickerProviderStateMixin {
  int _selectedTab = 0;
  bool _phoneViewport = false;

  bool _losslessJxl = true;
  bool _preserveGainMap = true;
  bool _reversibleDenoise = false;
  int _previewMode = 0;
  static const _previewModes = ['无损 JXL', '保留原始 JPEG', '移除预览'];

  final _selectedIds = ValueNotifier(<int>{0, 2});
  final _percent = ValueNotifier(42);
  late final AnimationController _progress;
  final _importedCount = ValueNotifier(_demoPhotos.length);
  final _importState = ValueNotifier(_ImportState.idle);

  final _stageKey = GlobalKey();
  final _settingsBtnKey = GlobalKey();
  final _clearRowKey = GlobalKey();
  final _infoBtnKey = GlobalKey();
  final _resultCardKeys = <int, GlobalKey>{};

  late final SourceMorphController _morph;
  _Panel? _panel;
  late GlobalKey _sourceKey;
  late Rect _source;
  late Rect _safeArea;
  late _DemoPhoto _detailPhoto;

  @override
  void initState() {
    super.initState();
    _progress = AnimationController(
      vsync: this,
      value: 0.42,
      duration: const Duration(milliseconds: 2800),
    )..addListener(() => _percent.value = (_progress.value * 100).round());
    _morph = SourceMorphController(
      vsync: this,
      onSettled: (open) {
        if (!open) setState(() => _panel = null);
      },
    );
  }

  @override
  void dispose() {
    _progress.dispose();
    _percent.dispose();
    _importedCount.dispose();
    _importState.dispose();
    _selectedIds.dispose();
    _morph.dispose();
    super.dispose();
  }

  Rect? _sourceRect() {
    final stage = _stageKey.currentContext?.findRenderObject() as RenderBox?;
    final box = _sourceKey.currentContext?.findRenderObject() as RenderBox?;
    if (stage == null || box == null || !box.hasSize) return null;
    return box.localToGlobal(Offset.zero, ancestor: stage) & box.size;
  }

  SurfaceFrame _target(_Panel panel) {
    final (width, height) = switch (panel) {
      _Panel.settings => (360.0, 304.0),
      _Panel.confirm => (364.0, 196.0),
      _Panel.detail => (372.0, 352.0),
      _Panel.info => (360.0, 272.0),
    };
    final bounds = _safeArea.deflate(12);
    final w = math.min(bounds.width, width);
    final h = math.min(bounds.height, height);
    final top = switch (panel) {
      _Panel.settings => math.max(bounds.top, bounds.bottom - h - 76),
      _Panel.confirm => bounds.bottom - h,
      _ => bounds.center.dy - h / 2,
    };
    return SurfaceFrame.ofRect(
      Rect.fromLTWH(bounds.center.dx - w / 2, top, w, h),
      panel == _Panel.confirm ? 38 : 32,
      1,
    );
  }

  SurfaceFrame _origin(Rect rect) =>
      SurfaceFrame.ofRect(rect, math.min(24, rect.shortestSide / 2), 0);

  void _open(_Panel panel, GlobalKey key) {
    _sourceKey = key;
    _source = _sourceRect()!;
    final target = _target(panel);
    if (MediaQuery.disableAnimationsOf(context)) {
      _morph.snap(target);
    } else {
      _morph.snap(_origin(_source));
      _morph.animateTo(target, open: true);
    }
    setState(() => _panel = panel);
  }

  void _closePanel() {
    if (!_morph.targetOpen) return;
    if (MediaQuery.disableAnimationsOf(context)) {
      _morph.clear();
      setState(() => _panel = null);
    } else {
      _morph.animateTo(_origin(_sourceRect() ?? _source), open: false);
    }
  }

  void _simulateImport() {
    final state = _importState.value;
    if (state == _ImportState.running) {
      _progress.stop();
      _importState.value = _ImportState.paused;
      return;
    }
    if (state == _ImportState.idle) _importedCount.value++;
    _importState.value = _ImportState.running;
    _progress.forward(from: state == _ImportState.idle ? 0 : null).then((_) {
      _importState.value = _ImportState.idle;
    });
  }

  Widget _importButton() {
    return ValueListenableBuilder<_ImportState>(
      valueListenable: _importState,
      builder: (context, state, _) {
        final (icon, label) = switch (state) {
          _ImportState.idle => (Icons.add_rounded, '模拟导入'),
          _ImportState.running => (Icons.pause_rounded, '暂停模拟导入'),
          _ImportState.paused => (Icons.play_arrow_rounded, '继续模拟导入'),
        };
        return ColorOsIconCircle(
          icon: icon,
          tooltip: label,
          onTap: _simulateImport,
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final tokens = ColorOsTokens.of(context);
    final screen = MediaQuery.sizeOf(context);
    final isDesktop = switch (defaultTargetPlatform) {
      TargetPlatform.macOS ||
      TargetPlatform.windows ||
      TargetPlatform.linux => true,
      _ => false,
    };
    final showPreviewControls =
        isDesktop && screen.width >= 560 && screen.height >= 420;
    final framed = showPreviewControls && _phoneViewport;
    final modal = _panel != null;

    return PopScope(
      canPop: !modal,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && modal) _closePanel();
      },
      child: CallbackShortcuts(
        bindings: {
          if (modal)
            const SingleActivator(LogicalKeyboardKey.escape): _closePanel,
        },
        child: Focus(
          autofocus: true,
          child: Scaffold(
            backgroundColor: framed
                ? (tokens.isDark
                      ? const Color(0xFF0B0B0D)
                      : const Color(0xFFE3E5E9))
                : tokens.backgroundWithCard,
            body: Column(
              children: [
                if (showPreviewControls)
                  Padding(
                    padding: const EdgeInsets.only(top: 10, bottom: 6),
                    child: _ViewportTogglePill(
                      phoneViewport: _phoneViewport,
                      onChanged: (v) => setState(() => _phoneViewport = v),
                    ),
                  ),
                Expanded(
                  child: Center(
                    child: Container(
                      width: framed ? 412 : screen.width,
                      margin: EdgeInsets.only(bottom: framed ? 12 : 0),
                      decoration: BoxDecoration(
                        color: tokens.backgroundWithCard,
                        borderRadius: BorderRadius.circular(framed ? 38 : 0),
                        border: framed
                            ? Border.all(color: tokens.divider)
                            : null,
                      ),
                      clipBehavior: framed ? Clip.antiAlias : Clip.none,
                      child: LayoutBuilder(
                        builder: (context, constraints) =>
                            _buildStage(context, constraints.biggest, tokens),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildStage(BuildContext context, Size size, ColorOsTokens tokens) {
    final insets = MediaQuery.paddingOf(context);
    _safeArea = insets.deflateRect(Offset.zero & size);
    final dualColumn =
        _safeArea.width >= 720 && _safeArea.width >= _safeArea.height;
    final maxWidth = dualColumn ? 944.0 : 680.0;
    final margin = math.max(18.0, (_safeArea.width - maxWidth) / 2);
    final compact = _safeArea.height < 450;
    final headerGap = compact ? 4.0 : 14.0;
    final listPadding = EdgeInsets.fromLTRB(
      insets.left + margin,
      insets.top + headerGap + 64,
      insets.right + margin,
      insets.bottom + 94,
    );
    final panel = _panel;
    return Stack(
      key: _stageKey,
      fit: StackFit.expand,
      children: [
        ExcludeFocus(
          excluding: panel != null,
          child: ExcludeSemantics(
            excluding: panel != null,
            child: Stack(
              fit: StackFit.expand,
              children: [
                AnimatedSwitcher(
                  duration: const Duration(milliseconds: 180),
                  layoutBuilder: (current, previous) => Stack(
                    fit: StackFit.expand,
                    children: [
                      if (previous.isNotEmpty)
                        IgnorePointer(child: previous.last),
                      ?current,
                    ],
                  ),
                  child: _selectedTab == 0
                      ? _buildLabTab(tokens, listPadding, dualColumn)
                      : _buildResultsTab(tokens, listPadding, dualColumn),
                ),
                Positioned(
                  top: 0,
                  left: 0,
                  right: 0,
                  child: DecoratedBox(
                    decoration: _edgeFade(tokens, top: true),
                    child: Padding(
                      padding: EdgeInsets.fromLTRB(
                        listPadding.left + 4,
                        insets.top + headerGap,
                        listPadding.right,
                        18,
                      ),
                      child: Row(
                        children: [
                          Expanded(
                            child: VisualBaselineTitle(
                              text: _selectedTab == 0 ? 'HDR Lab' : '结果',
                              style: ColorOsText.displayS(tokens.labelPrimary),
                            ),
                          ),
                          // The header fades to an opaque background above the list.
                          ColorOsIconCircle(
                            icon: widget.isDark
                                ? Icons.light_mode_rounded
                                : Icons.dark_mode_rounded,
                            tooltip: widget.isDark ? '切换浅色' : '切换深色 OLED',
                            size: 44,
                            blurEnabled: false,
                            enableDragDeform: false,
                            onTap: widget.onToggleDark,
                          ),
                          const SizedBox(width: 8),
                          KeyedSubtree(
                            key: _infoBtnKey,
                            child: ColorOsIconCircle(
                              icon: Icons.info_outline_rounded,
                              tooltip: '渲染后端信息',
                              size: 44,
                              blurEnabled: false,
                              enableDragDeform: false,
                              onTap: () => _open(_Panel.info, _infoBtnKey),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
                Positioned(
                  left: 0,
                  right: 0,
                  bottom: 0,
                  child: DecoratedBox(
                    decoration: _edgeFade(tokens, top: false),
                    child: Padding(
                      padding: EdgeInsets.only(
                        top: 16,
                        left: insets.left,
                        right: insets.right,
                        bottom: insets.bottom,
                      ),
                      child: Center(
                        child: ConstrainedBox(
                          constraints: BoxConstraints(
                            maxWidth: _safeArea.width < 600
                                ? _safeArea.width
                                : 340,
                          ),
                          child: ColorOsFloatingBottomBar(
                            selectedIndex: _selectedTab,
                            settingsKey: _settingsBtnKey,
                            onSelect: (i) {
                              if (_selectedTab != i) {
                                setState(() => _selectedTab = i);
                              }
                            },
                            onSettingsTap: () =>
                                _open(_Panel.settings, _settingsBtnKey),
                            accessory: _importButton(),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
        if (panel != null)
          MorphOverlayHost(
            controller: _morph,
            target: _target(panel),
            isDark: tokens.isDark,
            preset: panel == _Panel.confirm
                ? ColorOsGlassPreset.dialog
                : ColorOsGlassPreset.floatingPanel,
            onDismiss: _closePanel,
            child: _panelBody(panel, tokens),
          ),
      ],
    );
  }

  BoxDecoration _edgeFade(ColorOsTokens tokens, {required bool top}) {
    final color = tokens.backgroundWithCard;
    return BoxDecoration(
      gradient: LinearGradient(
        begin: top ? Alignment.topCenter : Alignment.bottomCenter,
        end: top ? Alignment.bottomCenter : Alignment.topCenter,
        colors: [
          color,
          color.withValues(alpha: top ? 1 : 0.97),
          color.withValues(alpha: 0),
        ],
        stops: [0, top ? 0.84 : 0.76, 1],
      ),
    );
  }

  Widget _panelBody(_Panel panel, ColorOsTokens tokens) {
    return switch (panel) {
      _Panel.confirm => ColorOsConcentricConfirmBody(
        title: '清空当前队列？',
        message: ColorOsText.formatMixedText(
          '移除选中的${_selectedIds.value.length}项素材，保留相册原图。',
        ),
        negativeText: '取消',
        positiveText: '清空队列',
        destructive: true,
        onCancel: _closePanel,
        onConfirm: () {
          _selectedIds.value = <int>{};
          _closePanel();
        },
      ),
      _Panel.settings => _buildSettingsOverlayBody(tokens),
      _Panel.detail => _buildDetailOverlayBody(tokens, _detailPhoto),
      _Panel.info => _buildInfo(tokens),
    };
  }

  Widget _buildInfo(ColorOsTokens tokens) {
    final display = View.of(context).display;
    final shaders = ColorOsShaders.instance;
    final lines = [
      ('平台', defaultTargetPlatform.name),
      ('屏幕刷新率', '${display.refreshRate.toStringAsFixed(0)} Hz'),
      ('像素密度', '${MediaQuery.devicePixelRatioOf(context).toStringAsFixed(2)}×'),
      ('毛玻璃', shaders.supportsGlass ? 'Impeller · GLSL' : '模糊 + 双色叠加'),
      ('投影与光边', shaders.hasDecorations ? 'GLSL' : 'Canvas'),
    ];
    return SingleChildScrollView(
      padding: const EdgeInsets.all(20),
      child: Column(
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  '渲染后端信息',
                  style: ColorOsText.headlineS(tokens.labelPrimary),
                ),
              ),
              IconButton(
                tooltip: '关闭',
                onPressed: _closePanel,
                icon: const Icon(Icons.close_rounded),
              ),
            ],
          ),
          for (final (label, value) in lines)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 8),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      label,
                      style: ColorOsText.bodyM(tokens.labelSecondary),
                    ),
                  ),
                  Flexible(
                    child: Text(
                      value,
                      textAlign: TextAlign.end,
                      style: ColorOsText.tabularCounter(
                        tokens.labelPrimary,
                        size: 14,
                      ),
                    ),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }

  Widget _columns(bool wide, List<Widget> leading, List<Widget> trailing) {
    if (!wide) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [...leading, ...trailing],
      );
    }
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: leading,
          ),
        ),
        const SizedBox(width: 20),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: trailing,
          ),
        ),
      ],
    );
  }

  Widget _progressLabel(ColorOsTokens tokens, {bool padded = false}) {
    const fontSize = 15.0;
    final scaledSize = MediaQuery.textScalerOf(context).scale(fontSize);
    return SizedBox(
      width: scaledSize * 4,
      height: scaledSize * 1.5,
      child: RepaintBoundary(
        child: ValueListenableBuilder<int>(
          valueListenable: _percent,
          builder: (context, percent, _) => Text(
            '${percent.toString().padLeft(padded ? 3 : 1, '0')}%',
            textAlign: TextAlign.end,
            style: ColorOsText.tabularCounter(
              tokens.primary,
              size: fontSize,
              weight: FontWeight.w600,
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildSummary(ColorOsTokens tokens, Set<int> selectedIds) {
    final selectedInput = _demoPhotos
        .where((p) => selectedIds.contains(p.id))
        .fold<double>(0, (sum, p) => sum + p.inputMb);
    final selectedOutput = _demoPhotos
        .where((p) => selectedIds.contains(p.id))
        .fold<double>(0, (sum, p) => sum + p.outputMb);
    final pctSaved = selectedInput > 0
        ? ((1 - selectedOutput / selectedInput) * 100)
              .clamp(0.0, 99.9)
              .toDouble()
        : 0.0;

    final summary = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          ColorOsText.formatMixedText(
            selectedIds.isEmpty
                ? '轻点或横滑照片网格触发 Duffing 波浪多选'
                : '已选${selectedIds.length}项 · 预计减小 ${pctSaved.toStringAsFixed(1)}%',
          ),
          style: ColorOsText.bodyS(tokens.labelSecondary),
        ),
        const SizedBox(height: 2),
        if (selectedInput > 0)
          Text(
            ColorOsText.formatMixedText(
              '${selectedInput.toStringAsFixed(2)} MB → ${selectedOutput.toStringAsFixed(2)} MB',
            ),
            style: ColorOsText.metricInline(tokens.labelPrimary, size: 16),
          )
        else
          ValueListenableBuilder<int>(
            valueListenable: _importedCount,
            builder: (context, count, _) => Text(
              ColorOsText.formatMixedText('已导入$count项素材'),
              style: ColorOsText.metricInline(tokens.labelPrimary, size: 16),
            ),
          ),
      ],
    );
    final progress = _progressLabel(tokens);
    final largeText = MediaQuery.textScalerOf(context).scale(16) > 21;
    return ClipPath(
      clipper: const SmoothRoundedClipper(radius: 20),
      child: ColoredBox(
        color: tokens.card,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
          child: largeText
              ? Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    summary,
                    Wrap(
                      alignment: WrapAlignment.spaceBetween,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        Text(
                          '导入进度',
                          style: ColorOsText.bodyS(tokens.labelSecondary),
                        ),
                        progress,
                      ],
                    ),
                  ],
                )
              : Row(
                  children: [
                    Expanded(child: summary),
                    const SizedBox(width: 8),
                    progress,
                  ],
                ),
        ),
      ),
    );
  }

  Widget _buildLabTab(ColorOsTokens tokens, EdgeInsets padding, bool wide) {
    return ListView(
      key: const PageStorageKey('tab_lab'),
      padding: padding,
      children: [
        _columns(
          wide,
          [
            ValueListenableBuilder<Set<int>>(
              valueListenable: _selectedIds,
              builder: (context, selected, _) => Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  _buildSummary(tokens, selected),
                  const ColorOsGroupHeader(title: 'DUFFING 弹性多选网格（点击或横向扫选）'),
                  DuffingGrid(
                    onSelect: (index) {
                      final id = _demoPhotos[index].id;
                      if (!_selectedIds.value.contains(id)) {
                        _selectedIds.value = {..._selectedIds.value, id};
                      }
                    },
                    children: [
                      for (final photo in _demoPhotos)
                        _buildTile(tokens, photo, selected.contains(photo.id)),
                    ],
                  ),
                ],
              ),
            ),
          ],
          [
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
                    () => _previewMode =
                        (_previewMode + 1) % _previewModes.length,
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
                    title: '清空当前队列',
                    titleColor: tokens.error,
                    showChevron: true,
                    onTap: () => _open(_Panel.confirm, _clearRowKey),
                  ),
                ),
              ],
            ),
          ],
        ),
      ],
    );
  }

  void _togglePhoto(int id) {
    final selected = {..._selectedIds.value};
    if (!selected.add(id)) selected.remove(id);
    _selectedIds.value = selected;
  }

  Widget _formatBadge(_DemoPhoto photo) {
    return FittedBox(
      fit: BoxFit.scaleDown,
      alignment: Alignment.topLeft,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: Colors.black.withValues(alpha: 0.42),
          borderRadius: BorderRadius.circular(8),
        ),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
          child: Text(
            photo.badge == 'Ultra HDR' ? 'HDR' : photo.badge,
            semanticsLabel: photo.badge,
            style: const TextStyle(
              fontSize: 9.5,
              fontWeight: FontWeight.w600,
              color: Colors.white,
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildTile(ColorOsTokens tokens, _DemoPhoto photo, bool selected) {
    return ColorOsAction(
      radius: 16,
      selected: selected,
      label: photo.title,
      onTap: () => _togglePhoto(photo.id),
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
            Positioned(left: 6, right: 6, top: 6, child: _formatBadge(photo)),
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
    );
  }

  Widget _buildResultsTab(ColorOsTokens tokens, EdgeInsets padding, bool wide) {
    return ListView(
      key: const PageStorageKey('tab_results'),
      padding: padding,
      children: [
        _columns(
          wide,
          [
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
                        ColorOsText.formatMixedText(
                          '52.35 MB → 22.89 MB（减小 56.3%）',
                        ),
                        style: ColorOsText.metricInline(
                          tokens.labelPrimary,
                          size: 18,
                        ),
                      ),
                      const SizedBox(height: 14),
                      Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          Expanded(
                            child: Text(
                              '等宽实时进度（tnum 防抖动）',
                              style: ColorOsText.bodyS(tokens.labelSecondary),
                            ),
                          ),
                          _progressLabel(tokens, padded: true),
                        ],
                      ),
                      const SizedBox(height: 8),
                      RepaintBoundary(
                        child: CustomPaint(
                          size: const Size(double.infinity, 5),
                          painter: _ProgressPainter(_progress, tokens),
                        ),
                      ),
                      const SizedBox(height: 10),
                      Text(
                        ColorOsText.formatMixedText('轻点右下角「+」开始模拟导入，可暂停或继续。'),
                        style: ColorOsText.bodyS(tokens.labelSecondary),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ],
          [
            const ColorOsGroupHeader(title: '点击卡片 → 一镜到底展开详情'),
            for (final photo in _demoPhotos.take(4)) ...[
              _buildResultCard(tokens, photo),
              const SizedBox(height: 10),
            ],
          ],
        ),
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
      child: ColorOsAction(
        radius: 24,
        onTap: () {
          _detailPhoto = photo;
          _open(_Panel.detail, cardKey);
        },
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
                      padding: const EdgeInsets.all(6),
                      alignment: Alignment.topLeft,
                      decoration: BoxDecoration(
                        gradient: LinearGradient(
                          begin: Alignment.topLeft,
                          end: Alignment.bottomRight,
                          colors: photo.colors,
                        ),
                      ),
                      child: _formatBadge(photo),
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
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildSettingsOverlayBody(ColorOsTokens tokens) {
    return SingleChildScrollView(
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
                tooltip: '关闭',
                onPressed: _closePanel,
                icon: Icon(Icons.close_rounded, color: tokens.labelSecondary),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            ColorOsText.formatMixedText('关闭时轻点正在收起的面板，可以让它沿原路弹回。'),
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
                title: '外观',
                value: widget.isDark ? '深色 OLED' : '浅色磨砂',
                showChevron: true,
                onTap: widget.onToggleDark,
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildDetailOverlayBody(ColorOsTokens tokens, _DemoPhoto photo) {
    final saved = ((1 - photo.outputMb / photo.inputMb) * 100).toStringAsFixed(
      1,
    );
    return SingleChildScrollView(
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
          Text(photo.title, style: ColorOsText.headlineS(tokens.labelPrimary)),
          const SizedBox(height: 6),
          Text(
            ColorOsText.formatMixedText(
              '原始体积 ${photo.inputMb.toStringAsFixed(2)} MB → 无损输出 ${photo.outputMb.toStringAsFixed(2)} MB（体积减小 $saved%）',
            ),
            style: ColorOsText.metricInline(tokens.labelSecondary, size: 14),
          ),
          const SizedBox(height: 14),
          ColorOsAction(
            radius: 24,
            onTap: _closePanel,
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

class _ProgressPainter extends CustomPainter {
  _ProgressPainter(this.progress, this.tokens) : super(repaint: progress);

  final Animation<double> progress;
  final ColorOsTokens tokens;

  @override
  void paint(Canvas canvas, Size size) {
    final radius = Radius.circular(size.height / 2);
    final track = Offset.zero & size;
    final paint = Paint()..color = tokens.chipGroupBg;
    canvas.drawRRect(RRect.fromRectAndRadius(track, radius), paint);
    final filled = Rect.fromLTWH(
      0,
      0,
      size.width * progress.value,
      size.height,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(filled, radius),
      paint..color = tokens.primary,
    );
  }

  @override
  bool shouldRepaint(_ProgressPainter oldDelegate) =>
      oldDelegate.tokens != tokens || oldDelegate.progress != progress;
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
              _seg(
                tokens,
                '手机视口 (412 dp)',
                phoneViewport,
                () => onChanged(true),
              ),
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
    return ColorOsAction(
      radius: 16,
      selected: active,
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
