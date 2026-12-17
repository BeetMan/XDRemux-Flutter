import assert from 'node:assert/strict';
import {
  appleMetadataRows,
  formatEdrScale,
  formatGainMapMax,
  formatHdrKindLabel,
  vendorPrivateBlocks
} from '../entry/src/main/ets/queue/VendorPrivateInfo.ts';

const oppo = {
  device: 'OPPO Find X8 Ultra',
  entries: [
    { name: 'src.image', length: 2223272 },
    { name: 'filter.info', length: 140 },
    { name: 'private.emptyspace', length: 4 }
  ],
  filter: {
    colorTemperature: 6119, enabled: true, intensity: 100, lut: 'fuji_cc.bin',
    luxIndex: 289.6, mirrored: true, softLight: true, sourceOrientation: 270, version: 4
  },
  portrait: { camera: 'front', depthHeight: 616, depthWidth: 820, fNumber: 4.5, faceCount: 1, mirrored: true },
  sourceImage: { height: 2464, width: 3280 },
  watermark: {
    kind: 'frame',
    margins: { bottom: 1082, left: 136, right: 136, top: 1082 },
    picture: { height: 6560, width: 4928, x: 136, y: 1082 },
    style: 'hassel_style_master_mode_1'
  }
};

const blocks = vendorPrivateBlocks({ oppo });
assert.equal(blocks.length, 1);
assert.equal(blocks[0].brand, 'oppo');
assert.equal(blocks[0].title, 'OPPO 私有数据');
const rows = Object.fromEntries(blocks[0].rows.map((row) => [row.label, row.text]));
assert.equal(rows['水印机型'], 'OPPO Find X8 Ultra');
assert.equal(rows['水印'], '烘焙边框');
assert.equal(rows['水印样式'], 'hassel_style_master_mode_1');
assert.equal(rows['边框内画面'], '4928 × 6560，边框 左 136 上 1082 右 136 下 1082');
assert.equal(rows['滤镜'], 'fuji_cc.bin，强度 100，柔光');
assert.equal(rows['拍摄时的光线'], '色温 6119，照度指数 289.6');
assert.equal(rows['原图方向'], '270°，成片左右镜像');
assert.equal(rows['滤镜数据版本'], '4.0');
assert.equal(rows['人像景深'], '前置 820 × 616，虚化光圈 f/4.5，1 张人脸，成片左右镜像');
assert.equal(rows['未处理原图'], '3280 × 2464');
assert.equal(rows['尾部条目'], '3 项，共 2.12 MB');
assert.equal(rows['条目清单'], 'src.image (2.12 MB)\nfilter.info (140 B)\nprivate.emptyspace (4 B)');
assert.deepEqual(vendorPrivateBlocks(undefined), []);
assert.deepEqual(vendorPrivateBlocks({}), []);

// Gallery wtmk JPEG: the capture baseline stays visible, but the saved edit
// is the current filter shown to the user.
const gallery = vendorPrivateBlocks({
  oppo: {
    filter: {
      enabled: true, intensity: 52, lut: 'qing_tou.bin', palette: true,
      saturation: 2, softLight: false, tone: 100, version: 5.1
    },
    galleryEdit: {
      footerTag: 'wtmk', effectName: 'FilterEffect', effectVersion: 0.1,
      strength: 0.97, paletteAlgoUsed: true, portraitMaskUsed: false, lutType: 1,
      saveOption: { qualityValue: 97, sizeGradeValue: 100, customLongSide: 0 },
      current: {
        enabled: true, intensity: 97, lut: 'qing_tou.bin', palette: true,
        saturation: 2, softLight: false, tone: 100, version: 5.1
      }
    }
  }
});
const galleryRows = Object.fromEntries(gallery[0].rows.map((row) => [row.label, row.text]));
assert.equal(galleryRows['滤镜'], 'qing_tou.bin，强度 97，调色盘');
assert.equal(galleryRows['拍摄基线'], 'qing_tou.bin，强度 52，调色盘');
assert.equal(galleryRows['滤镜数据版本'], '5.1');

const malformedGallery = vendorPrivateBlocks({
  oppo: {
    filter: { enabled: true, intensity: 52, lut: 'qing_tou.bin', palette: true },
    galleryEdit: { footerTag: 'wtmk', error: 'edit.project.config is not valid JSON' }
  }
});
const badRows = Object.fromEntries(malformedGallery[0].rows.map((row) => [row.label, row.text]));
assert.equal(badRows['滤镜'], undefined);
assert.equal(badRows['图库当前滤镜'], '工程数据不可读，当前滤镜未知');
assert.equal(badRows['拍摄基线'], 'qing_tou.bin，强度 52，调色盘');

