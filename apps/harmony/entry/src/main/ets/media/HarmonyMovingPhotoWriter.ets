import { common } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { fileIo, fileUri } from '@kit.CoreFileKit';
import { photoAccessHelper } from '@kit.MediaLibraryKit';
import xdremuxNative, { MovingPhotoVideoProbe, PhotoDetails } from 'libentry.so';
import { MovingPhotoInput, movingStillRefusal, movingPhotoRefusal, movingPhotoTitle } from '../queue/HarmonyMovingPhotoModel';
import { decodeAppleLivePairResult } from '../queue/PlanAdmission';
import { parseMotionPhotoJson } from '../queue/MotionPhotoModel';
import { unpackLivePhotoBundle } from '../transfer/LivePhotoImport';

/** A force-stopped preview cannot run its sheet or viewer teardown. */
export async function clearInterruptedPreviews(cacheDir: string): Promise<void> {
  try {
    for (const leaf of await fileIo.listFile(cacheDir)) {
      if (/^(moving|preview)-[0-9]+-[0-9]+$/.test(leaf)) await fileIo.rmdir(cacheDir + '/' + leaf);
    }
  } catch (error) {
    console.warn('无法清理上次的实况预览 ' + (error as Error).message);
  }
}

export interface MovingFiles {
  kind: 'apple' | 'bundle' | 'embedded';
  path: string;
  video?: string;
}

export interface MovingPhotoJob {
  id: string;
  name: string;
  origin: '原片' | '成品' | '收件箱';
  files: (directory: string) => Promise<MovingFiles>;
  onSaved: () => void;
}

export interface SplitPaths {
  stillPath: string;
  videoPath: string;
  primaryVideoPath?: string;
}

export async function splitEmbeddedPhoto(path: string, directory: string): Promise<SplitPaths> {
  const raw: string = await xdremuxNative.motionSplit(path, directory);
  const inspection = parseMotionPhotoJson(raw, path, (await fileIo.stat(path)).size);
  if (inspection.state !== 'motion' || !inspection.report) throw new Error(inspection.message);
  return JSON.parse(raw) as SplitPaths;
}

export interface PreparedMovingPhoto {
  job: MovingPhotoJob;
  input: MovingPhotoInput;
  hasAudio: boolean;
  warning: string;
}

export interface MovingPhotoSaveResult {
  saved: number;
  errors: string[];
  recordErrors: number;
}

export async function prepareMovingPhoto(job: MovingPhotoJob, directory: string): Promise<PreparedMovingPhoto> {
  await fileIo.mkdir(directory, true);
  const files: MovingFiles = await job.files(directory);
  let stillPath: string = files.path;
  let videoPath: string = files.video ?? '';
  if (files.kind === 'bundle') {
    const out: string = directory + '/bundle';
    await fileIo.mkdir(out);
    const parts = await unpackLivePhotoBundle(files.path, job.name, out);
    const root: string = out + '/' + parts.directory + '/';
    stillPath = root + parts.still;
    videoPath = root + parts.movie;
  }
  if (files.kind === 'embedded') {
    const split: SplitPaths = await splitEmbeddedPhoto(files.path, directory);
    stillPath = split.stillPath;
    videoPath = split.primaryVideoPath ?? split.videoPath;
  } else {
    const pair = decodeAppleLivePairResult(await xdremuxNative.verifyAppleLivePair(stillPath, videoPath));
    if (!pair.paired) throw new Error('照片和视频的实况标识不匹配，请重新配对');
  }
  const details: PhotoDetails = JSON.parse(await xdremuxNative.inspect(stillPath)) as PhotoDetails;
  if (!details.success) throw new Error(details.errorMessage ?? '无法读取动态照片静帧');
  const reason: string = movingStillRefusal(stillPath, details.hdrKind, details.appleGainMap);
  if (reason.length > 0) throw new Error(reason);
  const target: string = directory + '/moving.mp4';
  const probe: MovingPhotoVideoProbe = await xdremuxNative.prepareMovingPhotoVideo(videoPath, target);
  const input: MovingPhotoInput = {
    stillPath: stillPath,
    videoPath: probe.remuxed ? target : videoPath,
    hdrKind: details.hdrKind,
    appleGainMap: details.appleGainMap,
    durationMs: probe.durationMs
  };
  const refusal: string = movingPhotoRefusal(input);
  if (refusal) throw new Error(refusal);
  const warning: string = /\.jpe?g$/i.test(stillPath) ? '此 JPEG 在系统图库的 HDR 提亮尚未确认。' : '';
  return { job: job, input: input, hasAudio: probe.hasAudio, warning: warning + probe.warning };
}

function saveMessage(error: BusinessError): string {
  if (error.code === 201) return '保存授权已失效，请返回后重新保存';
  if (error.code === 401) return '图库不支持该资源，可改存为普通照片和视频';
  if (error.code === 13900025) return '设备存储空间不足';
  return error.message || '写入图库失败';
}

export async function saveMovingPhotos(context: common.UIAbilityContext, items: PreparedMovingPhoto[],
  authorization: SaveButtonOnClickResult): Promise<MovingPhotoSaveResult> {
  const result: MovingPhotoSaveResult = { saved: 0, errors: [], recordErrors: 0 };
  let helper: photoAccessHelper.PhotoAccessHelper | undefined = undefined;
  try {
    if (authorization !== SaveButtonOnClickResult.SUCCESS) {
      result.errors.push(authorization === SaveButtonOnClickResult.CANCELED_BY_USER ? '已取消保存' : '未获得临时保存授权');
      return result;
    }
    helper = photoAccessHelper.getPhotoAccessHelper(context);
    for (const item of items) {
      const input = item.input;
      const title: string = movingPhotoTitle(item.job.name.replace(/\.pvt\.zip$/i, '.heic'));
      const ext = /\.hei[cf]$/i.test(input.stillPath) ? 'heic' : 'jpg';
      try {
        const request = photoAccessHelper.MediaAssetChangeRequest.createAssetRequest(context,
          photoAccessHelper.PhotoType.IMAGE, ext,
          { title: title, subtype: photoAccessHelper.PhotoSubtype.MOVING_PHOTO });
        request.addResource(photoAccessHelper.ResourceType.IMAGE_RESOURCE, fileUri.getUriFromPath(input.stillPath));
        request.addResource(photoAccessHelper.ResourceType.VIDEO_RESOURCE, fileUri.getUriFromPath(input.videoPath));
        await helper.applyChanges(request);
      } catch (error) {
        const failure = error as BusinessError;
        result.errors.push(title + ' · ' + saveMessage(failure));
        if (failure.code === 201 || failure.code === 13900025) {
          const remaining: number = items.length - result.saved - result.errors.length;
          if (remaining > 0) result.errors.push('其余 ' + String(remaining) + ' 张尚未写入，请稍后重试');
          break;
        }
        continue;
      }
      result.saved++;
      try {
        item.job.onSaved();
      } catch (error) {
        result.recordErrors++;
      }
    }
    return result;
  } finally {
    if (helper !== undefined) {
      try {
        await helper.release();
      } catch (error) {
        console.warn('释放图库服务失败 ' + String((error as BusinessError).code));
      }
    }
  }
}
