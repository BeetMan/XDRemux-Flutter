import { common } from '@kit.AbilityKit';
import { hdrCapability } from '@kit.ArkGraphics2D';
import { display } from '@kit.ArkUI';
import { image } from '@kit.ImageKit';
import { MethodCall, MethodCallHandler, MethodResult } from '@ohos/flutter_ohos';

export const PHOTO_LAYERS = 'xdremux.preview.layers';

function supportsHdr(): boolean {
  try {
    const formats = display.getDefaultDisplaySync().hdrFormats;
    return formats.includes(hdrCapability.HDRFormat.IMAGE_HDR_ISO_DUAL) ||
      formats.includes(hdrCapability.HDRFormat.IMAGE_HDR_ISO_SINGLE) ||
      formats.includes(hdrCapability.HDRFormat.IMAGE_HDR_VIVID_DUAL) ||
      formats.includes(hdrCapability.HDRFormat.IMAGE_HDR_VIVID_SINGLE);
  } catch (error) {
    return false;
  }
}

class PhotoFrame {
  sdr: image.PixelMap;
  hdr?: image.PixelMap;
  comparing: boolean = false;
  composing?: Promise<boolean>;

  constructor(sdr: image.PixelMap, hdr?: image.PixelMap) {
    this.sdr = sdr;
    this.hdr = hdr;
  }

  async release(): Promise<void> {
    if (this.composing) await this.composing;
    await this.sdr.release();
    await this.hdr?.release();
  }
}

export class PhotoLayer {
  surface: number;
  frame: PhotoFrame;
  pixels: image.PixelMap;
  high: boolean = false;
  x: number = 0;
  y: number = 0;
  w: number = 0;
  h: number = 0;

  constructor(surface: number, frame: PhotoFrame) {
    this.surface = surface;
    this.frame = frame;
    this.pixels = frame.sdr;
    this.refresh();
  }

  refresh(): void {
    const hdr = this.frame.hdr;
    this.high = !this.frame.comparing && hdr !== undefined;
    this.pixels = this.high && hdr ? hdr : this.frame.sdr;
  }
}

async function decode(source: image.ImageSource, size: image.Size, orientation: string,
  range: image.DecodingDynamicRange): Promise<image.PixelMap> {
  let angle = 0;
  switch (orientation) {
    case 'Right-top':
    case 'Left-top':
      angle = 90;
      break;
    case 'Bottom-right':
    case 'Bottom-left':
      angle = 180;
      break;
    case 'Left-bottom':
    case 'Right-bottom':
      angle = 270;
      break;
  }
  const flip = ['Top-right', 'Bottom-left', 'Left-top', 'Right-bottom'].includes(orientation);
  const map = await source.createPixelMapUsingAllocator({
    desiredSize: angle % 180 === 0 ? size : { width: size.height, height: size.width },
    desiredDynamicRange: range, rotate: angle, editable: flip
  }, image.AllocatorType.DMA);
  try {
    if (flip) await map.flip(true, false);
    return map;
  } catch (error) {
    await map.release();
    throw new Error('Mirror photo: ' + JSON.stringify(error));
  }
}

// The shared preview bridge carries linear display ratios and decoding
// exponents. ImageKit takes ISO 21496-1 log2 gains and headroom, plus encoding gamma.
function gainMetadata(call: MethodCall): image.HdrGainmapMetadata {
  const min = call.argument('ratioMin') as Float32Array;
  const max = call.argument('ratioMax') as Float32Array;
  const gamma = call.argument('gamma') as Float32Array;
  const base = call.argument('epsilonSdr') as Float32Array;
  const alternate = call.argument('epsilonHdr') as Float32Array;
  const channels: image.GainmapChannel[] = [];
  for (let i = 0; i < 3; i++) {
    channels.push({
      gainmapMin: Math.log2(min[i]), gainmapMax: Math.log2(max[i]), gamma: 1 / gamma[i],
      baseOffset: base[i], alternateOffset: alternate[i]
    });
  }
  return {
    writerVersion: 0, miniVersion: 0, gainmapChannelCount: 3, useBaseColorFlag: true,
    baseHeadroom: Math.log2(call.argument('displaySdr') as number),
    alternateHeadroom: Math.log2(call.argument('displayHdr') as number),
    channels: channels
  };
}

async function compose(frame: PhotoFrame, call: MethodCall): Promise<boolean> {
  // ImageKit's auxiliary-picture constructor has no alternate-primaries
  // argument. Leave those files to the original colour-managed container.
  if ((call.argument('alternatePrimaries') as number) !== 0) return false;
  const picture = image.createPicture(frame.sdr);
  let gain: image.AuxiliaryPicture | undefined;
  let composed: image.PixelMap | undefined;
  try {
    const size: image.Size = { width: call.argument('width') as number, height: call.argument('height') as number };
    const data = call.argument('bgra') as Uint8Array;
    gain = image.createAuxiliaryPicture(data.buffer, size, image.AuxiliaryPictureType.GAINMAP);
    picture.setAuxiliaryPicture(image.AuxiliaryPictureType.GAINMAP, gain);
    const pixels = picture.getGainmapPixelmap();
    if (!pixels) return false;
    await pixels.setMetadata(image.HdrMetadataKey.HDR_METADATA_TYPE, image.HdrMetadataType.GAINMAP);
    await pixels.setMetadata(image.HdrMetadataKey.HDR_GAINMAP_METADATA, gainMetadata(call));
    composed = await picture.getHdrComposedPixelmap();
    if (!(await composed.getImageInfo()).isHdr) return false;
    frame.hdr = composed;
    composed = undefined;
    return true;
  } catch (error) {
    console.warn('Photo HDR composition failed: ' + JSON.stringify(error));
    return false;
  } finally {
    await composed?.release();
    gain?.release();
    picture.release();
  }
}

