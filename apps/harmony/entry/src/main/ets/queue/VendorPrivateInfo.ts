/** One brand's private photo info. The panel lists blocks; it does not
 *  special-case a brand. Another brand is another block from another
 *  optional object on the inspect report. */
export interface VendorPrivateRow {
  label: string;
  text: string;
}

export interface VendorPrivateBlock {
  brand: string;
  title: string;
  rows: VendorPrivateRow[];
}

export interface OppoTailEntry {
  name?: string;
  length?: number;
}

export interface OppoPixelSize {
  x?: number;
  y?: number;
  width?: number;
  height?: number;
}

export interface OppoMargins {
  left?: number;
  top?: number;
  right?: number;
  bottom?: number;
}

export interface OppoWatermark {
  kind?: string;
  style?: string;
  width?: number;
  height?: number;
  picture?: OppoPixelSize;
  margins?: OppoMargins;
}

export interface OppoFilterInfo {
  enabled?: boolean;
  lut?: string;
  intensity?: number;
  softLight?: boolean;
  /** Gallery edits only: weak, medium or strong. */
  softLightLevel?: string;
  palette?: boolean;
  colorTemperature?: number;
  luxIndex?: number;
  captureMode?: string;
  sourceOrientation?: number;
  mirrored?: boolean;
  version?: number;
}

export interface OppoGallerySaveOption {
  qualityValue?: number;
  sizeGradeValue?: number;
  customLongSide?: number;
}

/** Gallery edit state read from the `wtmk` project on a saved JPEG. */
export interface OppoGalleryEdit {
  footerTag?: string;
  effectName?: string;
  effectVersion?: number;
  current?: OppoFilterInfo;
  strength?: number;
  paletteAlgoUsed?: boolean;
  portraitMaskUsed?: boolean;
  lutType?: number;
  hasContentEdit?: boolean;
  saveOption?: OppoGallerySaveOption;
  error?: string;
}

export interface OppoPortraitInfo {
  camera?: string;
  depthWidth?: number;
  depthHeight?: number;
  fNumber?: number;
  faceCount?: number;
  mirrored?: boolean;
}

/** The `oppo` object of `xdremux_inspect_photo_details`. */
export interface OppoPrivateTail {
  device?: string;
  entries?: OppoTailEntry[];
  watermark?: OppoWatermark;
  filter?: OppoFilterInfo;
  galleryEdit?: OppoGalleryEdit;
  portrait?: OppoPortraitInfo;
  sourceImage?: OppoPixelSize;
}

export interface XiaomiNamedValue {
  name: string;
  length?: number;
  on?: boolean;
}

export interface XiaomiWatermark {
  device?: string;
  logo?: string;
  switches?: XiaomiNamedValue[];
}

export interface XiaomiMadrid {
  width?: number;
  height?: number;
  location?: boolean;
  time?: boolean;
  dark?: boolean;
}

/** Checked Xiaomi fields. Opaque blobs stay in `entries` as a name and a length. */
/** Opaque MakerNote: the core sends only `length`; its name is the `MakerNote` entry. */
export interface XiaomiMakerNote {
  length?: number;
}

export interface XiaomiPrivateReport {
  makerNote?: XiaomiMakerNote;
  watermark?: XiaomiWatermark;
  madrid?: XiaomiMadrid;
  user?: boolean;
  entries?: XiaomiNamedValue[];
}

export interface ApplePrivateInfo {
  version?: string;
  colorTemperature?: number;
  aeStable?: boolean;
  afStable?: boolean;
  focusPosition?: number;
  afConfidence?: number;
  signalToNoiseRatio?: number;
  hdrHeadroom?: number;
  hdrGain?: number;
  photoIdentifier?: string;
  contentIdentifier?: string;
}

export interface VendorPrivateSource {
  oppo?: OppoPrivateTail;
  xiaomi?: XiaomiPrivateReport;
  apple?: ApplePrivateInfo;
  applePhotographicStyles?: boolean;
  applePortrait?: boolean;
}

function plain(value: number): string {
  if (Number.isFinite(value) && Math.round(value) === value) {
    return String(Math.trunc(value));
  }
  return trimNumber(value);
}

function trimNumber(value: number): string {
  const text = value.toFixed(2);
  const dot = text.indexOf('.');
  if (dot < 0) {
    return text;
  }
  let end = text.length;
  while (end > dot && text.charAt(end - 1) === '0') {
    end--;
  }
  if (end > dot && text.charAt(end - 1) === '.') {
    end--;
  }
  return text.substring(0, end);
}

function byteSize(bytes: number): string {
  if (bytes >= 1024 * 1024) {
    return (bytes / (1024 * 1024)).toFixed(2) + ' MB';
  }
  if (bytes >= 1024) {
    return (bytes / 1024).toFixed(1) + ' KB';
  }
  return bytes + ' B';
}

