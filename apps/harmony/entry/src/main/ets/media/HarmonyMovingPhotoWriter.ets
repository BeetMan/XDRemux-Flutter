import { common } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { fileIo, fileUri } from '@kit.CoreFileKit';
import { photoAccessHelper } from '@kit.MediaLibraryKit';
import xdremuxNative, { MovingPhotoVideoProbe, PhotoDetails } from 'libentry.so';
import { MovingPhotoInput, movingStillRefusal, movingPhotoTitle } from '../queue/HarmonyMovingPhotoModel';

export interface PreparedMovingPhoto {
  input: MovingPhotoInput;
  temporary: boolean;
  warning: string;
}

export interface MovingPhotoSaveResult {
  saved: number;
  errors: string[];
}

let serial: number = 0;

export async function prepareMovingPhoto(context: common.UIAbilityContext, stillPath: string,
  videoPath: string): Promise<PreparedMovingPhoto> {
  const details: PhotoDetails = JSON.parse(await xdremuxNative.inspect(stillPath)) as PhotoDetails;
  if (!details.success) throw new Error(details.errorMessage ?? '无法读取动态照片静帧');
  const reason: string = movingStillRefusal(stillPath, details.hdrKind, details.appleGainMap);
  if (reason.length > 0) throw new Error(reason);
  const target: string = context.cacheDir + '/moving-' + Date.now() + '-' + (++serial) + '.mp4';
  const probe: MovingPhotoVideoProbe = await xdremuxNative.prepareMovingPhotoVideo(videoPath, target);
  const input: MovingPhotoInput = {
    stillPath: stillPath,
    videoPath: probe.remuxed ? target : videoPath,
    hdrKind: details.hdrKind,
    appleGainMap: details.appleGainMap,
    durationMs: probe.durationMs
  };
  return { input, temporary: probe.remuxed, warning: probe.warning };
}

export async function discardMovingPhotos(items: PreparedMovingPhoto[]): Promise<void> {
  for (const item of items) {
    if (!item.temporary) continue;
    try {
      await fileIo.unlink(item.input.videoPath);
      item.temporary = false;
    } catch (error) {
      console.warn('清理动态照片临时视频失败 ' + String((error as BusinessError).code));
    }
  }
}

function saveMessage(error: BusinessError): string {
  if (error.code === 201) return '保存授权已失效，请重新点击保存';
  if (error.code === 401) return '图库不支持该资源，可改存为普通照片和视频';
  if (error.code === 13900025) return '设备存储空间不足';
  return error.message || '写入图库失败';
}

export async function saveMovingPhotos(context: common.UIAbilityContext, items: PreparedMovingPhoto[],
  authorization: SaveButtonOnClickResult): Promise<MovingPhotoSaveResult> {
  const result: MovingPhotoSaveResult = { saved: 0, errors: [] };
  let helper: photoAccessHelper.PhotoAccessHelper | undefined = undefined;
  try {
    if (authorization !== SaveButtonOnClickResult.SUCCESS) {
      result.errors.push(authorization === SaveButtonOnClickResult.CANCELED_BY_USER ? '已取消保存' : '未获得临时保存授权');
      return result;
    }
    helper = photoAccessHelper.getPhotoAccessHelper(context);
    for (const item of items) {
      const input = item.input;
      const title = movingPhotoTitle(input.stillPath);
      const ext = /\.hei[cf]$/i.test(input.stillPath) ? 'heic' : 'jpg';
      try {
        const request = photoAccessHelper.MediaAssetChangeRequest.createAssetRequest(context,
          photoAccessHelper.PhotoType.IMAGE, ext,
          { title: title, subtype: photoAccessHelper.PhotoSubtype.MOVING_PHOTO });
        request.addResource(photoAccessHelper.ResourceType.IMAGE_RESOURCE, fileUri.getUriFromPath(input.stillPath));
        request.addResource(photoAccessHelper.ResourceType.VIDEO_RESOURCE, fileUri.getUriFromPath(input.videoPath));
        await helper.applyChanges(request);
        result.saved++;
      } catch (error) {
        const failure = error as BusinessError;
        result.errors.push(title + '：' + saveMessage(failure));
        if (failure.code === 201 || failure.code === 13900025) break;
      }
    }
    return result;
  } finally {
    await discardMovingPhotos(items);
    if (helper !== undefined) {
      try {
        await helper.release();
      } catch (error) {
        console.warn('释放图库服务失败 ' + String((error as BusinessError).code));
      }
    }
  }
}
