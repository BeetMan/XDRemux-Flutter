import { common } from '@kit.AbilityKit';
import { fileIo, fileUri } from '@kit.CoreFileKit';
import { MovingPhotoJob, PreparedMovingPhoto, prepareMovingPhoto, saveMovingPhotos } from './HarmonyMovingPhotoWriter';

let sequence: number = 0;

@Component
export struct MovingPhotoSheet {
  jobs: Array<MovingPhotoJob> = [];
  onWriting: (value: boolean) => void = () => {};
  onClose: () => void = () => {};
  @State private prepared: Array<PreparedMovingPhoto> = [];
  @State private failures: Array<string> = [];
  @State private count: number = 0;
  @State private loading: boolean = true;
  @State private saving: boolean = false;
  @State private finished: boolean = false;
  @State private outcome: string = '';
  @State private playing: string = '';
  private root: string = '';
  private closed: boolean = false;

  aboutToAppear(): void {
    this.root = this.context().cacheDir + '/moving-' + String(Date.now()) + '-' + String(++sequence);
    void this.prepare();
  }

  aboutToDisappear(): void {
    this.closed = true;
    this.playing = '';
    if (!this.loading && !this.saving) void this.cleanup();
  }

  private context(): common.UIAbilityContext {
    return this.getUIContext().getHostContext() as common.UIAbilityContext;
  }

  private async cleanup(): Promise<void> {
    if (!this.root) return;
    try {
      if (await fileIo.access(this.root)) await fileIo.rmdir(this.root);
    } catch (error) {
      console.warn('动态照片临时文件清理失败 ' + (error as Error).message);
    }
  }

  private async prepare(): Promise<void> {
    for (const job of this.jobs) {
      if (this.closed) break;
      this.count++;
      try {
        const item: PreparedMovingPhoto = await prepareMovingPhoto(job, this.root + '/' + String(this.count));
        this.prepared = [...this.prepared, item];
      } catch (error) {
        this.failures = [...this.failures, job.name + ' · ' + ((error as Error).message || '无法准备视频')];
      }
    }
    this.loading = false;
    if (this.closed) await this.cleanup();
  }

  private async write(authorization: SaveButtonOnClickResult): Promise<void> {
    if (this.saving || this.finished || this.loading || this.closed) return;
    if (authorization !== SaveButtonOnClickResult.SUCCESS) {
      this.outcome = authorization === SaveButtonOnClickResult.CANCELED_BY_USER ? '已取消保存' : '未获得保存授权，请重新点击';
      return;
    }
    this.playing = '';
    this.saving = true;
    this.onWriting(true);
    try {
      const result = await saveMovingPhotos(this.context(), this.prepared, authorization);
      this.outcome = result.saved > 0 ? '已存入系统图库 · ' + String(result.saved) + ' 张动态照片' :
        '本次未写入系统图库';
      if (result.recordErrors > 0) {
        this.outcome += '。其中 ' + String(result.recordErrors) + ' 张已保存，应用内记录更新失败';
      }
      this.failures = [...this.failures, ...result.errors];
    } catch (error) {
      this.outcome = '保存失败 · ' + (error as Error).message;
    } finally {
      this.saving = false;
      this.finished = true;
      this.onWriting(false);
      await this.cleanup();
    }
  }