function join(parts: string[]): string {
  return parts.join('，');
}

function watermarkRows(watermark: OppoWatermark | undefined): VendorPrivateRow[] {
  if (watermark === undefined) {
    return [];
  }
  const kind = watermark.kind;
  if (kind === 'png') {
    const sized = watermark.width !== undefined && watermark.height !== undefined
      ? ' ' + plain(watermark.width) + ' × ' + plain(watermark.height)
      : '';
    return [{ label: '水印', text: 'PNG 叠加层' + sized }];
  }
  if (kind === 'frame') {
    const rows: VendorPrivateRow[] = [{ label: '水印', text: '烘焙边框' }];
    if (watermark.style !== undefined) {
      rows.push({ label: '水印样式', text: watermark.style });
    }
    const picture = watermark.picture;
    const margins = watermark.margins;
    if (picture !== undefined && margins !== undefined &&
      picture.width !== undefined && picture.height !== undefined &&
      margins.left !== undefined && margins.top !== undefined &&
      margins.right !== undefined && margins.bottom !== undefined) {
      rows.push({
        label: '边框内画面',
        text: plain(picture.width) + ' × ' + plain(picture.height) +
          '，边框 左 ' + plain(margins.left) + ' 上 ' + plain(margins.top) +
          ' 右 ' + plain(margins.right) + ' 下 ' + plain(margins.bottom)
      });
    }
    return rows;
  }
  if (kind === 'unknown') {
    return [{ label: '水印', text: '有水印条目，类型未识别' }];
  }
  return [{ label: '水印', text: '无' }];
}

/** Soft light with its Gallery level when Rust read one. */
function softLightText(filter: OppoFilterInfo): string {
  if (filter.softLightLevel === 'weak') {
    return '柔光（弱）';
  }
  if (filter.softLightLevel === 'medium') {
    return '柔光（中）';
  }
  if (filter.softLightLevel === 'strong') {
    return '柔光（强）';
  }
  return '柔光';
}

function filterRecipe(filter: OppoFilterInfo): string {
  if (filter.enabled === false) {
    // No named style. With the palette active this is OPPO's 标准 style
    // (camera filterEnable 0, Gallery "default"), which has no strength.
    if (filter.palette !== true) {
      return '未启用';
    }
    const standard: string[] = ['标准'];
    if (filter.softLight === true) {
      standard.push(softLightText(filter));
    }
    standard.push('调色盘');
    return standard.join('，');
  }
  const parts: string[] = [filter.lut !== undefined ? filter.lut : '未记录名称'];
  if (filter.intensity !== undefined) {
    parts.push('强度 ' + plain(filter.intensity));
  }
  if (filter.softLight === true) {
    parts.push(softLightText(filter));
  }
  if (filter.palette === true) {
    parts.push('调色盘');
  }
  return join(parts);
}

function filterRows(filter: OppoFilterInfo | undefined,
  galleryEdit: OppoGalleryEdit | undefined): VendorPrivateRow[] {
  let displayed = filter;
  if (galleryEdit !== undefined) {
    const current = galleryEdit.current;
    if (current === undefined) {
      const rows: VendorPrivateRow[] = [{
        label: '图库当前滤镜',
        text: galleryEdit.error === undefined ? '未记录当前参数' : '工程数据不可读，当前滤镜未知'
      }];
      if (filter !== undefined) {
        rows.push({ label: '拍摄基线', text: filterRecipe(filter) });
      }
      return rows;
    }
    displayed = current;
  }
  if (displayed === undefined) {
    return [];
  }
  const rows: VendorPrivateRow[] = [];
  rows.push({ label: '滤镜', text: filterRecipe(displayed) });
  if (galleryEdit !== undefined && galleryEdit.current !== undefined && filter !== undefined) {
    rows.push({ label: '拍摄基线', text: filterRecipe(filter) });
  }
  const scene: string[] = [];
  if (displayed.colorTemperature !== undefined) {
    scene.push('色温 ' + trimNumber(displayed.colorTemperature));
  }
  if (displayed.luxIndex !== undefined) {
    scene.push('照度指数 ' + trimNumber(displayed.luxIndex));
  }
  if (scene.length > 0) {
    rows.push({ label: '拍摄时的光线', text: join(scene) });
  }
  if (displayed.captureMode !== undefined) {
    rows.push({ label: '相机记录的模式', text: displayed.captureMode });
  }
  if (displayed.sourceOrientation !== undefined) {
    const parts: string[] = [plain(displayed.sourceOrientation) + '°'];
    if (displayed.mirrored === true) {
      parts.push('成片左右镜像');
    }
    rows.push({ label: '原图方向', text: join(parts) });
  }
  if (displayed.version !== undefined) {
    rows.push({ label: '滤镜数据版本', text: displayed.version.toFixed(1) });
  }
  return rows;
}