export class PhotoPreview implements MethodCallHandler {
  private context: common.UIAbilityContext;
  private nextId: number = 1;
  private frames: Map<number, PhotoFrame> = new Map();
  private layers: Map<number, PhotoLayer> = new Map();

  constructor(context: common.UIAbilityContext) {
    this.context = context;
  }

  async onMethodCall(call: MethodCall, result: MethodResult): Promise<void> {
    try {
      switch (call.method) {
        case 'prepare':
          result.success(await this.prepare(call.argument('path') as string, call.argument('maxPixelSize') as number));
          return;
        case 'place':
          this.place(call);
          break;
        case 'hide':
          if (this.layers.delete(call.args as number)) this.publish();
          break;
        case 'compare': {
          const frame = this.frames.get(call.argument('id') as number);
          if (frame) {
            frame.comparing = call.argument('sdr') as boolean;
            this.refresh(frame);
          }
          break;
        }
        case 'attachGainMap': {
          const frame = this.frames.get(call.argument('id') as number);
          if (!frame) {
            result.success(false);
            return;
          }
          frame.composing = compose(frame, call);
          const attached = await frame.composing;
          if (attached) this.refresh(frame);
          result.success(attached);
          return;
        }
        case 'release':
          this.release(call.args as number);
          break;
        default:
          result.notImplemented();
          return;
      }
      result.success(null);
    } catch (error) {
      result.error('photo-preview', JSON.stringify(error), null);
    }
  }

  private async prepare(path: string, limit: number): Promise<Map<string, Object>> {
    const source = image.createImageSource('file://' + path);
    let main: image.PixelMap | undefined;
    let base: image.PixelMap | undefined;
    try {
      const info = await source.getImageInfo();
      const ratio = Math.min(1, limit / Math.max(info.size.width, info.size.height));
      const size: image.Size = {
        width: Math.max(1, Math.round(info.size.width * ratio)),
        height: Math.max(1, Math.round(info.size.height * ratio))
      };
      const orientation = await source.getImageProperty(image.PropertyKey.ORIENTATION)
        .catch((_error: Object): string => 'Top-left');
      const screen = supportsHdr();
      main = await decode(source, size, orientation, screen ? image.DecodingDynamicRange.AUTO :
        image.DecodingDynamicRange.SDR);
      const actual = await main.getImageInfo();
      if (screen && actual.isHdr) {
        base = await decode(source, size, orientation, image.DecodingDynamicRange.SDR);
      }
      const id = this.nextId++;
      this.frames.set(id, base ? new PhotoFrame(base, main) : new PhotoFrame(main));
      main = undefined;
      base = undefined;
      const result = new Map<string, Object>();
      result.set('id', id);
      result.set('width', actual.size.width);
      result.set('height', actual.size.height);
      result.set('displayHdr', screen);
      result.set('hasGainMap', screen ? actual.isHdr : info.isHdr);
      return result;
    } finally {
      await main?.release();
      await base?.release();
      await source.release();
    }
  }

  private publish(): void {
    this.context.eventHub.emit(PHOTO_LAYERS, Array.from(this.layers.values()));
  }

  private place(call: MethodCall): void {
    const frame = this.frames.get(call.argument('id') as number);
    if (!frame) return;
    const surface = call.argument('surface') as number;
    let layer = this.layers.get(surface);

    if (!layer || layer.frame !== frame) {
      layer = new PhotoLayer(surface, frame);
      this.layers.set(surface, layer);
    }
    layer.x = call.argument('x') as number;
    layer.y = call.argument('y') as number;
    layer.w = call.argument('width') as number;
    layer.h = call.argument('height') as number;
    this.publish();
  }

  private refresh(frame: PhotoFrame): void {
    this.layers.forEach((layer: PhotoLayer) => {
      if (layer.frame === frame) layer.refresh();
    });
    this.publish();
  }

  private release(id: number): void {
    const frame = this.frames.get(id);
    if (!frame) return;
    this.frames.delete(id);
    const count = this.layers.size;
    this.layers.forEach((layer: PhotoLayer, surface: number) => {
      if (layer.frame === frame) this.layers.delete(surface);
    });
    if (count !== this.layers.size) this.publish();
    void frame.release();
  }

  dispose(): void {
    this.frames.forEach((_frame: PhotoFrame, id: number) => this.release(id));
  }
}
