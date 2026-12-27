import { applyOutputTarget, effectiveAppleLivePhotoMode, normalizeSettings, outputTargetOf,
  settingsForLiveStill, DEFAULT_JPEG_QUALITY } from '../settings/SettingsModel.ts';
import type { AppleLivePhotoMode, NativeSettings, SettingsOutputTarget } from '../settings/SettingsModel.ts';
import { batchExportExtensionForPath, outputPhotoName } from './BatchExport.ts';
import type { PhotoPlanInput, QueueItem, QueueModeSnapshot } from './QueueController.ts';

export type PhotoFilter = 'all' | 'pending' | 'succeeded' | 'failed';

export interface PhotoOutput {
  settings: NativeSettings;
  liveMode?: AppleLivePhotoMode;
  name: string;
  label: string;
  description: string;
}

export function targetTitle(target: SettingsOutputTarget): string {
  if (target === 'appleHeic') return 'Apple 标准 HEIC';
  if (target === 'hdrJpeg') return 'ISO HDR JPEG';
  return 'OPPO 兼容 HEIC';
}

export function liveTitle(mode: AppleLivePhotoMode): string {
  if (mode === 'appleLivePhoto') return 'Apple 实况';
  if (mode === 'googleJpeg') return 'Google 动态 JPEG';
  if (mode === 'googleHeic') return 'Google 动态 HEIC';
  return '仅静帧';
}

export function hasLivePair(item: PhotoPlanInput): boolean {
  return (item.appleLiveMoviePath?.length ?? 0) > 0;
}

export function settingsFromSnapshot(snapshot: QueueModeSnapshot, defaults: NativeSettings): NativeSettings {
  return normalizeSettings({
    outputMode: snapshot.modeKey === 'apple' ? 'apple' : 'oppo',
    oppoCompat: snapshot.config.oppoCompat,
    oppoCameraTail: snapshot.config.oppoCameraTail,
    applePhotographicStyles: snapshot.config.applePhotographicStyles === 1,
    applePhotographicStyles3: snapshot.applePhotographicStyles3 === true,
    applePortrait: snapshot.config.applePortrait === 1,
    outputContainer: snapshot.outputContainer ?? (snapshot.modeKey === 'jpeg' ? 'jpeg' : 'heic'),
    jpegQuality: snapshot.jpegQuality ?? DEFAULT_JPEG_QUALITY,
    appleLivePhotoDefaultPolicy: defaults.appleLivePhotoDefaultPolicy
  });
}

function photoExtension(item: PhotoPlanInput): string {
  const name: string = item.displayName.includes('.') ? item.displayName : item.inputPath;
  return name.substring(name.lastIndexOf('.') + 1).toLowerCase();
}

export function supportsAppleData(item: PhotoPlanInput): boolean {
  return ['heic', 'heif', 'jpg', 'jpeg', 'png', 'photo'].includes(photoExtension(item));
}

export function supportsPortrait(item: PhotoPlanInput): boolean {
  if (item.details?.huaweiPortraitReady === true) return true;
  const kind: string = (item.classification?.hdrKind ?? item.details?.hdrKind ?? '').toLowerCase();
  return ['heic', 'heif', 'photo'].includes(photoExtension(item)) &&
    (item.classification?.modeKey === 'portrait' || kind === 'apple' || item.sourcePortrait === true);
}

export function photoSettings(item: PhotoPlanInput, values: NativeSettings): NativeSettings {
  if (item.details?.huaweiPortraitReady === true) {
    const portrait: NativeSettings = applyOutputTarget(values, 'appleHeic');
    portrait.applePortrait = true;
    return portrait;
  }
  const settings: NativeSettings = normalizeSettings(values);
  // Verified pairs retain editing layers already present on the still.
  if (!supportsAppleData(item) || (hasLivePair(item) &&
    (item.sourceStyles ?? 0) >= (settings.applePhotographicStyles3 ? 3 : 2))) {
    settings.applePhotographicStyles = false;
    settings.applePhotographicStyles3 = false;
  }
  if (!supportsPortrait(item) || (hasLivePair(item) && item.sourcePortrait)) settings.applePortrait = false;
  return settings;
}

