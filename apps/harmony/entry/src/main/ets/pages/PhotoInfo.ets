import { fileUri } from '@kit.CoreFileKit';
import { QueueItem } from '../queue/QueueController';
import { deliveryLocation, itemStatus, photoSource, resultName, resultTitle } from '../queue/PhotoWorkflow';
import { appleMetadataRows, formatEdrScale, formatGainMapMax, formatHdrKindLabel,
  VendorPrivateBlock, VendorPrivateRow, vendorPrivateBlocks } from '../queue/VendorPrivateInfo';

@Component
export struct PhotoInfo {
  @Require item: QueueItem;
  @State private expanded: string = '';

  private groups(): Array<VendorPrivateBlock> {
    const item: QueueItem = this.item;
    const groups: Array<VendorPrivateBlock> = vendorPrivateBlocks(item.details);
    const apple: Array<VendorPrivateRow> = appleMetadataRows(item.details);
    if (apple.length > 0) groups.unshift({ brand: 'apple', title: 'Apple 元数据', rows: apple });
    const rows: Array<VendorPrivateRow> = [
      { label: '项目 ID', text: item.id },
      { label: '来源', text: item.sourceUri },
      { label: '输入路径', text: item.inputPath }
    ];
    if (item.appleLiveMoviePath) rows.push({ label: '配对视频', text: item.appleLiveMoviePath });
    if (item.result) {
      rows.push({ label: '成品路径', text: item.result.outputPath });
      rows.push({ label: '转换模式', text: item.result.modeLabel });
      rows.push({ label: '核心模式', text: item.result.conversion.mode ?? '' });
      rows.push({ label: '成品家族', text: item.result.conversion.family ?? '' });
    }
    if (item.lastAttemptModeLabel) rows.push({ label: '最近尝试', text: item.lastAttemptModeLabel });
    if (item.exportedUri) rows.push({ label: '导出路径', text: item.exportedUri });
    if (item.classification) {
      const c = item.classification;
      rows.push({ label: '分类', text: c.status ?? '' });
      rows.push({ label: '模式', text: c.modeKey ?? '' });
      rows.push({ label: '目录', text: c.folderName ?? '' });
      rows.push({ label: 'HDR', text: c.hdrKind ?? '' });
      rows.push({ label: '源家族', text: c.family ?? '' });
      if (c.hasTagFlags) {
        rows.push({ label: '标签标志', text: String(c.tagFlags) });
        rows.push({ label: '未知标志', text: String(c.unknownFlags) });
      }
    }
    groups.push({ brand: 'files', title: '文件路径与分类', rows: rows.filter((row: VendorPrivateRow): boolean => !!row.text) });
    return groups;
  }

  @Builder
  private field(label: string, value: string) {
    if (value.length > 0) {
      Row({ space: 12 }) {
        Text(label).fontSize(14).fontColor($r('sys.color.font_secondary')).width(76);
        Text(value).fontSize(14).fontColor($r('sys.color.font_primary')).layoutWeight(1)
          .copyOption(CopyOptions.LocalDevice);
      }.width('100%').alignItems(VerticalAlign.Top).padding({ top: 6, bottom: 6 });
    }
  }

  build() {
    Column({ space: 12 }) {
      Row({ space: 12 }) {
        if (this.item.inputPath) {
          Image(fileUri.getUriFromPath(this.item.inputPath)).width(64).height(64)
            .borderRadius(14).objectFit(ImageFit.Cover).autoResize(true)
            .orientation(ImageRotateOrientation.AUTO).dynamicRangeMode(DynamicRangeMode.STANDARD);
        }
        Column({ space: 5 }) {
          Text(this.item.displayName).fontSize(17).fontWeight(FontWeight.Medium).maxLines(2)
            .textOverflow({ overflow: TextOverflow.Ellipsis }).copyOption(CopyOptions.LocalDevice);
          Text(photoSource(this.item) + ' · ' + itemStatus(this.item)).fontSize(14)
            .fontColor($r('sys.color.font_secondary'));
        }.alignItems(HorizontalAlign.Start).layoutWeight(1);
      }.width('100%');
      if (this.item.details) {
        Column() {
          this.field('相机', this.item.details.model || this.item.details.make || '');
          this.field('拍摄时间', this.item.details.dateTime ?? '');
          if (this.item.details.width && this.item.details.height) {
            this.field('尺寸', String(this.item.details.width) + ' × ' + String(this.item.details.height));
          }
          this.field('曝光时间', this.item.details.exposureTime ?? '');
          this.field('光圈', this.item.details.fNumber ?? '');
          this.field('ISO', (this.item.details.iso ?? '').replace(/^ISO\s*/i, ''));
          this.field('曝光补偿', this.item.details.exposureBias ?? '');
          this.field('焦距', this.item.details.focalLength ?? '');
          this.field('等效焦距', this.item.details.focalLength35mm ?? '');
          if (this.item.sourceStyles) {
            this.field('摄影风格', '风格 ' + String(this.item.sourceStyles));
          }
          this.field('HDR', formatHdrKindLabel(this.item.details.hdrKind, this.item.details.hdrParseError));
          if (this.item.details.edrScale !== undefined) {
            this.field('EDR 增益', formatEdrScale(this.item.details.edrScale));
          }
          if (this.item.details.gainMapMax !== undefined) {
            this.field('增益上限', formatGainMapMax(this.item.details.gainMapMax));
          }
        }.width('100%').padding(14).borderRadius(18).backgroundColor($r('sys.color.background_secondary'));
      }
      if (this.item.result) {
        Column() {
          this.field(this.item.status === 'succeeded' ? '成品' : '上次成品', resultName(this.item));
          this.field('格式', resultTitle(this.item));
          this.field('导出位置', deliveryLocation(this.item.exportedUri));
        }.width('100%').padding(14).borderRadius(18).backgroundColor($r('sys.color.background_secondary'));
      }
      ForEach(this.groups(), (block: VendorPrivateBlock) => {
        Column() {
          Row() {
            Text(block.title).fontSize(16).fontWeight(FontWeight.Medium).layoutWeight(1);
            SymbolGlyph(this.expanded === block.brand ? $r('sys.symbol.chevron_up') : $r('sys.symbol.chevron_down'))
              .fontSize(14).fontColor([$r('sys.color.font_secondary')]);
          }.width('100%').height(46).onClick((): void => {
            this.expanded = this.expanded === block.brand ? '' : block.brand;
          });
          if (this.expanded === block.brand) {
            ForEach(block.rows, (row: VendorPrivateRow) => {
              this.field(row.label, row.text);
            }, (row: VendorPrivateRow): string => block.brand + row.label);
          }
        }.width('100%').padding({ left: 14, right: 14, bottom: this.expanded === block.brand ? 10 : 0 })
          .borderRadius(18).backgroundColor($r('sys.color.background_secondary'));
      }, (block: VendorPrivateBlock): string => block.brand);
    }.width('100%');
  }
}
