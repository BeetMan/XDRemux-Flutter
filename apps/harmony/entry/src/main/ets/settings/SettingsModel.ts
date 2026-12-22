/**
 * The small, platform-neutral part of the native settings contract.
 *
 * Keep these values aligned with Rust's five-byte ConvertConfig.  The UI may
 * use labels, but the persisted representation stores the exact Rust values
 * so that a future UI refactor cannot accidentally turn an enum's display
 * index into an ABI value.
 */

export type SettingsOutputMode = 'oppo' | 'apple';
export type SettingsOutputContainer = 'heic' | 'jpeg';
export type SettingsOutputTarget = 'oppoHeic' | 'appleHeic' | 'hdrJpeg';
export type AppleLivePhotoMode = 'appleLivePhoto' | 'googleHeic' | 'googleJpeg' | 'stillOnly';
export type AppleLivePhotoDefaultPolicy = 'auto' | AppleLivePhotoMode;

export const MIN_JPEG_QUALITY: number = 50;
export const MAX_JPEG_QUALITY: number = 100;
export const DEFAULT_JPEG_QUALITY: number = 95;

export interface NativeSettings {
  outputMode: SettingsOutputMode;
  oppoCompat: number;
  oppoCameraTail: number;
  applePhotographicStyles: boolean;
  applePhotographicStyles3: boolean;
  applePortrait: boolean;
  outputContainer: SettingsOutputContainer;
  jpegQuality: number;
  appleLivePhotoDefaultPolicy: AppleLivePhotoDefaultPolicy;
}

export interface SettingsOption {
  value: number;
  label: string;
  help: string;
}

export interface SettingsStringOption {
  value: string;
  label: string;
  help: string;
}

export interface SettingsDecodeResult {
  values: NativeSettings;
  warning: string;
}

export interface SettingsRecord {
  schema: number;
  outputMode: string;
  oppoCompat: number;
  oppoCameraTail: number;
  /** Deprecated; older Preferences may still carry this field. Ignored on decode. */
  strictTmap?: boolean;
  applePhotographicStyles: boolean;
  /** Added without changing schema 1; old Preferences may omit this field. */
  applePhotographicStyles3?: boolean;
  applePortrait: boolean;
  /** Added without changing schema 1; old Preferences may omit these fields. */
  outputContainer?: string;
  jpegQuality?: number;
  appleLivePhotoDefaultPolicy?: string;
}

export const SETTINGS_SCHEMA_VERSION: number = 1;

export const DEFAULT_SETTINGS: NativeSettings = {
  outputMode: 'oppo',
  oppoCompat: 2,
  oppoCameraTail: 255,
  applePhotographicStyles: false,
  applePhotographicStyles3: false,
  applePortrait: false,
  outputContainer: 'heic',
  jpegQuality: DEFAULT_JPEG_QUALITY,
  appleLivePhotoDefaultPolicy: 'auto'
};

export const APPLE_LIVE_PHOTO_DEFAULT_POLICY_OPTIONS: Array<SettingsStringOption> = [
  { value: 'auto', label: '跟随输出目标', help: 'Apple HEIC 保留实况，OPPO HEIC 转 Google HEIC，HDR JPEG 转 Google JPEG。' },
  { value: 'appleLivePhoto', label: 'Apple 实况（保留）', help: '保留 Apple Live Photo 静态图与伴随视频并导出 .pvt.zip 包。' },
  { value: 'googleHeic', label: 'Google HEIC', help: '封装为兼容 Android / 小米相册的 Google Motion Photo HEIC。' },
  { value: 'googleJpeg', label: 'Google JPEG', help: '封装为 ISO HDR Gain Map JPEG 动态照片。' },
  { value: 'stillOnly', label: '仅静态 HDR', help: '仅导出静帧照片，不打包伴随实况视频。' }
];