export function itemSettings(item: PhotoPlanInput, defaults: NativeSettings): NativeSettings {
  const override: QueueModeSnapshot | undefined = item.modeOverride;
  return photoSettings(item, override === undefined ? defaults : settingsFromSnapshot(override, defaults));
}

export function photoOutput(item: PhotoPlanInput, values: NativeSettings, override?: AppleLivePhotoMode): PhotoOutput {
  const base: NativeSettings = photoSettings(item, values);
  const live: AppleLivePhotoMode | undefined = hasLivePair(item) ? effectiveAppleLivePhotoMode(base, override) : undefined;
  const settings: NativeSettings = settingsForLiveStill(base, live);
  const jpeg: boolean = settings.outputContainer === 'jpeg';
  let suffix: string = jpeg ? '.jpg' : '.heic';
  let label: string = targetTitle(outputTargetOf(settings));
  let description: string = jpeg ? 'HDR 增益图 · 主图质量 ' + String(settings.jpegQuality) + '%' : '单张 HEIC 照片';
  if (live === 'appleLivePhoto') {
    label = liveTitle(live);
    suffix = '.pvt.zip';
    description = '照片与配对视频打包为一份 Apple 实况文件';
  } else if (live === 'googleHeic' || live === 'googleJpeg') {
    label = liveTitle(live);
    suffix = jpeg ? '_MP.jpg' : '_MP.heic';
    description = jpeg ? '图像和视频合为 HDR JPEG · 质量 ' + String(settings.jpegQuality) + '%' :
      '将配对视频封装进一个 HEIC 文件';
  } else {
    if (settings.applePortrait) label = 'Apple 人像';
    if (live === 'stillOnly') {
      label = '仅静帧 · ' + label;
      description += ' · 不含视频，输入配对保留';
    } else if (item.details?.motionPhoto) {
      description += ' · 动态资源可在实况工具中处理';
    }
  }
  if (settings.applePhotographicStyles) {
    description += settings.applePhotographicStyles3 ? ' · 摄影风格 3' : ' · 摄影风格 2';
  } else if (live === 'appleLivePhoto' && item.sourceStyles) {
    description += ' · 保留摄影风格 ' + String(item.sourceStyles);
  }
  return { settings: settings, liveMode: live, name: outputPhotoName(item.displayName, suffix),
    label: label, description: description };
}

export function deliveryLocation(uri: string): string {
  let path: string = uri;
  if (uri.includes('://')) {
    try {
      path = decodeURIComponent(uri);
    } catch (_error) {
      return uri;
    }
  }
  const root: string = 'file://docs/storage/Users/currentUser/';
  if (!path.startsWith(root)) return path;
  path = path.substring(root.length);
  return path.startsWith('Download/') ? '下载 / ' + path.substring('Download/'.length) : path;
}

export function resultName(item: PhotoPlanInput): string {
  if (item.result === undefined) return '';
  return outputPhotoName(item.displayName, batchExportExtensionForPath(item.result.outputPath));
}

export function resultTitle(item: QueueItem): string {
  const result = item.result;
  if (result === undefined) return '';
  if (result.appleLivePhotoMode !== undefined && result.appleLivePhotoMode !== 'stillOnly') {
    return liveTitle(result.appleLivePhotoMode);
  }
  let label: string = targetTitle(result.modeKey === 'jpeg' || result.outputContainer === 'jpeg'
    ? 'hdrJpeg' : result.modeKey === 'apple' ? 'appleHeic' : 'oppoHeic');
  if (result.modeKey === 'apple' && result.modeLabel.includes('人像')) label = 'Apple 人像';
  if (result.appleLivePhotoMode === 'stillOnly') label = '仅静帧 · ' + label;
  return label;
}

export function previewPath(item: QueueItem, original: boolean = false): string {
  const result: string = item.result?.outputPath ?? '';
  if (!original && result.length > 0 && !result.toLowerCase().endsWith('.zip')) return result;
  return item.inputPath;
}

export function previewEmbedded(item: QueueItem, original: boolean = false): boolean {
  if (previewPath(item, original) === item.inputPath) return !hasLivePair(item) && item.details?.motionPhoto === true;
  return item.result?.appleLivePhotoMode === 'googleHeic' || item.result?.appleLivePhotoMode === 'googleJpeg';
}