  @Builder
  private preview(item: PreparedMovingPhoto) {
    Column({ space: 8 }) {
      if (this.jobs.length === 1) {
        Stack() {
          Image(fileUri.getUriFromPath(item.input.stillPath))
            .width('100%').height('100%').objectFit(ImageFit.Contain).orientation(ImageRotateOrientation.AUTO)
            .dynamicRangeMode(DynamicRangeMode.HIGH).autoResize(true);
          if (this.playing === item.job.id) {
            Video({ src: fileUri.getUriFromPath(item.input.videoPath) })
              .width('100%').height('100%').objectFit(ImageFit.Contain).controls(false).autoPlay(true).muted(false)
              .onFinish((): void => { this.playing = ''; })
              .onError((): void => {
                this.playing = '';
                this.outcome = '无法播放预览，请检查视频';
              });
          }
          Button(this.playing ? '停止' : '播放预览').fontColor(Color.White).backgroundColor('#A6000000')
            .fontSize(13).height(40).position({ bottom: 10, right: 10 })
            .onClick((): void => { this.playing = this.playing ? '' : item.job.id; });
        }.height(220).width('100%').backgroundColor($r('sys.color.background_secondary')).borderRadius(18).clip(true);
      }
      Row({ space: 10 }) {
        if (this.jobs.length > 1) {
          Image(fileUri.getUriFromPath(item.input.stillPath)).width(54).height(54)
            .borderRadius(10).orientation(ImageRotateOrientation.AUTO).autoResize(true).objectFit(ImageFit.Cover);
        }
        Column({ space: 4 }) {
          Text(item.job.origin + ' · ' + item.job.name).fontSize(16).fontWeight(FontWeight.Medium)
            .textOverflow({ overflow: TextOverflow.Ellipsis }).ellipsisMode(EllipsisMode.CENTER).maxLines(1);
          Text('MP4 · ' + (item.input.durationMs / 1000).toFixed(2) + ' 秒 · ' +
            (item.hasAudio ? '含音轨' : '无音轨')).fontSize(14).fontColor($r('sys.color.font_secondary'));
          if (item.warning) {
            Text(item.warning).fontSize(13).fontColor($r('sys.color.ohos_id_color_warning'));
          }
        }.alignItems(HorizontalAlign.Start).layoutWeight(1);
      }.width('100%');
    }.width('100%').alignItems(HorizontalAlign.Start).padding({ bottom: 8 });
  }

  build() {
    Column({ space: 12 }) {
      Text('存入系统图库').fontSize(21).fontWeight(FontWeight.Bold)
        .width('100%').padding({ right: 42, top: 15, bottom: 6 });
      if (this.loading) {
        LoadingProgress().height(36).width(36);
        Text('正在准备动态照片 ' + String(this.count) + ' / ' + String(this.jobs.length)).fontSize(15);
      }
      Scroll() {
        Column({ space: 10 }) {
          if (!this.finished && !this.saving && !this.loading) {
            ForEach(this.prepared, (item: PreparedMovingPhoto) => {
              this.preview(item);
            }, (item: PreparedMovingPhoto): string => item.job.id);
          }
          if (this.outcome) {
            Text(this.outcome).fontSize(16).fontWeight(FontWeight.Medium);
          }
          if (this.failures.length > 0) {
            Text('未保存').fontSize(15).fontWeight(FontWeight.Medium);
            ForEach(this.failures, (reason: string) => {
              Text(reason).fontSize(14).fontColor($r('sys.color.ohos_id_color_alert'));
            }, (reason: string, index: number): string => String(index) + reason);
            Text('可返回保留配对文件，或从收件箱选择分开保存照片和视频。')
              .fontSize(14).fontColor($r('sys.color.font_secondary'));
          }
        }.width('100%').alignItems(HorizontalAlign.Start);
      }.width('100%').layoutWeight(1).align(Alignment.Top);
      if (this.saving) {
        Text('正在写入图库…').fontSize(16);
      } else if (this.loading || this.finished || !this.prepared.length) {
        Button(this.loading ? '取消' : '完成').width('100%').height(48).onClick(this.onClose);
      } else {
        Text('将新增 ' + String(this.prepared.length) + ' 张动态照片，每组照片和视频在系统图库显示为一项。')
          .fontSize(14).fontColor($r('sys.color.font_secondary')).width('100%');
        SaveButton({ icon: SaveIconStyle.FULL_FILLED, text: SaveDescription.SAVE_TO_GALLERY, buttonType: ButtonType.Capsule })
          .width('100%').height(48).fontSize(16)
          .onClick((_event: ClickEvent, result: SaveButtonOnClickResult): void => { void this.write(result); });
      }
    }.width('100%').height('100%').padding({ left: 18, right: 18, bottom: 18, top: 6 });
  }
}
