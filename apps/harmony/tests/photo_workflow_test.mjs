import assert from 'node:assert/strict';
import test from 'node:test';
import { DEFAULT_SETTINGS, applyOutputTarget } from '../entry/src/main/ets/settings/SettingsModel.ts';
import { QueueController } from '../entry/src/main/ets/queue/QueueController.ts';
import { canRetryPhoto, canRunPhoto, deliveryLocation, hasMovingSource, unsavedMovingPhotos, groupPickedFiles, itemSettings, matchesFilter, needsSource,
  photoOutput, photoSource, previewEmbedded, previewPath, resultName, resultTitle, fileStem } from '../entry/src/main/ets/queue/PhotoWorkflow.ts';

const still = { displayName: 'IMG_3672.HEIC', inputPath: '/photo/3672.heic', status: 'pending',
  cleanupStatus: 'none', classification: { hdrKind: 'apple' } };
const live = { ...still, appleLiveMoviePath: '/photo/3672.mov' };
const oppo = applyOutputTarget(DEFAULT_SETTINGS, 'oppoHeic');
const apple = applyOutputTarget(DEFAULT_SETTINGS, 'appleHeic');
const jpeg = applyOutputTarget(DEFAULT_SETTINGS, 'hdrJpeg');

test('the Apple pair uses explicit output, policy, then still target, without changing defaults', () => {
  assert.equal(photoOutput(live, oppo).name, 'IMG_3672_MP.heic');
  assert.equal(photoOutput(live, apple).name, 'IMG_3672.pvt.zip');
  assert.equal(photoOutput(live, jpeg).name, 'IMG_3672_MP.jpg');
  const pinned = { ...jpeg, appleLivePhotoDefaultPolicy: 'googleHeic', jpegQuality: 78 };
  const plan = photoOutput(live, pinned);
  assert.equal(plan.name, 'IMG_3672_MP.heic');
  assert.equal(plan.settings.outputContainer, 'heic');
  assert.equal(pinned.outputContainer, 'jpeg');
  assert.equal(photoOutput(live, pinned, 'appleLivePhoto').name, 'IMG_3672.pvt.zip');
  assert.match(photoOutput(live, pinned, 'googleJpeg').description, /78%/);
  assert.match(photoOutput(live, pinned, 'stillOnly').description, /不含视频/);
  assert.equal(photoOutput(live, pinned, 'stillOnly').name, 'IMG_3672.jpg');
  assert.equal(photoOutput(still, pinned, 'appleLivePhoto').liveMode, undefined);
  assert.equal(photoSource(live), 'Apple 实况');
});

test('a paired still retains existing edits and can still upgrade from Styles 2 to 3', () => {
  const source = { ...live, sourceStyles: 2, sourcePortrait: true };
  const request = { ...apple, applePhotographicStyles: true, applePortrait: true };
  const output = photoOutput(source, request);
  assert.equal(output.settings.applePhotographicStyles, false);
  assert.equal(output.settings.applePortrait, false);
  assert.match(output.description, /保留摄影风格 2/);
  const upgrade = { ...request, applePhotographicStyles3: true };
  assert.equal(photoOutput(source, upgrade).settings.applePhotographicStyles3, true);
  assert.equal(photoOutput({ ...source, sourceStyles: 3 }, upgrade).settings.applePhotographicStyles3, false);
  assert.equal(request.applePhotographicStyles, true);
  assert.equal(photoOutput(still, request).settings.applePhotographicStyles, true);
});

test('only the selected photo takes overrides and restoring defaults clears both', async () => {
  const mode = { modeKey: 'jpeg', modeLabel: 'HDR JPEG', outputContainer: 'jpeg', jpegQuality: 85,
    config: { oppoCompat: 0, oppoCameraTail: 0, strictTmap: 0, applePhotographicStyles: 0, applePortrait: 0 } };
  const queue = new QueueController({ captureMode: () => mode, execute: async () => { throw Error('not expected'); } });
  const a = queue.add({ ...still, sourceUri: 'file://a' });
  const b = queue.add({ ...live, sourceUri: 'file://b' });
  queue.setPhotoOptions(b.id, mode, 'googleJpeg');
  assert.equal(itemSettings(a, apple).outputMode, 'apple');
  assert.equal(itemSettings(b, apple).jpegQuality, 85);
  assert.equal(photoOutput(b, itemSettings(b, apple), b.appleLivePhotoMode).name, 'IMG_3672_MP.jpg');
  queue.setPhotoOptions(b.id, undefined, undefined);
  assert.equal(b.modeOverride, undefined);
  assert.equal(b.appleLivePhotoMode, undefined);
  assert.equal(photoOutput(b, itemSettings(b, apple), b.appleLivePhotoMode).name, 'IMG_3672.pvt.zip');
});

test('Huawei portrait is always Apple HEIC and unrelated stills suppress portrait controls', () => {
  const plan = photoOutput({ ...still, details: { huaweiPortraitReady: true } }, jpeg);
  assert.equal(plan.label, 'Apple 人像');
  assert.equal(plan.settings.outputContainer, 'heic');
  assert.equal(plan.settings.applePortrait, true);
  assert.equal(photoOutput({ ...still, displayName: 'A.png' }, { ...apple, applePortrait: true }).settings.applePortrait, false);
});

