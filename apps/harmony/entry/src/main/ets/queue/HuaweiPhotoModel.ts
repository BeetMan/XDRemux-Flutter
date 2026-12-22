import type { NativePhotoDetails } from './NativeTypes';

interface HuaweiPortraitReport {
  detected?: boolean;
  safeToTransform?: boolean;
}

interface HuaweiReport {
  schema?: string;
  isHuaweiHdr?: boolean;
  hasHuaweiPortrait?: boolean;
  huaweiPortrait?: HuaweiPortraitReport;
}

interface HuaweiConversionReport {
  success?: boolean;
  error?: string;
}

interface StyleLayerReport {
  status?: string;
  message?: string;
  added?: Array<string>;
}

export function hasNativeHuaweiStyleGraft(json: string): boolean {
  const report: StyleLayerReport = JSON.parse(json) as StyleLayerReport;
  const added: Array<string> = Array.isArray(report?.added) ? report.added : [];
  if (report?.status === 'already-complete') return true;
  return report !== null && report.status === 'attached' &&
    (added.includes('styles-native') ||
      (!added.includes('styles') && !added.includes('maker-note-skipped') &&
        (added.includes('texture') || added.includes('mattes') || added.includes('mattes-person'))));
}

interface StillExtractReport {
  success?: boolean;
  errorMessage?: string;
  stillBytes?: number;
}

export function verifyStillExtraction(json: string): void {
  const report: StillExtractReport = JSON.parse(json) as StillExtractReport;
  if (report === null || report.success !== true || !Number.isSafeInteger(report.stillBytes) ||
    (report.stillBytes ?? 0) <= 0) {
    throw new Error(report?.errorMessage ?? 'Motion Photo 静态图提取失败');
  }
}

export interface HuaweiHdrBridge {
  motionExtractStill: (input: string, output: string) => Promise<string>;
  attachStyleLayers: (input: string, output: string, seed: number, flags: number) => Promise<string>;
  copy: (input: string, output: string) => Promise<void>;
  registerTemporary: (path: string) => Promise<void>;
  removeTemporary: (path: string) => Promise<void>;
  inspect: (path: string) => Promise<NativePhotoDetails>;
}

/** The bridge requires distinct source and destination paths for both extraction and grafting. */
export async function convertHuaweiHdr(
  bridge: HuaweiHdrBridge, input: string, output: string, motion: boolean,
  seed: number, styles: boolean, styles3: boolean
): Promise<void> {
  const flags: number = styles3 ? 7 : (styles ? 1 : 0);
  const temporary: string = motion && flags !== 0 ? output + '.huawei-base.heic' : '';
  if (input === output || input === temporary) throw new Error('华为 HDR 转换必须使用独立输出文件');
  if (temporary.length > 0) await bridge.registerTemporary(temporary);
  try {
    if (motion) {
      verifyStillExtraction(await bridge.motionExtractStill(input, temporary || output));
    } else if (flags === 0) {
      await bridge.copy(input, output);
    }
    if (flags !== 0) {
      const result: string = await bridge.attachStyleLayers(temporary || input, output, seed, flags);
      if (!hasNativeHuaweiStyleGraft(result)) {
        const report: StyleLayerReport = JSON.parse(result) as StyleLayerReport;
        throw new Error('华为 HDR 摄影风格写入失败：' + (report?.message ?? '无法保留原有 HDR 增益图'));
      }
    }
    const details: NativePhotoDetails = await bridge.inspect(output);
    if (details.huaweiHdr !== true || details.motionPhoto === true ||
      (flags !== 0 && details.applePhotographicStyles !== true)) {
      throw new Error('华为 HDR 静帧校验失败');
    }
  } finally {
    if (temporary.length > 0) await bridge.removeTemporary(temporary);
  }
}

export function livePhotoStylesCompatible(result: {
  applePhotographicStyles?: boolean;
  applePhotographicStyles3?: boolean;
}): boolean {
  // Styles 2 and 3 both pair since core 0.4.6 writes the MOV style tracks
  // Photos' Live Photo editor needs (main #46/#51). Older results have no
  // immutable style record, so require reconversion.
  return result.applePhotographicStyles !== undefined;
}

export function mergeHuaweiInspection(details: NativePhotoDetails, json: string): NativePhotoDetails {
  const report: HuaweiReport = JSON.parse(json) as HuaweiReport;
  if (report === null || report.schema !== 'xdremux-huawei-heic-v1') {
    throw new Error('华为照片识别结果无效');
  }
  return {
    ...details,
    huaweiHdr: report.isHuaweiHdr === true,
    huaweiPortrait: report.hasHuaweiPortrait === true && report.huaweiPortrait?.detected === true,
    huaweiPortraitReady: report.hasHuaweiPortrait === true &&
      report.huaweiPortrait?.detected === true && report.huaweiPortrait?.safeToTransform === true
  };
}

export interface HuaweiPortraitBridge {
  remux: (input: string, output: string) => Promise<string>;
  verify: (path: string) => Promise<boolean>;
  attach: (input: string, output: string, seed: number, flags: number) => Promise<string>;
}

/** Keep the verified portrait file separate from the optional styles output.
 * A styles failure never overwrites the verified base file. */
export async function convertHuaweiPortrait(
  bridge: HuaweiPortraitBridge, input: string, baseOutput: string,
  styledOutput: string, seed: number, styles: boolean, styles3: boolean
): Promise<string> {
  if (input === baseOutput || input === styledOutput || baseOutput === styledOutput) {
    throw new Error('华为人像转换必须使用独立输出文件');
  }
  const report: HuaweiConversionReport = JSON.parse(await bridge.remux(input, baseOutput)) as HuaweiConversionReport;
  if (report === null || report.success !== true) {
    throw new Error(report?.error ?? '华为人像转换失败');
  }
  if (!await bridge.verify(baseOutput)) throw new Error('华为人像输出校验失败');
  const flags: number = styles3 ? 7 : (styles ? 1 : 0);
  if (flags === 0) return baseOutput;
  const attached: StyleLayerReport = JSON.parse(
    await bridge.attach(baseOutput, styledOutput, seed, flags)) as StyleLayerReport;
  if (attached === null || (attached.status !== 'attached' && attached.status !== 'already-complete')) {
    throw new Error('华为人像摄影风格写入失败：' + (attached?.message ?? attached?.status ?? '无效结果'));
  }
  if (!await bridge.verify(styledOutput)) throw new Error('附加摄影风格后的人像输出校验失败');
  return styledOutput;
}