export const APPLE_LIVE_PHOTO_MODE_OPTIONS: Array<SettingsStringOption> = [
  { value: 'appleLivePhoto', label: 'Apple 实况（保留）', help: '打包为 Apple Live Photo (.pvt.zip) 保留原实况视频。' },
  { value: 'googleHeic', label: 'Google HEIC', help: '生成 Google Motion Photo HEIC。' },
  { value: 'googleJpeg', label: 'Google JPEG', help: '生成 Google Motion Photo JPEG。' },
  { value: 'stillOnly', label: '仅静帧', help: '仅转换静帧，丢弃实况视频。' }
];

export const OPPO_COMPAT_OPTIONS: Array<SettingsOption> = [
  { value: 1, label: '自动', help: '根据原图标记自动选择；适合大多数照片。' },
  { value: 2, label: 'OPPO 兼容', help: '写入 OPPO 兼容标记，优先保证 OPPO 相册识别。' },
  { value: 3, label: 'OPPO 兼容 + 完整附加信息', help: '写入 OPPO 兼容标记，并完整保留相机附加信息。' },
  { value: 4, label: '标准 ISO', help: '移除 OPPO 标记，写入标准 ISO HDR 标记。' },
  { value: 5, label: '标准 ISO（无本地标记）', help: '标准 ISO HDR，并移除本地 HDR 标记。' },
  { value: 6, label: '标准 ISO（保留元数据图）', help: '清除路由标记，但保留原始元数据关系图。' },
  { value: 0, label: '关闭', help: '不修改路由标记；适合 Apple 照片/纯 ISO 输出。' }
];

export const OPPO_CAMERA_TAIL_OPTIONS: Array<SettingsOption> = [
  { value: 255, label: '自动', help: '兼容模式开启时完整保留；纯 ISO 输出时移除私有 HDR。' },
  { value: 0, label: '不保留', help: '不复制 OPPO 相机尾部元数据。' },
  { value: 1, label: '仅水印', help: '仅保留水印及其辅助元数据。' },
  { value: 2, label: '紧凑（含人像编辑）', help: '保留水印、人像编辑及必要的 HDR 变换条目。' },
  { value: 3, label: '完整保留', help: '原样保留完整相机尾部。' },
  { value: 4, label: '保留（移除人像编辑）', help: '删除景深、分割和人像编辑条目。' },
  { value: 5, label: '保留（移除人像/私有 HDR）', help: '同时删除人像编辑和私有 HDR 条目。' },
  { value: 6, label: '保留（移除私有 UHDR）', help: '仅删除私有 UHDR gain-map 条目。' },
  { value: 7, label: '保留（移除私有 HDR）', help: '删除所有私有 HDR 条目。' },
  { value: 8, label: '保留并中和 UHDR', help: '保留结构，但中和私有 UHDR 条目名。' },
  { value: 9, label: '保留并中和 HDR', help: '保留结构，但中和所有私有 HDR 条目名。' }
];

export function cloneSettings(values: NativeSettings): NativeSettings {
  return {
    outputMode: values.outputMode,
    oppoCompat: values.oppoCompat,
    oppoCameraTail: values.oppoCameraTail,
    applePhotographicStyles: values.applePhotographicStyles,
    applePhotographicStyles3: values.applePhotographicStyles3,
    applePortrait: values.applePortrait,
    outputContainer: values.outputContainer === undefined ? 'heic' : values.outputContainer,
    jpegQuality: values.jpegQuality === undefined ? DEFAULT_JPEG_QUALITY : values.jpegQuality,
    appleLivePhotoDefaultPolicy: values.appleLivePhotoDefaultPolicy === undefined
      ? 'auto'
      : values.appleLivePhotoDefaultPolicy
  };
}

export function isInteger(value: number): boolean {
  return Number.isFinite(value) && Math.floor(value) === value;
}

export function isValidCompat(value: number): boolean {
  return isInteger(value) && value >= 0 && value <= 6;
}

export function isValidCameraTail(value: number): boolean {
  return value === 255 || (isInteger(value) && value >= 0 && value <= 9);
}

export function isValidOutputContainer(value: Object | undefined): boolean {
  return value === 'heic' || value === 'jpeg';
}