test('finished products report their real container and zipped results show the original', () => {
  const item = { ...live, status: 'succeeded', result: { modeKey: 'apple', modeLabel: 'Apple',
    appleLivePhotoMode: 'appleLivePhoto', outputPath: '/out/145263.pvt.zip' } };
  assert.equal(resultName(item), 'IMG_3672.pvt.zip');
  assert.equal(resultTitle(item), 'Apple 实况');
  assert.equal(previewPath(item), live.inputPath);
  assert.equal(previewEmbedded(item), false);
  assert.equal(previewEmbedded({ ...live, result: { outputPath: '/out/x_MP.heic', appleLivePhotoMode: 'googleHeic' } }), true);
  assert.equal(previewEmbedded({ ...live, result: { outputPath: '/out/x_MP.heic', appleLivePhotoMode: 'googleHeic' } }, true), false);
  assert.equal(previewEmbedded({ ...still, details: { motionPhoto: true } }), true);
  item.result = { modeKey: 'jpeg', modeLabel: 'JPEG', outputPath: '/out/125.jpg' };
  assert.equal(previewPath(item), '/out/125.jpg');
  assert.equal(previewPath(item, true), live.inputPath);
  assert.equal(resultTitle(item), 'ISO HDR JPEG');
});

test('expired shares, cleanup and unverified pairs require a decision instead of automatic conversion', () => {
  const expired = { ...still, sourceKind: 'share', inputPath: '', status: 'failed' };
  const mismatch = { ...still, appleLivePairError: '不匹配' };
  assert.equal(needsSource(expired), true);
  assert.equal(canRetryPhoto(expired), false);
  assert.equal(canRetryPhoto({ ...expired, sourceKind: undefined }), true);
  assert.equal(canRunPhoto(mismatch), false);
  assert.equal(matchesFilter(mismatch, 'failed'), true);
  assert.equal(matchesFilter(mismatch, 'pending'), false);
  assert.equal(canRunPhoto({ ...still, cleanupStatus: 'failed' }), false);
  assert.equal(matchesFilter({ ...still, status: 'running' }, 'pending'), true);
  assert.equal(canRunPhoto(still), true);
});

test('import keeps duplicate candidates, encoded names and orphan video count', () => {
  const picked = groupPickedFiles(['file://a/Cat.HEIC', 'file://b/Cat.MOV', 'file://a/cat.mp4?rev=2',
    'file://a/Unpaired.mov', 'file://a/%E8%8A%B1.MOV', 'file://a/花.heic', 'file://a/3672.pvt.zip']);
  assert.equal(picked.movieCount, 4);
  assert.deepEqual(picked.photos, ['file://a/Cat.HEIC', 'file://a/花.heic', 'file://a/3672.pvt.zip']);
  assert.deepEqual(picked.movies.get(fileStem('Cat.HEIC')), ['file://b/Cat.MOV', 'file://a/cat.mp4?rev=2']);
  assert.deepEqual(picked.movies.get('花'), ['file://a/%E8%8A%B1.MOV']);
});

test('delivery location keeps the final picker name and decodes it once', () => {
  assert.equal(deliveryLocation('file://docs/storage/Users/currentUser/Download/Camera/%E8%8A%B1%20(2)_MP.jpg'),
    '下载 / Camera/花 (2)_MP.jpg');
  assert.equal(deliveryLocation('file://docs/storage/Users/currentUser/Documents/%2520.heic'), 'Documents/%20.heic');
  assert.equal(deliveryLocation(''), '');
});

test('moving-photo saves count originals and products independently of file export', () => {
  const paired = { ...live, status: 'succeeded', exportedUri: '/done.jpg',
    result: { appleLivePhotoMode: 'googleJpeg', outputPath: '/done_MP.jpg' } };
  const motion = { ...still, details: { motionPhoto: true } };
  assert.deepEqual(unsavedMovingPhotos([still, paired, motion], true), [paired, motion]);
  assert.deepEqual(unsavedMovingPhotos([still, paired, motion], false), [paired]);
  paired.originalSavedAsMovingPhoto = true;
  assert.deepEqual(unsavedMovingPhotos([paired, motion], true), [motion]);
  assert.deepEqual(unsavedMovingPhotos([paired], false), [paired]);
  paired.result.savedAsMovingPhoto = true;
  assert.deepEqual(unsavedMovingPhotos([paired], false), []);
  assert.equal(hasMovingSource({ ...paired, status: 'failed' }, false), false);
  assert.equal(hasMovingSource({ ...paired, result: { appleLivePhotoMode: 'stillOnly' } }, false), false);
});

test('an unreadable or mismatched companion cannot turn into a still-only run without a decision', async () => {
  const queue = new QueueController({ captureMode: () => { throw Error('not expected'); },
    execute: async () => { throw Error('not expected'); } });
  queue.attach(() => {});
  const item = queue.add({ ...still, sourceUri: 'file://still', appleLivePairError: '未配对' });
  assert.equal(queue.hasPendingItems, false);
  await assert.rejects(queue.startSingle(item.id), /不能单独/);
  await queue.start();
  assert.equal(item.status, 'pending');
  queue.setAppleLivePair(item.id, { moviePath: undefined });
  assert.equal(canRunPhoto(item), true);
});
