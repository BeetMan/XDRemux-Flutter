export interface MovingPhotoInput {
  stillPath: string;
  videoPath: string;
  hdrKind?: string | null;
  appleGainMap?: boolean;
  durationMs: number;
}

export interface MovingPhotoFallback {
  input: MovingPhotoInput;
  reason: string;
}

export interface MovingPhotoBatch {
  photos: MovingPhotoInput[];
  moving: MovingPhotoInput[];
  fallback: MovingPhotoFallback[];
}

export function movingPhotoTitle(path: string): string {
  const name = path.slice(path.lastIndexOf('/') + 1).replace(/\.[^.]+$/, '');
  return name.replace(/[\\:*?"<>|\x00-\x1f]/g, '_').trim() || 'XDRemux';
}

export function movingStillRefusal(stillPath: string, hdrKind?: string | null, appleGainMap?: boolean): string {
  if (!/\.(heic|heif|jpe?g)$/i.test(stillPath)) {
    return '请选择 HEIC 或 JPEG 静帧';
  }
  if (/\.hei[cf]$/i.test(stillPath) && !appleGainMap &&
    (hdrKind === 'iso' || hdrKind === 'tmap')) {
    return '系统图库可能无法显示此 ISO HDR HEIC，请改用通用 HDR JPEG 或保留原 Apple HEIC';
  }
  return '';
}

export function movingPhotoRefusal(input: MovingPhotoInput): string {
  const reason = movingStillRefusal(input.stillPath, input.hdrKind, input.appleGainMap);
  if (reason) return reason;
  if (!input.videoPath || !Number.isFinite(input.durationMs) || input.durationMs <= 0) {
    return '无法读取配对视频，请改存为照片和视频';
  }
  if (input.durationMs > 10000) {
    return '超过鸿蒙动态照片 10 秒上限，可改存为普通照片和视频';
  }
  return '';
}

export function splitMovingPhotoBatch(inputs: MovingPhotoInput[]): MovingPhotoBatch {
  const batch: MovingPhotoBatch = { photos: [], moving: [], fallback: [] };
  for (const input of inputs) {
    if (!input.videoPath) {
      batch.photos.push(input);
      continue;
    }
    const reason = movingPhotoRefusal(input);
    if (reason) {
      batch.fallback.push({ input, reason });
    } else {
      batch.moving.push(input);
    }
  }
  return batch;
}
