import assert from 'node:assert/strict';
import {
  decodeAppleLiveDiscoverResult,
  decodeAppleLivePairExportResult,
  decodeAppleLivePairResult,
  decodeGoogleMotionExportResult,
  decodeOutputPlan,
  decodePipelineResult,
  detectSourceStylesLevel,
  evaluatePlanAdmission,
  outputOptionRefusal
} from '../entry/src/main/ets/queue/PlanAdmission.ts';
import { DEFAULT_SETTINGS, applyOutputTarget, settingsForLiveStill } from '../entry/src/main/ets/settings/SettingsModel.ts';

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

// A verified, already-satisfied ISO still can be reused for the Apple Live pair.
const isoLiveStillPlan = decodeOutputPlan(JSON.stringify({
  success: true,
  convertible: false,
  requestSatisfied: true,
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

const livePhoto = { hasVerifiedAppleLivePair: true };
const appleStyles = { ...applyOutputTarget(DEFAULT_SETTINGS, 'appleHeic'),
  applePhotographicStyles: true, applePhotographicStyles3: true, jpegQuality: 90 };
const googleSettings = settingsForLiveStill(appleStyles, 'googleJpeg');
assert.equal(googleSettings.outputContainer, 'jpeg');
assert.equal(googleSettings.applePhotographicStyles3, false);
assert.equal(googleSettings.jpegQuality, 90);
assert.equal(appleStyles.applePhotographicStyles3, true);
assert.equal(settingsForLiveStill(googleSettings, 'appleLivePhoto').outputMode, 'apple');
assert.equal(settingsForLiveStill(googleSettings, 'googleHeic').outputContainer, 'heic');
assert.equal(settingsForLiveStill(googleSettings, 'stillOnly').outputContainer, 'jpeg');

const identity = { ...isoLiveStillPlan, requestSatisfied: false,
  convertError: 'The 1×1 identity gain map contains no HDR detail' };
for (const opts of [{}, { ...livePhoto, appleLivePhotoModeOverride: 'googleJpeg' }]) {
  const refusal = evaluatePlanAdmission(identity, googleSettings, opts);
  assert.equal(refusal.admitted, false);
  assert.match(refusal.reason, /没有 HDR 亮度信息/);
}
assert.match(evaluatePlanAdmission({ ...identity, classification: { hdrKind: null },
  convertError: 'ISO HDR JPEG export requires a HEIC source with an HDR gain map' }, googleSettings).reason,
  /带 HDR 增益图的 HEIC/);
assert.deepEqual(evaluatePlanAdmission({ ...isoLiveStillPlan, convertible: true },
  googleSettings, livePhoto), { admitted: true, reason: '', stillNeedsConversion: false });
assert.deepEqual(evaluatePlanAdmission(isoLiveStillPlan, DEFAULT_SETTINGS,
  { ...livePhoto, appleLivePhotoModeOverride: 'googleHeic' }),
  { admitted: true, reason: '', stillNeedsConversion: false });
assert.equal(evaluatePlanAdmission({ ...isoLiveStillPlan, requestSatisfied: false }, appleStyles, livePhoto).admitted, false);
assert.equal(evaluatePlanAdmission({ ...isoLiveStillPlan, requestSatisfied: false, convertible: true },
  appleStyles, livePhoto).stillNeedsConversion, true);
assert.equal(evaluatePlanAdmission({ ...isoLiveStillPlan, huawei: { portraitReady: true } },
  { ...appleStyles, applePortrait: true }).admitted, true);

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

// An unedited, verified SDR pair can be packaged as-is. No static or JPEG exemption.
const sdr = { success: true, convertible: false, classification: { hdrKind: null },
  policy: { admitted: true }, requestSatisfied: false, refusalKind: null, convertError: 'No gain map' };
const apple = applyOutputTarget(DEFAULT_SETTINGS, 'appleHeic');
for (const mode of ['appleLivePhoto', 'googleHeic', 'googleJpeg', 'stillOnly']) {
  const output = settingsForLiveStill(apple, mode);
  const options = { ...livePhoto, appleLivePhotoModeOverride: mode };
  const result = evaluatePlanAdmission(sdr, output, options);
  assert.equal(result.admitted, ['appleLivePhoto', 'googleHeic'].includes(mode), mode);
  assert.equal(result.stillNeedsConversion, false);
  assert.equal(evaluatePlanAdmission(sdr, output).admitted, false);
  assert.equal(evaluatePlanAdmission(damagedPlan, output, options).admitted, false);
}
assert.equal(evaluatePlanAdmission(sdr, appleStyles, livePhoto).admitted, false);
assert.equal(evaluatePlanAdmission(sdr, { ...apple, applePortrait: true }, livePhoto).admitted, false);
assert.equal(evaluatePlanAdmission({ ...sdr, convertible: true }, appleStyles, livePhoto).stillNeedsConversion, true);

// A plain JPEG with a core-generated identity gain map can receive Styles 2/3.
for (const styles3 of [false, true]) {
  const jpeg = { success: true, convertible: true, classification: { hdrKind: 'uhdr' } };
  assert.deepEqual(evaluatePlanAdmission(jpeg, { ...appleStyles, applePhotographicStyles3: styles3 }),
    { admitted: true, reason: '', stillNeedsConversion: true });
}

const huaweiMotion = { ...sdr, huawei: { isHdr: true }, isMotionPhoto: true };
assert.equal(evaluatePlanAdmission(huaweiMotion, apple).admitted, true);
assert.equal(evaluatePlanAdmission({ ...huaweiMotion, isMotionPhoto: false }, appleStyles).admitted, true);
assert.equal(evaluatePlanAdmission({ ...huaweiMotion, refusalKind: 'unusable' }, appleStyles).admitted, false);
assert.equal(evaluatePlanAdmission(huaweiBlockedPlan, apple).admitted, false);
assert.equal(evaluatePlanAdmission(huaweiMotion, googleSettings).admitted, false);
assert.equal(evaluatePlanAdmission(huaweiMotion, { ...apple, applePortrait: true }).admitted, false);

// Styles level helper + JSON report decoders
assert.equal(detectSourceStylesLevel(false, false), 0);
assert.equal(detectSourceStylesLevel(true, false), 2);
assert.equal(detectSourceStylesLevel(true, true), 3);

assert.equal(decodePipelineResult('{"success":true,"stage":"done","container":"jpeg","lossy":true}').lossy, true);
assert.equal(decodeAppleLiveDiscoverResult('{"found":true,"moviePath":"/a/b.mov"}').moviePath, '/a/b.mov');
assert.equal(decodeAppleLivePairResult('{"paired":true}').paired, true);
assert.equal(decodeGoogleMotionExportResult('{"success":true,"container":"google-jpeg"}').container, 'google-jpeg');
assert.equal(decodeAppleLivePairExportResult('{"success":true,"bundlePath":"/a/x.pvt"}').bundlePath, '/a/x.pvt');

const options = {
  success: true, admissionOptions: {
    apple: '已是标准 HEIC', oppo: null, styles2: null, styles3: '没有可升级的基础风格',
    portrait: '没有深度图', jpeg: 'The 1×1 identity gain map contains no HDR detail'
  }
};
assert.equal(outputOptionRefusal(options, DEFAULT_SETTINGS), '');
assert.equal(outputOptionRefusal(options, { ...DEFAULT_SETTINGS, oppoCompat: 0 }), '已是标准 HEIC');
assert.equal(outputOptionRefusal(options, apple), '已是标准 HEIC');
assert.equal(outputOptionRefusal(options, apple, 'appleLivePhoto'), '', 'a pair can reuse the still without any edits');
assert.equal(outputOptionRefusal(options, { ...apple, applePhotographicStyles: true }), '');
assert.match(outputOptionRefusal(options, appleStyles, 'appleLivePhoto'), /基础风格/);
assert.match(outputOptionRefusal(options, { ...apple, applePortrait: true }), /深度图/);
assert.equal(outputOptionRefusal({ ...options, huawei: { portraitReady: true } }, { ...apple, applePortrait: true }), '');
assert.match(outputOptionRefusal(options, googleSettings, 'googleJpeg'), /HDR 亮度/);
assert.equal(outputOptionRefusal(options, DEFAULT_SETTINGS, 'googleHeic'), '');
assert.equal(outputOptionRefusal({ ...options, refusalKind: 'unusable', convertError: '损坏' },
  DEFAULT_SETTINGS, 'googleHeic'), '损坏');
console.log('Harmony plan admission tests passed');
