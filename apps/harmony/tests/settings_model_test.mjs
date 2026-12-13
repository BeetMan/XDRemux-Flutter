import assert from 'node:assert/strict';
import { SettingsPersistence } from '../entry/src/main/ets/settings/SettingsPersistence.ts';
import {
  APPLE_LIVE_PHOTO_DEFAULT_POLICY_OPTIONS,
  APPLE_LIVE_PHOTO_MODE_OPTIONS,
  DEFAULT_JPEG_QUALITY,
  DEFAULT_SETTINGS,
  MAX_JPEG_QUALITY,
  MIN_JPEG_QUALITY,
  OPPO_CAMERA_TAIL_OPTIONS,
  OPPO_COMPAT_OPTIONS,
  SettingsSaveQueue,
  appleLivePhotoDefaultPolicyLabel,
  appleLivePhotoModeLabel,
  applyOutputTarget,
  decodeSettingsJson,
  effectiveAppleLivePhotoMode,
  modeKeyForSettings,
  modeLabel,
  normalizeSettings,
  outputTargetOf,
  serializeSettings,
  settingsEqual,
  settingsToPipelineConfigJson,
  usesJpegQuality
} from '../entry/src/main/ets/settings/SettingsModel.ts';

const assertDefaults = () => {
  assert.deepEqual(DEFAULT_SETTINGS, {
    outputMode: 'oppo',
    oppoCompat: 2,
    oppoCameraTail: 255,
    applePhotographicStyles: false,
    applePhotographicStyles3: false,
    applePortrait: false,
    outputContainer: 'heic',
    jpegQuality: DEFAULT_JPEG_QUALITY,
    appleLivePhotoDefaultPolicy: 'auto'
  });
  assert.equal(MIN_JPEG_QUALITY, 50);
  assert.equal(MAX_JPEG_QUALITY, 100);
  assert.equal(DEFAULT_JPEG_QUALITY, 95);
  assert.deepEqual(OPPO_COMPAT_OPTIONS.map((option) => option.value), [1, 2, 3, 4, 5, 6, 0]);
  assert.deepEqual(OPPO_CAMERA_TAIL_OPTIONS.map((option) => option.value), [255, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9]);
  assert.deepEqual(
    APPLE_LIVE_PHOTO_DEFAULT_POLICY_OPTIONS.map((option) => option.value),
    ['auto', 'appleLivePhoto', 'googleHeic', 'googleJpeg', 'stillOnly']
  );
  assert.deepEqual(
    APPLE_LIVE_PHOTO_MODE_OPTIONS.map((option) => option.value),
    ['appleLivePhoto', 'googleHeic', 'googleJpeg', 'stillOnly']
  );
};