export function photoSource(item: QueueItem): string {
  if (hasLivePair(item)) return 'Apple 实况';
  if (item.details?.huaweiPortraitReady) return '华为人像';
  if (item.details?.motionPhoto) return '动态照片';
  const kind: string = item.details?.hdrKind ?? item.classification?.hdrKind ?? '';
  if (kind === 'uhdr' || kind === 'lhdr') return 'ProXDR ' + kind.toUpperCase();
  if (kind === 'apple') return 'Apple HDR';
  if (kind === 'iso' || kind === 'tmap') return 'ISO HDR';
  if (kind === 'uhdr-jpeg') return 'Ultra HDR JPEG';
  return photoExtension(item).toUpperCase();
}

export function itemStatus(item: QueueItem): string {
  if (item.cleanupStatus === 'failed') return '清理失败';
  if (item.appleLivePairError) return '需重新配对';
  if (item.status === 'running') return '转换中';
  if (item.status === 'failed') {
    if (needsSource(item)) return '需重新选择';
    if (item.errorMessage.includes('已取消')) return '已取消';
    return item.result ? '重转失败' : '转换失败';
  }
  if (item.status === 'succeeded') return item.exportedUri.length > 0 ? '已导出文件' : '已生成';
  if (item.externalBusy) return '读取中';
  return item.result ? '待重新转换' : '待转换';
}

export function needsSource(item: QueueItem): boolean {
  return item.sourceKind === 'share' && item.status === 'failed' && item.inputPath.length === 0;
}

export function matchesFilter(item: QueueItem, filter: PhotoFilter): boolean {
  if (filter === 'all') return true;
  if (item.cleanupStatus === 'failed' || item.appleLivePairError) return filter === 'failed';
  return item.status === filter || (filter === 'pending' && item.status === 'running');
}

export function canRunPhoto(item: QueueItem): boolean {
  return item.status === 'pending' && !item.externalBusy && item.cleanupStatus === 'none' && !item.appleLivePairError;
}

export function canRetryPhoto(item: QueueItem): boolean {
  return item.status === 'failed' && !needsSource(item) && !item.externalBusy &&
    item.cleanupStatus === 'none' && !item.appleLivePairError;
}

export interface ImportSelection {
  photos: string[];
  movies: Map<string, string[]>;
  movieCount: number;
}

export function fileStem(path: string): string {
  let leaf: string = path.substring(path.lastIndexOf('/') + 1);
  if (path.includes('://')) {
    try {
      leaf = decodeURIComponent(leaf);
    } catch (_error) {
      return leaf.toLowerCase();
    }
  }
  const dot: number = leaf.lastIndexOf('.');
  return (dot > 0 ? leaf.substring(0, dot) : leaf).toLowerCase();
}

export function groupPickedFiles(uris: string[]): ImportSelection {
  const photos: string[] = [];
  const movies: Map<string, string[]> = new Map<string, string[]>();
  let movieCount: number = 0;
  for (const uri of uris) {
    const leaf: string = uri.split('?')[0].split('#')[0];
    if (/\.(mov|mp4)$/i.test(leaf)) {
      const stem: string = fileStem(leaf);
      const matches: string[] = movies.get(stem) ?? [];
      matches.push(uri);
      movies.set(stem, matches);
      movieCount++;
    } else {
      photos.push(uri);
    }
  }
  return { photos: photos, movies: movies, movieCount: movieCount };
}

export function hasMovingSource(item: QueueItem, original: boolean): boolean {
  if (item.cleanupStatus !== 'none' || item.externalBusy) return false;
  if (original) {
    return !!item.inputPath && (hasLivePair(item) || item.details?.motionPhoto === true);
  }
  if (item.status !== 'succeeded' || !item.result) return false;
  const mode: AppleLivePhotoMode | undefined = item.result.appleLivePhotoMode;
  return mode === 'googleHeic' || mode === 'googleJpeg' || mode === 'appleLivePhoto';
}

export function unsavedMovingPhotos(items: Array<QueueItem>, original: boolean): Array<QueueItem> {
  return items.filter((item: QueueItem): boolean => hasMovingSource(item, original) &&
    !(original ? item.originalSavedAsMovingPhoto : item.result?.savedAsMovingPhoto));
}