export function isValidJpegQuality(value: number): boolean {
  return isInteger(value) && value >= MIN_JPEG_QUALITY && value <= MAX_JPEG_QUALITY;
}

export function isValidAppleLivePhotoMode(value: Object | undefined): boolean {
  return value === 'appleLivePhoto' || value === 'googleHeic' ||
    value === 'googleJpeg' || value === 'stillOnly';
}

export function isValidAppleLivePhotoDefaultPolicy(value: Object | undefined): boolean {
  return value === 'auto' || isValidAppleLivePhotoMode(value);
}

export function normalizeSettings(values: NativeSettings): NativeSettings {
  const normalized: NativeSettings = cloneSettings(values);
  if (normalized.outputMode !== 'oppo' && normalized.outputMode !== 'apple') {
    throw new Error('输出模式无效');
  }
  if (!isValidCompat(normalized.oppoCompat)) {
    throw new Error('OPPO 兼容值无效');
  }
  if (!isValidCameraTail(normalized.oppoCameraTail)) {
    throw new Error('相机附加信息值无效');
  }
  if (typeof normalized.applePhotographicStyles !== 'boolean' ||
    typeof normalized.applePhotographicStyles3 !== 'boolean' ||
    typeof normalized.applePortrait !== 'boolean') {
    throw new Error('布尔设置无效');
  }
  if (!isValidOutputContainer(normalized.outputContainer)) {
    throw new Error('输出容器无效');
  }
  if (typeof normalized.jpegQuality !== 'number' || !isValidJpegQuality(normalized.jpegQuality)) {
    throw new Error('JPEG 质量无效');
  }
  if (!isValidAppleLivePhotoDefaultPolicy(normalized.appleLivePhotoDefaultPolicy)) {
    throw new Error('Apple 实况默认策略无效');
  }

  if (normalized.outputContainer === 'jpeg') {
    normalized.outputMode = 'oppo';
    normalized.oppoCompat = 0;
    normalized.oppoCameraTail = 0;
    normalized.applePhotographicStyles = false;
    normalized.applePhotographicStyles3 = false;
    normalized.applePortrait = false;
  } else if (normalized.outputMode === 'apple' ||
    normalized.applePhotographicStyles || normalized.applePhotographicStyles3 ||
    normalized.applePortrait) {
    normalized.outputMode = 'apple';
    normalized.oppoCompat = 0;
    normalized.oppoCameraTail = 0;
    // Photographic Styles 3 is an extension of the 2023 styles graph. Keep
    // the base graph enabled even when an old draft omitted it.
    if (normalized.applePhotographicStyles3) {
      normalized.applePhotographicStyles = true;
    }
  } else {
    normalized.applePhotographicStyles = false;
    normalized.applePhotographicStyles3 = false;
    normalized.applePortrait = false;
  }
  return normalized;
}

export function settingsToRecord(values: NativeSettings): SettingsRecord {
  const normalized: NativeSettings = normalizeSettings(values);
  return {
    schema: SETTINGS_SCHEMA_VERSION,
    outputMode: normalized.outputMode,
    oppoCompat: normalized.oppoCompat,
    oppoCameraTail: normalized.oppoCameraTail,
    applePhotographicStyles: normalized.applePhotographicStyles,
    applePhotographicStyles3: normalized.applePhotographicStyles3,
    applePortrait: normalized.applePortrait,
    outputContainer: normalized.outputContainer,
    jpegQuality: normalized.jpegQuality,
    appleLivePhotoDefaultPolicy: normalized.appleLivePhotoDefaultPolicy
  };
}

export function serializeSettings(values: NativeSettings): string {
  return JSON.stringify(settingsToRecord(values));
}

function invalidStoredSettings(reason: string): SettingsDecodeResult {
  return {
    values: cloneSettings(DEFAULT_SETTINGS),
    warning: '设置文件无效（' + reason + '），已使用默认值；原数据未覆盖，请检查后重试保存。'
  };
}