const assertModeTransitions = () => {
  const apple = normalizeSettings({ ...DEFAULT_SETTINGS, outputMode: 'oppo', applePortrait: true });
  assert.equal(apple.outputMode, 'apple');
  assert.equal(apple.oppoCompat, 0);
  assert.equal(apple.oppoCameraTail, 0);

  const appleFeatures = normalizeSettings({
    ...DEFAULT_SETTINGS,
    outputMode: 'oppo',
    applePhotographicStyles: true,
    applePortrait: true
  });
  assert.equal(appleFeatures.outputMode, 'apple');
  assert.equal(modeLabel(appleFeatures), 'Apple 标准 · 摄影风格 2 · 人像数据');

  const styles3 = normalizeSettings({
    ...DEFAULT_SETTINGS,
    outputMode: 'oppo',
    oppoCompat: 2,
    oppoCameraTail: 255,
    applePhotographicStyles: false,
    applePhotographicStyles3: true
  });
  assert.deepEqual(styles3, {
    ...DEFAULT_SETTINGS,
    outputMode: 'apple',
    oppoCompat: 0,
    oppoCameraTail: 0,
    applePhotographicStyles: true,
    applePhotographicStyles3: true
  });
  assert.equal(modeLabel(styles3), 'Apple 标准 · 摄影风格 3');

  const explicitOff = normalizeSettings({ ...DEFAULT_SETTINGS, oppoCompat: 0, oppoCameraTail: 9 });
  assert.equal(explicitOff.outputMode, 'oppo');
  assert.equal(explicitOff.oppoCompat, 0);
  assert.equal(explicitOff.oppoCameraTail, 9);

  // 3-way target transitions (OPPO HEIC <-> Apple HEIC <-> ISO HDR JPEG)
  const jpegTarget = applyOutputTarget({ ...appleFeatures, jpegQuality: 88 }, 'hdrJpeg');
  assert.equal(outputTargetOf(jpegTarget), 'hdrJpeg');
  assert.equal(jpegTarget.outputContainer, 'jpeg');
  assert.equal(jpegTarget.jpegQuality, 88);
  assert.equal(jpegTarget.oppoCompat, 0);
  assert.equal(jpegTarget.oppoCameraTail, 0);
  assert.equal(jpegTarget.applePhotographicStyles, false);
  assert.equal(jpegTarget.applePhotographicStyles3, false);
  assert.equal(jpegTarget.applePortrait, false);
  assert.equal(modeKeyForSettings(jpegTarget), 'jpeg');
  assert.equal(modeLabel(jpegTarget), 'ISO HDR JPEG · 质量 88%');

  const backToOppo = applyOutputTarget(jpegTarget, 'oppoHeic');
  assert.equal(outputTargetOf(backToOppo), 'oppoHeic');
  assert.equal(backToOppo.oppoCompat, 2);
  assert.equal(backToOppo.oppoCameraTail, 255);
  assert.equal(backToOppo.outputContainer, 'heic');

  const explicitOffOppo = { ...DEFAULT_SETTINGS, oppoCompat: 0, oppoCameraTail: 0 };
  const stayedOff = applyOutputTarget(explicitOffOppo, 'oppoHeic');
  assert.equal(stayedOff.oppoCompat, 0);

  // Live Photo policy & JPEG quality conditional slider checks
  assert.equal(effectiveAppleLivePhotoMode(DEFAULT_SETTINGS), 'googleHeic');
  assert.equal(effectiveAppleLivePhotoMode(applyOutputTarget(DEFAULT_SETTINGS, 'appleHeic')), 'appleLivePhoto');
  assert.equal(effectiveAppleLivePhotoMode(jpegTarget), 'googleJpeg');
  assert.equal(effectiveAppleLivePhotoMode(DEFAULT_SETTINGS, 'stillOnly'), 'stillOnly');
  assert.equal(usesJpegQuality(DEFAULT_SETTINGS), false);
  assert.equal(usesJpegQuality(jpegTarget), true);
  assert.equal(usesJpegQuality(DEFAULT_SETTINGS, 'googleJpeg'), true);
  assert.equal(appleLivePhotoDefaultPolicyLabel('auto'), '跟随输出目标');
  assert.equal(appleLivePhotoModeLabel('appleLivePhoto'), 'Apple 实况（保留）');

  const pipelineCfg = JSON.parse(settingsToPipelineConfigJson(
    { ...DEFAULT_SETTINGS, oppoCompat: 5, oppoCameraTail: 4, jpegQuality: 90 }
  ));
  assert.equal(pipelineCfg.outputMode, 'oppo');
  assert.equal(pipelineCfg.outputContainer, 'heic');
  assert.equal(pipelineCfg.oppoCompatibility, 'isoNoLocal');
  assert.equal(pipelineCfg.oppoCameraTail, 'preserveWithoutPortrait');
  assert.equal(pipelineCfg.jpegQuality, 90);
};

const assertStorageValidation = () => {
  const encoded = serializeSettings(DEFAULT_SETTINGS);
  assert.deepEqual(decodeSettingsJson(encoded), { values: DEFAULT_SETTINGS, warning: '' });
  for (const raw of ['', 'null', '[]', '3', '"settings"', '{bad json']) {
    const result = decodeSettingsJson(raw);
    if (raw === '') {
      assert.equal(result.warning, '');
    } else {
      assert.match(result.warning, /设置文件无效/);
      assert.deepEqual(result.values, DEFAULT_SETTINGS);
    }
  }
  const wrongEnum = decodeSettingsJson(JSON.stringify({
    schema: 1,
    outputMode: 'oppo',
    oppoCompat: 8,
    oppoCameraTail: 255,
    applePhotographicStyles: false,
    applePortrait: false
  }));
  assert.match(wrongEnum.warning, /OPPO 兼容值错误/);

  const wrongType = decodeSettingsJson(JSON.stringify({
    schema: 1,
    outputMode: 'oppo',
    oppoCompat: 2,
    oppoCameraTail: 255,
    applePhotographicStyles: 1,
    applePortrait: false
  }));
  assert.match(wrongType.warning, /布尔值错误/);
  const legacyStrict = decodeSettingsJson(JSON.stringify({
    schema: 1,
    outputMode: 'oppo',
    oppoCompat: 2,
    oppoCameraTail: 255,
    strictTmap: true,
    applePhotographicStyles: false,
    applePortrait: false
  }));
  assert.equal(legacyStrict.warning, '');
  assert.deepEqual(legacyStrict.values, DEFAULT_SETTINGS);
  assert.equal(legacyStrict.values.applePhotographicStyles3, false);
  const invalidStyles3 = decodeSettingsJson(JSON.stringify({
    schema: 1,
    outputMode: 'apple',
    oppoCompat: 0,
    oppoCameraTail: 0,
    applePhotographicStyles: true,
    applePhotographicStyles3: 'yes',
    applePortrait: false
  }));
  assert.match(invalidStyles3.warning, /布尔值错误/);
  const persistedStyles3 = JSON.parse(serializeSettings(normalizeSettings({
    ...DEFAULT_SETTINGS,
    applePhotographicStyles3: true
  })));
  assert.equal(persistedStyles3.applePhotographicStyles3, true);
  assert.equal('strictTmap' in persistedStyles3, false);
  const wrongSchema = decodeSettingsJson(JSON.stringify({
    schema: 2,
    outputMode: 'oppo',
    oppoCompat: 2,
    oppoCameraTail: 255,
    applePhotographicStyles: false,
    applePortrait: false
  }));
  assert.match(wrongSchema.warning, /版本不受支持/);

  // Schema 1 backward compatibility when v0.5.0 fields are absent
  const legacyV04 = decodeSettingsJson(JSON.stringify({
    schema: 1,
    outputMode: 'apple',
    oppoCompat: 0,
    oppoCameraTail: 0,
    applePhotographicStyles: true,
    applePhotographicStyles3: false,
    applePortrait: false
  }));
  assert.equal(legacyV04.warning, '');
  assert.equal(legacyV04.values.outputContainer, 'heic');
  assert.equal(legacyV04.values.jpegQuality, 95);
  assert.equal(legacyV04.values.appleLivePhotoDefaultPolicy, 'auto');

  // JPEG quality bounds & policy validation
  for (const badQuality of [49, 101, 95.5, '95']) {
    const res = decodeSettingsJson(JSON.stringify({
      ...DEFAULT_SETTINGS,
      schema: 1,
      outputContainer: 'jpeg',
      jpegQuality: badQuality
    }));
    assert.match(res.warning, /JPEG 质量错误/);
  }
  const badPolicy = decodeSettingsJson(JSON.stringify({
    ...DEFAULT_SETTINGS,
    schema: 1,
    appleLivePhotoDefaultPolicy: 'invalid-policy'
  }));
  assert.match(badPolicy.warning, /Apple 实况默认策略错误/);
};

