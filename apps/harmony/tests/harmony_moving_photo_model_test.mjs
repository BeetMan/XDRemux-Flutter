import assert from 'node:assert/strict';
import { test } from 'node:test';
import { movingPhotoRefusal, movingPhotoTitle, splitMovingPhotoBatch }
  from '../entry/src/main/ets/queue/HarmonyMovingPhotoModel.ts';

const live = { stillPath: '/images/IMG_3715.HEIC', videoPath: '/images/IMG_3715.mov',
  hdrKind: 'iso', appleGainMap: true, durationMs: 10000 };
const iso = { ...live, appleGainMap: false };
const jpeg = { ...iso, stillPath: 'test.JPEG' };

test('Apple auxiliary gain map can coexist with ISO tmap', () => {
  assert.equal(movingPhotoRefusal(live), '');
  assert.equal(movingPhotoRefusal({ ...iso, hdrKind: 'apple' }), '');
  assert.match(movingPhotoRefusal(iso), /JPEG/);
  assert.match(movingPhotoRefusal({ ...iso, hdrKind: 'tmap' }), /JPEG/);
  assert.equal(movingPhotoRefusal(jpeg), '');
});

test('10 seconds is inclusive and missing durations do not pass', () => {
  assert.equal(movingPhotoRefusal(live), '');
  for (const durationMs of [10001, 12000, 0, NaN]) {
    assert.ok(movingPhotoRefusal({ ...live, durationMs }));
  }
});

test('batch preserves order and reports each fallback', () => {
  const photo = { ...jpeg, videoPath: '' };
  const batch = splitMovingPhotoBatch([photo, iso, jpeg, live]);
  assert.deepEqual(batch.photos, [photo]);
  assert.deepEqual(batch.moving, [jpeg, live]);
  assert.deepEqual(batch.fallback.map(f => f.input), [iso]);
  assert.equal(movingPhotoTitle('/dir/A:1.test.jpg'), 'A_1.test');
  assert.equal(movingPhotoTitle('/dir/.jpg'), 'XDRemux');
});