/**
 * Decode one atomic JSON preference.  Every field is type-checked before it
 * can reach the native ABI.  Invalid persisted data is reported to the UI
 * instead of being silently replaced on disk.
 */
export function decodeSettingsJson(raw: string): SettingsDecodeResult {
  if (raw.length === 0) {
    return { values: cloneSettings(DEFAULT_SETTINGS), warning: '' };
  }
  let parsed: Object;
  try {
    parsed = JSON.parse(raw) as Object;
  } catch (error) {
    return invalidStoredSettings('JSON 格式错误');
  }
  if (parsed === null || typeof parsed !== 'object' || Array.isArray(parsed)) {
    return invalidStoredSettings('记录结构错误');
  }
  const record: SettingsRecord = parsed as SettingsRecord;
  if (typeof record.schema !== 'number' || record.schema !== SETTINGS_SCHEMA_VERSION) {
    return invalidStoredSettings('版本不受支持');
  }
  if (record.outputMode !== 'oppo' && record.outputMode !== 'apple') {
    return invalidStoredSettings('输出模式错误');
  }
  if (typeof record.oppoCompat !== 'number' || !isValidCompat(record.oppoCompat)) {
    return invalidStoredSettings('OPPO 兼容值错误');
  }
  if (typeof record.oppoCameraTail !== 'number' || !isValidCameraTail(record.oppoCameraTail)) {
    return invalidStoredSettings('相机附加信息值错误');
  }
  if ((record.strictTmap !== undefined && typeof record.strictTmap !== 'boolean') ||
    typeof record.applePhotographicStyles !== 'boolean' ||
    (record.applePhotographicStyles3 !== undefined &&
      typeof record.applePhotographicStyles3 !== 'boolean') ||
    typeof record.applePortrait !== 'boolean') {
    return invalidStoredSettings('布尔值错误');
  }
  if (record.outputContainer !== undefined && !isValidOutputContainer(record.outputContainer)) {
    return invalidStoredSettings('输出容器错误');
  }
  if (record.jpegQuality !== undefined &&
    (typeof record.jpegQuality !== 'number' || !isValidJpegQuality(record.jpegQuality))) {
    return invalidStoredSettings('JPEG 质量错误');
  }
  if (record.appleLivePhotoDefaultPolicy !== undefined &&
    !isValidAppleLivePhotoDefaultPolicy(record.appleLivePhotoDefaultPolicy)) {
    return invalidStoredSettings('Apple 实况默认策略错误');
  }
  try {
    const values: NativeSettings = normalizeSettings({
      outputMode: record.outputMode as SettingsOutputMode,
      oppoCompat: record.oppoCompat,
      oppoCameraTail: record.oppoCameraTail,
      applePhotographicStyles: record.applePhotographicStyles,
      // Schema 1 records written before PS3 did not have this key. Treating
      // the missing field as false is the only migration needed.
      applePhotographicStyles3: record.applePhotographicStyles3 ?? false,
      applePortrait: record.applePortrait,
      outputContainer: (record.outputContainer ?? 'heic') as SettingsOutputContainer,
      jpegQuality: record.jpegQuality ?? DEFAULT_JPEG_QUALITY,
      appleLivePhotoDefaultPolicy: (record.appleLivePhotoDefaultPolicy ?? 'auto') as AppleLivePhotoDefaultPolicy
    });
    return { values: values, warning: '' };
  } catch (error) {
    return invalidStoredSettings('设置组合无效');
  }
}

export function settingsEqual(left: NativeSettings, right: NativeSettings): boolean {
  return left.outputMode === right.outputMode &&
    left.oppoCompat === right.oppoCompat &&
    left.oppoCameraTail === right.oppoCameraTail &&
    left.applePhotographicStyles === right.applePhotographicStyles &&
    left.applePhotographicStyles3 === right.applePhotographicStyles3 &&
    left.applePortrait === right.applePortrait &&
    (left.outputContainer ?? 'heic') === (right.outputContainer ?? 'heic') &&
    (left.jpegQuality ?? DEFAULT_JPEG_QUALITY) === (right.jpegQuality ?? DEFAULT_JPEG_QUALITY) &&
    (left.appleLivePhotoDefaultPolicy ?? 'auto') === (right.appleLivePhotoDefaultPolicy ?? 'auto');
}