const assertSerialWritesAndFailureRecovery = async () => {
  const calls = [];
  let rejectFirst = true;
  const queue = new SettingsSaveQueue(async (values) => {
    calls.push(values.oppoCompat);
    await Promise.resolve();
    if (rejectFirst) {
      rejectFirst = false;
      throw new Error('synthetic flush failure');
    }
  });
  const firstValues = { ...DEFAULT_SETTINGS, oppoCompat: 1 };
  const secondValues = { ...DEFAULT_SETTINGS, oppoCompat: 6 };
  const first = queue.enqueue(firstValues).catch(() => undefined);
  // The queue must snapshot caller-owned objects before an async write starts.
  firstValues.oppoCompat = 4;
  const second = queue.enqueue(secondValues);
  await Promise.all([first, second]);
  assert.deepEqual(calls, [1, 6]);
  assert.equal(settingsEqual(secondValues, { ...DEFAULT_SETTINGS, oppoCompat: 6 }), true);
};

const fakePreferences = (initialRaw) => {
  let raw = initialRaw;
  let pending = initialRaw;
  let failNextFlush = false;
  return {
    get raw() {
      return raw;
    },
    failNext() {
      failNextFlush = true;
    },
    has: async () => raw !== undefined,
    getString: async () => raw ?? '',
    putString: (value) => {
      pending = value;
    },
    delete: () => {
      pending = undefined;
    },
    flush: async () => {
      if (failNextFlush) {
        failNextFlush = false;
        throw new Error('synthetic flush failure');
      }
      raw = pending;
    }
  };
};

const assertPersistenceRollback = async () => {
  const corrupt = fakePreferences('{broken persisted settings');
  const corruptPersistence = new SettingsPersistence(corrupt);
  const corruptLoad = await corruptPersistence.load();
  assert.match(corruptLoad.warning, /原数据未覆盖/);
  corrupt.failNext();
  await assert.rejects(
    corruptPersistence.save({ ...DEFAULT_SETTINGS, applePhotographicStyles: true, outputMode: 'apple' }),
    /已保留未保存草稿/
  );
  assert.equal(corrupt.raw, '{broken persisted settings');
  await corruptPersistence.save({ ...DEFAULT_SETTINGS, applePhotographicStyles: true, outputMode: 'apple' });
  assert.match(corrupt.raw, /"applePhotographicStyles":true/);

  const normalizedStore = fakePreferences(undefined);
  const normalizedPersistence = new SettingsPersistence(normalizedStore);
  await normalizedPersistence.load();
  await normalizedPersistence.save({ ...DEFAULT_SETTINGS, outputMode: 'oppo', applePortrait: true });
  const afterSave = await normalizedPersistence.load();
  assert.equal(afterSave.values.outputMode, 'apple');
  assert.equal(afterSave.values.oppoCompat, 0);
  assert.equal(afterSave.values.oppoCameraTail, 0);
  assert.equal(afterSave.values.applePortrait, true);
  assert.match(normalizedStore.raw, /"outputMode":"apple"/);

  const missing = fakePreferences(undefined);
  const missingPersistence = new SettingsPersistence(missing);
  const missingLoad = await missingPersistence.load();
  assert.equal(missingLoad.warning, '');
  missing.failNext();
  await assert.rejects(missingPersistence.save({ ...DEFAULT_SETTINGS, oppoCompat: 6 }));
  assert.equal(missing.raw, undefined);
};

assertDefaults();
assertModeTransitions();
assertStorageValidation();
await assertSerialWritesAndFailureRecovery();
await assertPersistenceRollback();
console.log('Harmony settings model tests passed: defaults/mapping/transitions/schema/serial writer/core persistence rollback');