// A saved project without a style command: current has no style or strength,
// and the baseline must not fill them in.
const unnamedGallery = vendorPrivateBlocks({
  oppo: {
    filter: { enabled: true, intensity: 52, lut: 'qing_tou.bin', palette: true },
    galleryEdit: { footerTag: 'wtmk', current: { palette: true, version: 5.1 } }
  }
});
const unnamedRows = Object.fromEntries(unnamedGallery[0].rows.map((row) => [row.label, row.text]));
assert.equal(unnamedRows['滤镜'], '未记录名称，调色盘');
assert.equal(unnamedRows['拍摄基线'], 'qing_tou.bin，强度 52，调色盘');

// 标准 style: camera filterEnable 0 with the palette on, and Gallery's
// "default" command (reported as enabled: false). Neither is "off".
const cameraStandard = vendorPrivateBlocks({
  oppo: { filter: { enabled: false, intensity: 100, palette: true, tone: 100 } }
});
assert.equal(cameraStandard[0].rows.find((row) => row.label === '滤镜').text, '标准，调色盘');
const galleryStandard = vendorPrivateBlocks({
  oppo: {
    filter: { enabled: true, intensity: 52, lut: 'qing_tou.bin', palette: true },
    galleryEdit: { footerTag: 'wtmk', current: { enabled: false, palette: true, softLight: true, softLightLevel: 'medium', tone: 100 } }
  }
});
assert.equal(galleryStandard[0].rows.find((row) => row.label === '滤镜').text, '标准，柔光（中），调色盘');

const none = vendorPrivateBlocks({ oppo: { watermark: { kind: 'none' } } });
assert.equal(none[0].rows.find((row) => row.label === '水印').text, '无');

// MIX Flip 2: Xiaomi is one more block, not its own panel.
const xiaomi = vendorPrivateBlocks({
  xiaomi: {
    makerNote: { length: 88 },
    user: true,
    madrid: { width: 3072, height: 4096, location: false, time: true, dark: false },
    watermark: { device: 'Xiaomi MIX Flip 2', switches: [{ name: 'device', on: true }, { name: 'time', on: false }] },
    entries: [{ name: 'MakerNote', length: 88 }]
  }
});
assert.deepEqual(xiaomi.map((block) => block.brand), ['xiaomi']);
assert.equal(xiaomi[0].title, '小米私有数据');
assert.deepEqual(xiaomi[0].rows.map((row) => row.label),
  ['水印机型', '水印开关', 'madrid_image', 'madrid 开关', 'User', 'MakerNote']);
const xrows = Object.fromEntries(xiaomi[0].rows.map((row) => [row.label, row.text]));
assert.equal(xrows['水印开关'], 'device 开\ntime 关');
assert.equal(xrows['madrid 开关'], 'location_enabled 关\ntime_enabled 开\ndark 关');
assert.equal(xrows['MakerNote'], '88 B');
assert.deepEqual(vendorPrivateBlocks({ xiaomi: {} }), []);

// Apple MakerNote + Styles/Portrait metadata + HDR labels
const appleRows = appleMetadataRows({
  applePhotographicStyles: true,
  applePortrait: true,
  apple: {
    version: '15',
    colorTemperature: 5200,
    aeStable: true,
    afStable: false,
    focusPosition: 142,
    afConfidence: 98,
    signalToNoiseRatio: 23.45,
    hdrHeadroom: 2.3456,
    hdrGain: 0.1234,
    photoIdentifier: 'photo-uuid-1',
    contentIdentifier: 'pair-uuid-1'
  }
});
assert.deepEqual(
  appleRows.map((row) => [row.label, row.text]),
  [
    ['摄影风格数据', '已检测到'],
    ['人像数据', '已检测到'],
    ['MakerNote 版本', '15'],
    ['色温', '5200 K'],
    ['自动曝光稳定', '是'],
    ['自动对焦稳定', '否'],
    ['对焦位置', '142'],
    ['对焦置信度', '98'],
    ['信噪比', '23.45'],
    ['HDRHeadroom (33)', '2.346'],
    ['HDRGain (48)', '0.123'],
    ['照片标识', 'photo-uuid-1'],
    ['内容标识', 'pair-uuid-1']
  ]
);
assert.equal(formatHdrKindLabel(undefined, 'truncated'), 'HDR 解析失败');
assert.equal(formatHdrKindLabel(undefined, undefined), '无 (SDR)');
assert.equal(formatHdrKindLabel('iso'), 'ISO HDR (ISO 21496-1)');
assert.equal(formatHdrKindLabel('apple'), 'Apple HDR Gain Map');
assert.equal(formatHdrKindLabel('uhdr-jpeg'), 'Ultra HDR JPEG');
assert.equal(formatHdrKindLabel('lhdr'), 'ProXDR (LHDR)');
assert.equal(formatHdrKindLabel('uhdr'), 'ProXDR (UHDR)');
assert.equal(formatHdrKindLabel('custom'), '未知 HDR 格式');
assert.equal(formatEdrScale(2.5), '2.50×');
assert.equal(formatEdrScale(undefined), '-');
assert.equal(formatGainMapMax(1.25), '+1.25 EV');
assert.equal(formatGainMapMax(-0.5), '-0.50 EV');