export function compatLabel(value: number): string {
  const option: SettingsOption | undefined = OPPO_COMPAT_OPTIONS.find(
    (candidate: SettingsOption): boolean => candidate.value === value
  );
  return option === undefined ? '无效' : option.label;
}

export function cameraTailLabel(value: number): string {
  const option: SettingsOption | undefined = OPPO_CAMERA_TAIL_OPTIONS.find(
    (candidate: SettingsOption): boolean => candidate.value === value
  );
  return option === undefined ? '无效' : option.label;
}

export function outputTargetOf(values: NativeSettings): SettingsOutputTarget {
  if (values.outputContainer === 'jpeg') {
    return 'hdrJpeg';
  }
  return values.outputMode === 'apple' ? 'appleHeic' : 'oppoHeic';
}

export function applyOutputTarget(values: NativeSettings, target: SettingsOutputTarget): NativeSettings {
  const previousTarget: SettingsOutputTarget = outputTargetOf(values);
  const next: NativeSettings = cloneSettings(values);
  if (target === 'hdrJpeg') {
    next.outputContainer = 'jpeg';
    return normalizeSettings(next);
  }
  if (target === 'appleHeic') {
    next.outputContainer = 'heic';
    next.outputMode = 'apple';
    return normalizeSettings(next);
  }
  next.outputContainer = 'heic';
  next.outputMode = 'oppo';
  next.applePhotographicStyles = false;
  next.applePhotographicStyles3 = false;
  next.applePortrait = false;
  if (previousTarget !== 'oppoHeic') {
    if (next.oppoCompat === 0) {
      next.oppoCompat = 2;
    }
    if (next.oppoCameraTail === 0) {
      next.oppoCameraTail = 255;
    }
  }
  return normalizeSettings(next);
}

export function effectiveAppleLivePhotoMode(
  values: NativeSettings,
  overrideMode?: AppleLivePhotoMode
): AppleLivePhotoMode {
  if (overrideMode !== undefined) {
    return overrideMode;
  }
  const policy: AppleLivePhotoDefaultPolicy = values.appleLivePhotoDefaultPolicy ?? 'auto';
  if (policy !== 'auto') {
    return policy;
  }
  const target: SettingsOutputTarget = outputTargetOf(values);
  if (target === 'appleHeic') {
    return 'appleLivePhoto';
  }
  if (target === 'hdrJpeg') {
    return 'googleJpeg';
  }
  return 'googleHeic';
}

/** The paired output overrides the static target, including its editing layers. */
export function settingsForLiveStill(values: NativeSettings, mode?: AppleLivePhotoMode): NativeSettings {
  if (mode === 'googleJpeg') return applyOutputTarget(values, 'hdrJpeg');
  if (mode === 'googleHeic') return applyOutputTarget(values, 'oppoHeic');
  if (mode === 'appleLivePhoto') return applyOutputTarget(values, 'appleHeic');
  return values;
}

export function usesJpegQuality(
  values: NativeSettings,
  overrideLivePhotoMode?: AppleLivePhotoMode
): boolean {
  return (values.outputContainer ?? 'heic') === 'jpeg' ||
    effectiveAppleLivePhotoMode(values, overrideLivePhotoMode) === 'googleJpeg';
}

export function appleLivePhotoModeLabel(mode: AppleLivePhotoMode): string {
  const option: SettingsStringOption | undefined = APPLE_LIVE_PHOTO_MODE_OPTIONS.find(
    (candidate: SettingsStringOption): boolean => candidate.value === mode
  );
  return option === undefined ? mode : option.label;
}

export function appleLivePhotoDefaultPolicyLabel(policy: AppleLivePhotoDefaultPolicy): string {
  const option: SettingsStringOption | undefined = APPLE_LIVE_PHOTO_DEFAULT_POLICY_OPTIONS.find(
    (candidate: SettingsStringOption): boolean => candidate.value === policy
  );
  return option === undefined ? policy : option.label;
}

