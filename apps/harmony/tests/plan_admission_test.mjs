import assert from 'node:assert/strict';
import {
  decodeAppleLiveDiscoverResult,
  decodeAppleLivePairExportResult,
  decodeAppleLivePairResult,
  decodeGoogleMotionExportResult,
  decodeOutputPlan,
  decodePipelineResult,
  detectSourceStylesLevel,
  evaluatePlanAdmission
} from '../entry/src/main/ets/queue/PlanAdmission.ts';
import { DEFAULT_SETTINGS, applyOutputTarget } from '../entry/src/main/ets/settings/SettingsModel.ts';

const oppoPlan = decodeOutputPlan(JSON.stringify({
  success: true,
  convertible: true,
  classification: { modeKey: 'normal', folderName: '普通拍照', status: 'ok', hdrKind: 'lhdr', family: 'oppo' },
  policy: { admitted: true, reason: null },
  output: { fileName: 'IMG_iso.heic', container: 'heic', lossy: false }
}));
assert.deepEqual(
  evaluatePlanAdmission(oppoPlan, DEFAULT_SETTINGS),
  { admitted: true, reason: '', stillNeedsConversion: true }
);

const huaweiBlockedPlan = decodeOutputPlan(JSON.stringify({
  success: true,
  convertible: true,
  classification: { modeKey: null, folderName: null, status: null, hdrKind: 'iso', family: 'huawei' },
  huawei: { isHdr: true, portraitReady: false },
  policy: { admitted: false, reason: '华为 HDR 原生兼容 Apple 照片，无需转换' }
}));
const huaweiDecision = evaluatePlanAdmission(huaweiBlockedPlan, DEFAULT_SETTINGS);
assert.equal(huaweiDecision.admitted, false);
assert.equal(huaweiDecision.refusalKind, 'request');
assert.match(huaweiDecision.reason, /华为 HDR/);

// Commit 82b43e0b: paired Apple Live Photo with ISO still is admitted when not stillOnly
const isoLiveStillPlan = decodeOutputPlan(JSON.stringify({
  success: true,
  convertible: false,
  convertError: '已经为标准 ISO',
  refusalKind: 'request',
  classification: { modeKey: null, folderName: null, status: null, hdrKind: 'iso', family: 'iso' },
  policy: { admitted: true, reason: null }
}));
assert.equal(evaluatePlanAdmission(isoLiveStillPlan, DEFAULT_SETTINGS).admitted, false);
const pairedAppleDecision = evaluatePlanAdmission(
  isoLiveStillPlan,
  applyOutputTarget(DEFAULT_SETTINGS, 'appleHeic'),
  { hasVerifiedAppleLivePair: true }
);
assert.deepEqual(pairedAppleDecision, { admitted: true, reason: '', stillNeedsConversion: false });

// Paired Google JPEG / HEIC export is admitted cleanly on ISO still without converting still first
const pairedGoogleDecision = evaluatePlanAdmission(
  isoLiveStillPlan,
  DEFAULT_SETTINGS,
  { hasVerifiedAppleLivePair: true, appleLivePhotoModeOverride: 'googleJpeg' }
);
assert.deepEqual(pairedGoogleDecision, { admitted: true, reason: '', stillNeedsConversion: false });

// stillOnly removes Live Photo exemption on already-ISO still
const stillOnlyDecision = evaluatePlanAdmission(
  isoLiveStillPlan,
  DEFAULT_SETTINGS,
  { hasVerifiedAppleLivePair: true, appleLivePhotoModeOverride: 'stillOnly' }
);
assert.equal(stillOnlyDecision.admitted, false);
assert.equal(stillOnlyDecision.refusalKind, 'request');

// Damaged file is still rejected even when paired
const damagedPlan = decodeOutputPlan(JSON.stringify({
  success: true,
  convertible: false,
  convertError: 'broken box',
  refusalKind: 'unusable',
  classification: { modeKey: null, folderName: null, status: null, hdrKind: null, family: null },
  policy: { admitted: true, reason: null }
}));
assert.equal(
  evaluatePlanAdmission(damagedPlan, DEFAULT_SETTINGS, { hasVerifiedAppleLivePair: true }).admitted,
  false
);

// Styles level helper + JSON report decoders
assert.equal(detectSourceStylesLevel(false, false), 0);
assert.equal(detectSourceStylesLevel(true, false), 2);
assert.equal(detectSourceStylesLevel(true, true), 3);

assert.equal(decodePipelineResult('{"success":true,"stage":"done","container":"jpeg","lossy":true}').lossy, true);
assert.equal(decodeAppleLiveDiscoverResult('{"found":true,"moviePath":"/a/b.mov"}').moviePath, '/a/b.mov');
assert.equal(decodeAppleLivePairResult('{"paired":true}').paired, true);
assert.equal(decodeGoogleMotionExportResult('{"success":true,"container":"google-jpeg"}').container, 'google-jpeg');
assert.equal(decodeAppleLivePairExportResult('{"success":true,"bundlePath":"/a/x.pvt"}').bundlePath, '/a/x.pvt');

console.log('Harmony plan admission tests passed');