function portraitRow(portrait: OppoPortraitInfo | undefined): VendorPrivateRow | undefined {
  if (portrait === undefined || portrait.camera === undefined) {
    return undefined;
  }
  const front = portrait.camera === 'front';
  const parts: string[] = [front ? '前置' : '后摄'];
  if (portrait.depthWidth !== undefined && portrait.depthHeight !== undefined) {
    parts[0] = parts[0] + ' ' + plain(portrait.depthWidth) + ' × ' + plain(portrait.depthHeight);
  }
  if (portrait.fNumber !== undefined) {
    parts.push('虚化光圈 f/' + trimNumber(portrait.fNumber));
  }
  if (portrait.faceCount !== undefined && portrait.faceCount > 0) {
    parts.push(plain(portrait.faceCount) + ' 张人脸');
  }
  if (portrait.mirrored === true) {
    parts.push('成片左右镜像');
  }
  return { label: '人像景深', text: join(parts) };
}

function oppoBlock(oppo: OppoPrivateTail): VendorPrivateBlock | undefined {
  const rows: VendorPrivateRow[] = [];
  if (oppo.device !== undefined) {
    rows.push({ label: '水印机型', text: oppo.device });
  }
  const marks = watermarkRows(oppo.watermark);
  for (let i = 0; i < marks.length; i++) {
    rows.push(marks[i]);
  }
  const filters = filterRows(oppo.filter, oppo.galleryEdit);
  for (let i = 0; i < filters.length; i++) {
    rows.push(filters[i]);
  }
  const portrait = portraitRow(oppo.portrait);
  if (portrait !== undefined) {
    rows.push(portrait);
  }
  const source = oppo.sourceImage;
  if (source !== undefined && source.width !== undefined && source.height !== undefined) {
    rows.push({ label: '未处理原图', text: plain(source.width) + ' × ' + plain(source.height) });
  }
  const entries = oppo.entries;
  if (entries !== undefined && entries.length > 0) {
    let total = 0;
    const lines: string[] = [];
    for (let i = 0; i < entries.length; i++) {
      const entry = entries[i];
      const name = entry.name !== undefined ? entry.name : '';
      const length = entry.length !== undefined ? entry.length : 0;
      total += length;
      lines.push(name + ' (' + byteSize(length) + ')');
    }
    rows.push({ label: '尾部条目', text: entries.length + ' 项，共 ' + byteSize(total) });
    rows.push({ label: '条目清单', text: lines.join('\n') });
  }
  if (rows.length === 0) {
    return undefined;
  }
  return { brand: 'oppo', title: 'OPPO 私有数据', rows: rows };
}

function onOff(on: boolean): string {
  return on ? '开' : '关';
}

function xiaomiBlock(report: XiaomiPrivateReport): VendorPrivateBlock | undefined {
  const rows: VendorPrivateRow[] = [];
  const watermark = report.watermark;
  if (watermark !== undefined) {
    const device: string | undefined = watermark.device;
    if (device !== undefined && device.length > 0) {
      rows.push({ label: '水印机型', text: device });
    }
    const logo: string | undefined = watermark.logo;
    if (logo !== undefined && logo.length > 0) {
      rows.push({ label: '水印标志', text: logo });
    }
  }
  const switches: XiaomiNamedValue[] | undefined = watermark === undefined ? undefined : watermark.switches;
  if (switches !== undefined && switches.length > 0) {
    const parts: string[] = [];
    for (let i = 0; i < switches.length; i++) {
      const item: XiaomiNamedValue | undefined = switches[i];
      if (item !== undefined && item.on !== undefined) {
        parts.push(item.name + ' ' + onOff(item.on));
      }
    }
    if (parts.length > 0) {
      rows.push({ label: '水印开关', text: parts.join('\n') });
    }
  }
  const madrid = report.madrid;
  if (madrid !== undefined && madrid.width !== undefined && madrid.height !== undefined) {
    rows.push({ label: 'madrid_image', text: String(madrid.width) + ' × ' + String(madrid.height) });
    const flags: string[] = [];
    if (madrid.location !== undefined) {
      flags.push('location_enabled ' + onOff(madrid.location));
    }
    if (madrid.time !== undefined) {
      flags.push('time_enabled ' + onOff(madrid.time));
    }
    if (madrid.dark !== undefined) {
      flags.push('dark ' + onOff(madrid.dark));
    }
    if (flags.length > 0) {
      rows.push({ label: 'madrid 开关', text: flags.join('\n') });
    }
  }
  if (report.user === true) {
    rows.push({ label: 'User', text: '有' });
  }
  const entries = report.entries;
  if (entries !== undefined) {
    for (let i = 0; i < entries.length; i++) {
      const entry: XiaomiNamedValue | undefined = entries[i];
      if (entry !== undefined) {
        rows.push({ label: entry.name, text: byteSize(entry.length ?? 0) });
      }
    }
  }
  if (rows.length === 0) {
    return undefined;
  }
  return { brand: 'xiaomi', title: '小米私有数据', rows: rows };
}