export function oppoCompatPipelineName(value: number): string {
  switch (value) {
    case 0: return 'off';
    case 1: return 'auto';
    case 2: return 'on';
    case 3: return 'tail';
    case 4: return 'iso';
    case 5: return 'isoNoLocal';
    case 6: return 'isoGraph';
    default: return 'on';
  }
}

export function oppoCameraTailPipelineName(value: number): string {
  switch (value) {
    case 255: return 'automatic';
    case 0: return 'off';
    case 1: return 'watermark';
    case 2: return 'compact';
    case 3: return 'preserve';
    case 4: return 'preserveWithoutPortrait';
    case 5: return 'preserveWithoutPortraitOrPrivateHdr';
    case 6: return 'preserveWithoutPrivateUhdr';
    case 7: return 'preserveWithoutPrivateHdr';
    case 8: return 'preserveNoUhdr';
    case 9: return 'preserveNoHdr';
    default: return 'automatic';
  }
}

export function settingsToPipelineConfigJson(
  values: NativeSettings,
  categorizeOutputByMode: boolean = false,
  fileNameSuffix: string = '_iso'
): string {
  const normalized: NativeSettings = normalizeSettings(values);
  return JSON.stringify({
    outputMode: normalized.outputMode,
    outputContainer: normalized.outputContainer,
    jpegQuality: normalized.jpegQuality,
    oppoCompatibility: oppoCompatPipelineName(normalized.oppoCompat),
    oppoCameraTail: oppoCameraTailPipelineName(normalized.oppoCameraTail),
    applePhotographicStyles: normalized.applePhotographicStyles,
    applePhotographicStyles3: normalized.applePhotographicStyles3,
    applePortrait: normalized.applePortrait,
    fileNameSuffix: fileNameSuffix,
    categorizeOutputByMode: categorizeOutputByMode
  });
}

export function modeKeyForSettings(values: NativeSettings): string {
  const normalized: NativeSettings = normalizeSettings(values);
  if (normalized.outputContainer === 'jpeg') {
    return 'jpeg';
  }
  return normalized.outputMode;
}

export function modeLabel(values: NativeSettings): string {
  const normalized: NativeSettings = normalizeSettings(values);
  const labels: Array<string> = [];
  if (normalized.outputContainer === 'jpeg') {
    labels.push('ISO HDR JPEG');
    labels.push('质量 ' + String(normalized.jpegQuality) + '%');
  } else if (normalized.outputMode === 'apple') {
    labels.push('Apple 标准');
    if (normalized.applePhotographicStyles3) {
      labels.push('摄影风格 3');
    } else if (normalized.applePhotographicStyles) {
      labels.push('摄影风格 2');
    }
    if (normalized.applePortrait) {
      labels.push('人像数据');
    }
  } else {
    labels.push('OPPO 兼容');
    labels.push('兼容模式：' + compatLabel(normalized.oppoCompat));
    labels.push('附加信息：' + cameraTailLabel(normalized.oppoCameraTail));
  }
  return labels.join(' · ');
}

/**
 * A small injectable serial writer used by SettingsStore and deterministic
 * tests.  A rejected write does not poison the chain, so a later explicit
 * Save can retry after an I/O failure.
 */
export type SettingsWrite = (values: NativeSettings) => Promise<void>;

export class SettingsSaveQueue {
  private chain: Promise<void> = Promise.resolve();
  private readonly write: SettingsWrite;

  constructor(write: SettingsWrite) {
    this.write = write;
  }

  public enqueue(values: NativeSettings): Promise<void> {
    const snapshot: NativeSettings = cloneSettings(values);
    const task: Promise<void> = this.chain.then(
      (): Promise<void> => this.write(snapshot),
      (): Promise<void> => this.write(snapshot)
    );
    this.chain = task.then(
      (): void => undefined,
      (): void => undefined
    );
    return task;
  }
}
