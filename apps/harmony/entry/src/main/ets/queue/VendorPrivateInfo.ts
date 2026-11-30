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
  palette?: boolean;
  colorTemperature?: number;
  luxIndex?: number;
  captureMode?: string;
  sourceOrientation?: number;
  mirrored?: boolean;
  version?: number;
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
  portrait?: OppoPortraitInfo;
  sourceImage?: OppoPixelSize;
}

export interface VendorPrivateSource {
  oppo?: OppoPrivateTail;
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

function filterRows(filter: OppoFilterInfo | undefined): VendorPrivateRow[] {
  if (filter === undefined) {
    return [];
  }
  const rows: VendorPrivateRow[] = [];
  if (filter.enabled === false) {
    rows.push({ label: '滤镜', text: '未启用' });
  } else {
    const parts: string[] = [filter.lut !== undefined ? filter.lut : '未记录名称'];
    if (filter.intensity !== undefined) {
      parts.push('强度 ' + plain(filter.intensity));
    }
    if (filter.softLight === true) {
      parts.push('柔光');
    }
    if (filter.palette === true) {
      parts.push('调色盘');
    }
    rows.push({ label: '滤镜', text: join(parts) });
  }
  const scene: string[] = [];
  if (filter.colorTemperature !== undefined) {
    scene.push('色温 ' + trimNumber(filter.colorTemperature));
  }
  if (filter.luxIndex !== undefined) {
    scene.push('照度指数 ' + trimNumber(filter.luxIndex));
  }
  if (scene.length > 0) {
    rows.push({ label: '拍摄时的光线', text: join(scene) });
  }
  if (filter.captureMode !== undefined) {
    rows.push({ label: '相机记录的模式', text: filter.captureMode });
  }
  if (filter.sourceOrientation !== undefined) {
    const parts: string[] = [plain(filter.sourceOrientation) + '°'];
    if (filter.mirrored === true) {
      parts.push('成片左右镜像');
    }
    rows.push({ label: '原图方向', text: join(parts) });
  }
  if (filter.version !== undefined) {
    rows.push({ label: '滤镜数据版本', text: filter.version.toFixed(1) });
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
  const filters = filterRows(oppo.filter);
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

/** Private-tail sections in display order. */
export function vendorPrivateBlocks(details: VendorPrivateSource | undefined): VendorPrivateBlock[] {
  if (details === undefined || details.oppo === undefined) {
    return [];
  }
  const block = oppoBlock(details.oppo);
  if (block === undefined) {
    return [];
  }
  return [block];
}