/** Private-data sections in display order, one per recognized brand. */
export function vendorPrivateBlocks(details: VendorPrivateSource | undefined): VendorPrivateBlock[] {
  const blocks: VendorPrivateBlock[] = [];
  if (details === undefined) {
    return blocks;
  }
  if (details.oppo !== undefined) {
    const block = oppoBlock(details.oppo);
    if (block !== undefined) {
      blocks.push(block);
    }
  }
  if (details.xiaomi !== undefined) {
    const block = xiaomiBlock(details.xiaomi);
    if (block !== undefined) {
      blocks.push(block);
    }
  }
  return blocks;
}

export function appleMetadataRows(details: VendorPrivateSource | undefined): VendorPrivateRow[] {
  const rows: VendorPrivateRow[] = [];
  if (details === undefined) {
    return rows;
  }
  if (details.applePhotographicStyles === true) {
    rows.push({ label: '摄影风格数据', text: '已检测到' });
  }
  if (details.applePortrait === true) {
    rows.push({ label: '人像数据', text: '已检测到' });
  }
  const apple = details.apple;
  if (apple === undefined) {
    return rows;
  }
  if (apple.version !== undefined && apple.version.length > 0) {
    rows.push({ label: 'MakerNote 版本', text: apple.version });
  }
  if (apple.colorTemperature !== undefined && Number.isFinite(apple.colorTemperature)) {
    rows.push({ label: '色温', text: plain(apple.colorTemperature) + ' K' });
  }
  if (apple.aeStable !== undefined) {
    rows.push({ label: '自动曝光稳定', text: apple.aeStable ? '是' : '否' });
  }
  if (apple.afStable !== undefined) {
    rows.push({ label: '自动对焦稳定', text: apple.afStable ? '是' : '否' });
  }
  if (apple.focusPosition !== undefined && Number.isFinite(apple.focusPosition)) {
    rows.push({ label: '对焦位置', text: plain(apple.focusPosition) });
  }
  if (apple.afConfidence !== undefined && Number.isFinite(apple.afConfidence)) {
    rows.push({ label: '对焦置信度', text: plain(apple.afConfidence) });
  }
  if (apple.signalToNoiseRatio !== undefined && Number.isFinite(apple.signalToNoiseRatio)) {
    rows.push({ label: '信噪比', text: trimNumber(apple.signalToNoiseRatio) });
  }
  if (apple.hdrHeadroom !== undefined && Number.isFinite(apple.hdrHeadroom)) {
    rows.push({ label: 'HDRHeadroom (33)', text: apple.hdrHeadroom.toFixed(3) });
  }
  if (apple.hdrGain !== undefined && Number.isFinite(apple.hdrGain)) {
    rows.push({ label: 'HDRGain (48)', text: apple.hdrGain.toFixed(3) });
  }
  if (apple.photoIdentifier !== undefined && apple.photoIdentifier.length > 0) {
    rows.push({ label: '照片标识', text: apple.photoIdentifier });
  }
  if (apple.contentIdentifier !== undefined && apple.contentIdentifier.length > 0) {
    rows.push({ label: '内容标识', text: apple.contentIdentifier });
  }
  return rows;
}

export function formatHdrKindLabel(hdrKind?: string, hdrParseError?: string): string {
  if (hdrParseError !== undefined && hdrParseError.length > 0 && (hdrKind === undefined || hdrKind.length === 0)) {
    return 'HDR 解析失败';
  }
  if (hdrKind === undefined || hdrKind.length === 0) {
    return '无 (SDR)';
  }
  switch (hdrKind) {
    case 'iso': return 'ISO HDR (ISO 21496-1)';
    case 'apple': return 'Apple HDR Gain Map';
    case 'uhdr-jpeg': return 'Ultra HDR JPEG';
    case 'lhdr': return 'ProXDR (LHDR)';
    case 'uhdr': return 'ProXDR (UHDR)';
    default: return '未知 HDR 格式';
  }
}

export function formatEdrScale(edrScale?: number): string {
  if (edrScale === undefined || !Number.isFinite(edrScale)) {
    return '-';
  }
  return edrScale.toFixed(2) + '×';
}

export function formatGainMapMax(gainMapMax?: number): string {
  if (gainMapMax === undefined || !Number.isFinite(gainMapMax)) {
    return '-';
  }
  const prefix: string = gainMapMax >= 0 ? '+' : '';
  return prefix + gainMapMax.toFixed(2) + ' EV';
}
