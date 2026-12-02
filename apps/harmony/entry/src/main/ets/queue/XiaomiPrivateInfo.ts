import { XiaomiNamedValue, XiaomiPrivateReport } from './NativeTypes';

export interface XiaomiDetailRow {
  label: string;
  text: string;
}

function onOff(on: boolean): string {
  return on ? '开' : '关';
}

function byteSize(bytes: number): string {
  if (bytes >= 1024 * 1024) {
    return (bytes / (1024 * 1024)).toFixed(2) + ' MB';
  }
  if (bytes >= 1024) {
    return (bytes / 1024).toFixed(1) + ' KB';
  }
  return String(bytes) + ' B';
}

/// Lines for the collapsed Xiaomi panel. Empty when the report has nothing.
export function xiaomiDetailRows(report: XiaomiPrivateReport | undefined): XiaomiDetailRow[] {
  const rows: XiaomiDetailRow[] = [];
  if (report === undefined) {
    return rows;
  }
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
  return rows;
}
