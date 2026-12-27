import { effectiveAppleLivePhotoMode } from '../settings/SettingsModel.ts';
import type { AppleLivePhotoMode, NativeSettings } from '../settings/SettingsModel.ts';
import type {
  NativeAdmissionOptions,
  NativeAppleLiveDiscoverResult,
  NativeAppleLivePairExportResult,
  NativeAppleLivePairResult,
  NativeGoogleMotionExportResult,
  NativeOutputPlan,
  NativePipelineResult
} from './NativeTypes';

export interface PlanAdmissionOptions {
  hasVerifiedAppleLivePair?: boolean;
  appleLivePhotoModeOverride?: AppleLivePhotoMode;
}

export interface PlanAdmissionDecision {
  admitted: boolean;
  refusalKind?: 'unusable' | 'request';
  reason: string;
  stillNeedsConversion: boolean;
}

function parseJsonObject(rawJson: string, fallbackError: string): Record<string, Object> {
  let parsed: Object;
  try {
    parsed = JSON.parse(rawJson) as Object;
  } catch (error) {
    throw new Error(fallbackError);
  }
  if (parsed === null || typeof parsed !== 'object' || Array.isArray(parsed)) {
    throw new Error(fallbackError);
  }
  return parsed as Record<string, Object>;
}

export function decodeOutputPlan(rawJson: string): NativeOutputPlan {
  return parseJsonObject(rawJson, '输出计划报告无效') as Object as NativeOutputPlan;
}

export function decodePipelineResult(rawJson: string): NativePipelineResult {
  return parseJsonObject(rawJson, '管线转换报告无效') as Object as NativePipelineResult;
}

export function decodeAppleLiveDiscoverResult(rawJson: string): NativeAppleLiveDiscoverResult {
  return parseJsonObject(rawJson, '实况视频发现报告无效') as Object as NativeAppleLiveDiscoverResult;
}

export function decodeAppleLivePairResult(rawJson: string): NativeAppleLivePairResult {
  return parseJsonObject(rawJson, '实况配对校验报告无效') as Object as NativeAppleLivePairResult;
}

export function decodeGoogleMotionExportResult(rawJson: string): NativeGoogleMotionExportResult {
  return parseJsonObject(rawJson, 'Google 动态照片导出报告无效') as Object as NativeGoogleMotionExportResult;
}

export function decodeAppleLivePairExportResult(rawJson: string): NativeAppleLivePairExportResult {
  return parseJsonObject(rawJson, 'Apple 实况重打包报告无效') as Object as NativeAppleLivePairExportResult;
}

function refusalMessage(reason: string | null | undefined, fallback: string): string {
  if (reason === 'source already carries Photographic Styles 3') return '这张照片已有摄影风格 3，无需重复写入。';
  if (reason === 'source already carries Photographic Styles') return '这张照片已有摄影风格，无需重复写入。';
  if (reason?.startsWith('Apple Portrait layers cannot be added to a standard ISO HDR HEIC')) {
    return '此 ISO HDR HEIC 无法在保留增益图的同时添加 Apple 人像。';
  }
  if (reason === 'ISO HDR JPEG export requires a HEIC source with an HDR gain map') {
    return '请用带 HDR 增益图的 HEIC 原片导出 ISO HDR JPEG，或更改输出格式。';
  }
  if (reason === 'The 1×1 identity gain map contains no HDR detail') {
    return '这张照片的增益图没有 HDR 亮度信息，无法导出 ISO HDR JPEG。请改用 HEIC。';
  }
  return reason === undefined || reason === null || reason.length === 0 ? fallback : reason;
}

