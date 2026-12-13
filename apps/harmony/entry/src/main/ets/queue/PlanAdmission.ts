import { effectiveAppleLivePhotoMode } from '../settings/SettingsModel.ts';
import type { AppleLivePhotoMode, NativeSettings } from '../settings/SettingsModel.ts';
import type {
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
  sourceStyles?: number;
  sourcePortrait?: boolean;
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

/**
 * Evaluate pre-conversion admission matching Flutter `planRefusal` and commit 82b43e0b.
 *
 * A verified Apple Live Photo pair is admitted even when its still is already
 * standard ISO HDR (`plan.convertible === false` and `hdrKind === 'iso'`), unless
 * the caller chose `stillOnly` or the file itself is damaged.
 */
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

  const paired: boolean = options?.hasVerifiedAppleLivePair === true;
  const effectiveLiveMode: AppleLivePhotoMode = effectiveAppleLivePhotoMode(
    settings,
    options?.appleLivePhotoModeOverride
  );
  const hdrKind: string | null = plan.classification?.hdrKind ?? null;
  const convertible: boolean = plan.convertible === true;
  const refusalKind: 'unusable' | 'request' | null = plan.refusalKind ?? null;

  if (paired && effectiveLiveMode !== 'stillOnly') {
    if (refusalKind === 'unusable') {
      return {
        admitted: false,
        refusalKind: 'unusable',
        reason: plan.convertError !== undefined && plan.convertError !== null && plan.convertError.length > 0
          ? plan.convertError
          : '文件损坏或无法解析',
        stillNeedsConversion: false
      };
    }
    if (!convertible && hdrKind !== 'iso') {
      return {
        admitted: false,
        refusalKind: refusalKind === 'request' ? 'request' : 'unusable',
        reason: plan.convertError !== undefined && plan.convertError !== null && plan.convertError.length > 0
          ? plan.convertError
          : '当前实况静帧不包含受支持的 HDR 增益映射',
        stillNeedsConversion: false
      };
    }
    if (effectiveLiveMode === 'googleHeic' || effectiveLiveMode === 'googleJpeg') {
      const stillNeedsConversion: boolean = hdrKind !== 'iso' && convertible;
      return {
        admitted: true,
        reason: '',
        stillNeedsConversion: stillNeedsConversion
      };
    }
    if (hdrKind === 'iso' && !convertible) {
      return {
        admitted: true,
        reason: '',
        stillNeedsConversion: false
      };
    }
    if (hdrKind === 'iso' && convertible) {
      const requestedStylesLevel: number = settings.applePhotographicStyles3 ? 3 :
        (settings.applePhotographicStyles ? 2 : 0);
      const currentStyles: number = options?.sourceStyles ?? 0;
      const needsStylesUpgrade: boolean = requestedStylesLevel > currentStyles;
      const needsPortraitAdd: boolean = settings.applePortrait && options?.sourcePortrait !== true;
      return {
        admitted: true,
        reason: '',
        stillNeedsConversion: needsStylesUpgrade || needsPortraitAdd
      };
    }
    return {
      admitted: true,
      reason: '',
      stillNeedsConversion: convertible
    };
  }

  if (!convertible) {
    const isRequest: boolean = refusalKind === 'request' ||
      hdrKind === 'iso' ||
      settings.outputContainer === 'jpeg';
    return {
      admitted: false,
      refusalKind: isRequest ? 'request' : 'unusable',
      reason: plan.convertError !== undefined && plan.convertError !== null && plan.convertError.length > 0
        ? plan.convertError
        : (isRequest ? '当前输出配置无法应用于该照片' : '不支持的输入照片或未检测到 HDR 增益映射'),
      stillNeedsConversion: false
    };
  }

  return {
    admitted: true,
    reason: '',
    stillNeedsConversion: true
  };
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