export function outputOptionRefusal(plan: NativeOutputPlan | undefined, settings: NativeSettings,
  live?: AppleLivePhotoMode): string {
  if (!plan) return '';
  if (!plan.success || plan.refusalKind === 'unusable') {
    return plan.errorMessage || plan.convertError || '无法读取输入照片';
  }
  const choices: NativeAdmissionOptions | undefined = plan.admissionOptions;
  if (!choices) return '';
  if (live === 'googleHeic') return '';
  if (live === 'googleJpeg' || settings.outputContainer === 'jpeg') {
    return choices.jpeg ? refusalMessage(choices.jpeg, '请选择带 HDR 增益图的 HEIC') : '';
  }
  if (settings.outputMode === 'oppo') {
    return (settings.oppoCompat === 0 ? choices.apple : choices.oppo) ?? '';
  }
  if (settings.applePortrait) return plan.huawei?.portraitReady ? '' : refusalMessage(choices.portrait, '');
  if (plan.huawei?.isHdr && (plan.isMotionPhoto || settings.applePhotographicStyles)) return '';
  if (settings.applePhotographicStyles3) return refusalMessage(choices.styles3, '');
  if (settings.applePhotographicStyles) return refusalMessage(choices.styles2, '');
  return live === 'appleLivePhoto' ? '' : choices.apple ?? '';
}

/** A paired still can bypass conversion only when it can actually be reused. */
export function evaluatePlanAdmission(
  plan: NativeOutputPlan,
  settings: NativeSettings,
  options?: PlanAdmissionOptions
): PlanAdmissionDecision {
  if (plan.success !== true) {
    return {
      admitted: false,
      refusalKind: 'unusable',
      reason: plan.errorMessage !== undefined && plan.errorMessage.length > 0
        ? plan.errorMessage
        : '无法读取输入照片',
      stillNeedsConversion: false
    };
  }

  const paired: boolean = options?.hasVerifiedAppleLivePair === true;
  const effectiveLiveMode: AppleLivePhotoMode = effectiveAppleLivePhotoMode(
    settings,
    options?.appleLivePhotoModeOverride
  );
  const hdrKind: string | null = plan.classification?.hdrKind ?? null;
  const convertible: boolean = plan.convertible === true;
  const refusalKind: 'unusable' | 'request' | null = plan.refusalKind ?? null;

  if (refusalKind === 'unusable') {
    return {
      admitted: false, refusalKind: 'unusable',
      reason: refusalMessage(plan.convertError, '文件损坏或无法解析'), stillNeedsConversion: false
    };
  }

  const heic = settings.outputContainer === 'heic';
  const wantsLayers = settings.applePhotographicStyles || settings.applePhotographicStyles3 ||
    settings.applePortrait;
  // Both Google exporters take the original, verified pair. JPEG also needs a real HDR gain map.
  if (paired && (effectiveLiveMode === 'googleHeic' ||
    (effectiveLiveMode === 'googleJpeg' && convertible) ||
    (effectiveLiveMode === 'appleLivePhoto' && (plan.requestSatisfied === true || !wantsLayers)))) {
    return { admitted: true, reason: '', stillNeedsConversion: false };
  }

  if (plan.policy !== undefined && plan.policy.admitted === false) {
    return {
      admitted: false,
      refusalKind: 'request',
      reason: plan.policy.reason !== undefined && plan.policy.reason !== null && plan.policy.reason.length > 0
        ? plan.policy.reason
        : '华为 HDR 原生兼容 Apple 照片，无需转换',
      stillNeedsConversion: false
    };
  }

  // Huawei portraits and HDR stills have dedicated lossless paths.
  if (heic && settings.outputMode === 'apple' &&
    ((plan.huawei?.portraitReady === true && settings.applePortrait) ||
      (plan.huawei?.isHdr === true && !settings.applePortrait &&
        (plan.isMotionPhoto === true || settings.applePhotographicStyles || settings.applePhotographicStyles3)))) {
    return { admitted: true, reason: '', stillNeedsConversion: true };
  }

  if (!convertible) {
    const isRequest: boolean = refusalKind === 'request' || hdrKind === 'iso' || settings.outputContainer === 'jpeg';
    return {
      admitted: false,
      refusalKind: isRequest ? 'request' : 'unusable',
      reason: refusalMessage(plan.convertError,
        isRequest ? '当前输出配置无法应用于该照片' : '不支持的输入照片或未检测到 HDR 增益映射'),
      stillNeedsConversion: false
    };
  }
  return { admitted: true, reason: '', stillNeedsConversion: true };
}

/** Determine source Styles level from photo details (`applePhotographicStyles` / `verifyStyles3Output`). */
export function detectSourceStylesLevel(
  hasStyles?: boolean,
  hasStyles3?: boolean
): number {
  if (hasStyles3 === true) {
    return 3;
  }
  if (hasStyles === true) {
    return 2;
  }
  return 0;
}
