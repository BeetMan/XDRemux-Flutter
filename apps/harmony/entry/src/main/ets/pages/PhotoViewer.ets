import { fileIo, fileUri } from '@kit.CoreFileKit';
import { image } from '@kit.ImageKit';
import { decodeGalleryPixelMap, GalleryDecodedImage } from '../gallery/GalleryThumbnailStore';
import { galleryLongEdgeDecodeSize, GallerySize } from '../gallery/GalleryThumbnailModel';
import { QueueItem } from '../queue/QueueController';
import { splitEmbeddedPhoto, SplitPaths } from '../media/HarmonyMovingPhotoWriter';
import { previewEmbedded, previewPath } from '../queue/PhotoWorkflow';
import { AfterFrames, PhotoDataSource } from './PhotoViews';

let previewSerial: number = 0;

export function previewBadge(item: QueueItem, original: boolean): string {
  if (previewPath(item, original) === item.inputPath) return '原片';
  return item.status === 'succeeded' ? '成品' : '上次成品';
}

@Component
export struct PhotoPreview {
  @Prop @Watch('resetPreview') path: string = '';
  @Prop @Watch('resetPreview') active: boolean = true;
  @Prop @Watch('resetPreview') movie: string = '';
  @Prop embedded: boolean = false;
  @Prop label: string = '原片';
  @Prop chrome: boolean = true;
  @Prop topInset: number = 0;
  @Prop bottomInset: number = 0;
  full: boolean = false;
  onTap: () => void = () => {};
  onDrag: (up: boolean) => void = () => {};
  onZoom: (zoomed: boolean) => void = (_zoomed: boolean) => {};
  @State private playing: boolean = false;
  @State private preparing: boolean = false;
  @State private embeddedMovie: string = '';
  private previewDirectory: string = '';
  @State private displayFailed: boolean = false;
  @State private sdr: image.PixelMap | undefined = undefined;
  @State private comparing: boolean = false;
  @State private zoomScale: number = 1;
  @State private dx: number = 0;
  @State private dy: number = 0;
  private panX: number = 0;
  private panY: number = 0;
  private initialScale: number = 1;
  private frameWidth: number = 0;
  private frameHeight: number = 0;
  private aspect: number = 1;
  private serial: number = 0;
  private timer: number = -1;
  private holding: boolean = false;
  private decoding: boolean = false;

  aboutToAppear(): void {
    this.resetPreview();
  }

  aboutToDisappear(): void {
    this.clearFrame();
  }

  private clearFrame(): void {
    this.serial++;
    clearTimeout(this.timer);
    this.playing = false;
    this.preparing = false;
    this.embeddedMovie = '';
    if (this.previewDirectory) {
      void this.discardPreview(this.previewDirectory);
      this.previewDirectory = '';
    }
    this.holding = false;
    this.comparing = false;
    this.decoding = false;
    const old: image.PixelMap | undefined = this.sdr;
    this.sdr = undefined;
    if (old !== undefined) setTimeout((): void => { void old.release(); }, 180);
  }

  private async discardPreview(directory: string): Promise<void> {
    try {
      await fileIo.rmdir(directory);
    } catch (error) {
      console.warn('清理实况预览失败 ' + (error as Error).message);
    }
  }

  private async togglePlayback(): Promise<void> {
    if (!this.active || this.preparing) return;
    if (this.playing || this.movie || this.embeddedMovie) {
      this.playing = !this.playing;
      return;
    }
    const context = this.getUIContext().getHostContext();
    if (!this.embedded || !context) return;
    const generation: number = this.serial;
    const path: string = this.path;
    const directory: string = context.cacheDir + '/preview-' + String(Date.now()) + '-' + String(++previewSerial);
    this.preparing = true;
    try {
      await fileIo.mkdir(directory, true);
      const split: SplitPaths = await splitEmbeddedPhoto(path, directory);
      if (generation !== this.serial) {
        await this.discardPreview(directory);
        return;
      }
      this.previewDirectory = directory;
      this.embeddedMovie = split.primaryVideoPath ?? split.videoPath;
      this.playing = true;
    } catch (_error) {
      await this.discardPreview(directory);
      if (generation === this.serial) {
        this.getUIContext().getPromptAction().showToast({ message: '无法读取这张照片的内嵌视频' });
      }
    } finally {
      if (generation === this.serial) this.preparing = false;
    }
  }

  private resetPreview(): void {
    this.clearFrame();
    this.displayFailed = false;
    this.zoomScale = 1;
    this.dx = 0;
    this.dy = 0;
    if (this.active && this.full && this.path.length > 0) {
      this.timer = setTimeout((): void => { void this.prepareSdr(); }, 550);
    }
  }

  private async prepareSdr(): Promise<void> {
    if (!this.active || !this.path || this.sdr || this.decoding || this.playing) return;
    this.decoding = true;
    const generation: number = this.serial;
    const edge: number = Math.ceil(this.getUIContext().vp2px(Math.max(1, this.frameWidth, this.frameHeight)));
    try {
      const decoded: GalleryDecodedImage = await decodeGalleryPixelMap(this.path,
        (w: number, h: number): GallerySize => galleryLongEdgeDecodeSize(w, h, edge));
      if (this.serial !== generation) {
        void decoded.pixelMap.release();
        return;
      }
      this.sdr = decoded.pixelMap;
      const ui = this.getUIContext();
      ui.postFrameCallback(new AfterFrames(ui, 2, (): void => {
        if (this.serial === generation && this.holding) this.comparing = true;
      }));
    } catch (_error) {
      if (this.holding && this.serial === generation) {
        this.getUIContext().getPromptAction().showToast({ message: '暂时无法显示 SDR 对比' });
      }
    } finally {
      if (this.serial === generation) this.decoding = false;
    }
  }

  private hold(pressed: boolean): void {
    this.holding = pressed && this.active && !this.playing;
    this.comparing = this.holding && this.sdr !== undefined;
    if (this.holding && !this.sdr) void this.prepareSdr();
  }

  private pan(x: number, y: number): void {
    const limitX: number = Math.max(0, (Math.min(this.frameWidth, this.frameHeight * this.aspect) * this.zoomScale - this.frameWidth) / 2);
    const limitY: number = Math.max(0, (Math.min(this.frameHeight, this.frameWidth / this.aspect) * this.zoomScale - this.frameHeight) / 2);
    this.dx = Math.max(-limitX, Math.min(limitX, x));
    this.dy = Math.max(-limitY, Math.min(limitY, y));
  }

  private zoom(next: number, x: number, y: number): void {
    if (!this.full || !this.active || this.playing) return;
    const clamped: number = Math.max(1, Math.min(6, next));
    const factor: number = clamped / this.zoomScale;
    const changed: boolean = (clamped > 1) !== (this.zoomScale > 1);
    this.zoomScale = clamped;
    this.pan((this.dx - x) * factor + x, (this.dy - y) * factor + y);
    if (changed) this.onZoom(this.zoomScale > 1);
  }

  @Builder
  private photo() {
    Stack() {
      if (this.path.length === 0 || this.displayFailed) {
        Text(this.path.length === 0 ? '等待原片' : '无法预览此文件')
          .fontColor(this.full ? Color.White : $r('sys.color.font_secondary')).fontSize(14);
      } else {
        Image(fileUri.getUriFromPath(this.path))
          .width('100%').height('100%').autoResize(true).objectFit(ImageFit.Contain)
          .orientation(ImageRotateOrientation.AUTO).draggable(false).dynamicRangeMode(DynamicRangeMode.HIGH)
          .visibility(this.comparing ? Visibility.Hidden : Visibility.Visible)
          .onComplete((event): void => {
            if (event && event.width > 0 && event.height > 0) this.aspect = event.width / event.height;
          })
          .onError((): void => { this.displayFailed = true; });
        if (this.sdr !== undefined) {
          Image(this.sdr).width('100%').height('100%').objectFit(ImageFit.Contain)
            .syncLoad(true).draggable(false).dynamicRangeMode(DynamicRangeMode.STANDARD)
            .opacity(this.comparing ? 1 : 0).hitTestBehavior(HitTestMode.None);
        }
      }
    }
    .width('100%').height('100%')
    .scale({ x: this.zoomScale, y: this.zoomScale }).translate({ x: this.dx, y: this.dy });
  }

  build() {
    Stack() {
      Stack() {
        this.photo();
        if (this.active && this.playing && (this.movie || this.embeddedMovie)) {
          Video({ src: fileUri.getUriFromPath(this.movie || this.embeddedMovie) })
            .width('100%').height('100%').objectFit(ImageFit.Contain).controls(false).autoPlay(true).muted(false)
            .onFinish((): void => { this.playing = false; })
            .onError((): void => {
              this.playing = false;
              this.getUIContext().getPromptAction().showToast({ message: '无法播放这段实况视频，原文件仍保留' });
            });
        }
      }
      .width('100%').height('100%').clip(true)
      .gesture(
        GestureGroup(GestureMode.Parallel,
          PanGesture({ fingers: 1, distance: this.zoomScale > 1 ? 3 : 48,
            direction: this.full ? (this.zoomScale > 1 ? PanDirection.All : PanDirection.Vertical) : PanDirection.None })
            .onActionStart((): void => {
              this.panX = this.dx;
              this.panY = this.dy;
            })
            .onActionUpdate((event: GestureEvent): void => {
              if (this.zoomScale > 1) this.pan(this.panX + event.offsetX, this.panY + event.offsetY);
            })
            .onActionEnd((event: GestureEvent): void => {
              if (this.full && this.zoomScale === 1 && Math.abs(event.offsetY) > 55) {
                this.playing = false;
                this.onDrag(event.offsetY < 0);
              }
            }),
          PinchGesture({ fingers: 2, distance: 2 }).onActionStart((): void => {
            this.initialScale = this.zoomScale;
          }).onActionUpdate((e: GestureEvent): void => {
            this.zoom(this.initialScale * e.scale, e.pinchCenterX - this.frameWidth / 2, e.pinchCenterY - this.frameHeight / 2);
          }),
          GestureGroup(GestureMode.Exclusive,
            LongPressGesture({ duration: 250, allowableMovement: 30 })
              .onAction((): void => this.hold(true))
              .onActionEnd((): void => this.hold(false))
              .onActionCancel((): void => this.hold(false)),
            TapGesture({ count: 2 }).onAction((event: GestureEvent): void => {
              if (!this.full) {
                this.onTap();
                return;
              }
              this.getUIContext().animateTo({ duration: 230, curve: Curve.EaseOut }, (): void => {
                this.zoom(this.zoomScale > 1 ? 1 : 2.5, event.fingerList[0].localX - this.frameWidth / 2,
                  event.fingerList[0].localY - this.frameHeight / 2);
              });
            }),
            TapGesture().onAction((): void => {
              if (this.playing) this.playing = false;
              else this.onTap();
            })
          )
        )
      );
      if ((this.chrome || this.comparing) && !this.playing) {
        Text(this.comparing ? 'SDR' : this.label)
          .fontSize(12).fontColor(Color.White).padding({ left: 10, right: 10, top: 5, bottom: 5 })
          .backgroundColor('#90000000').borderRadius(16).position({ left: 10, top: this.full ? this.topInset + 60 : 10 })
          .hitTestBehavior(HitTestMode.None);
      }
      if (this.chrome && (this.movie.length > 0 || this.embedded) && this.zoomScale === 1 && !this.comparing) {
        Button(this.playing ? '停止' : this.preparing ? '读取中…' : '▷  实况').fontColor(Color.White).fontSize(14)
          .backgroundColor('#A6000000').height(40).position({ right: 10, bottom: this.full ? this.bottomInset + 100 : 10 })
          .enabled(!this.preparing).onClick((): void => { void this.togglePlayback(); });
      }
    }
    .width('100%').height('100%').clip(true)
    .onAreaChange((_old: Area, area: Area): void => {
      this.frameWidth = Number(area.width);
      this.frameHeight = Number(area.height);
      this.pan(this.dx, this.dy);
    });
  }
}

@Component
export struct PhotoViewer {
  items: Array<QueueItem> = [];
  initialId: string = '';
  originalAtStart: boolean = false;
  onSelection: (id: string, original: boolean) => void = () => {};
  onClose: () => void = () => {};
  onInfo: () => void = () => {};
  @Prop @Watch('resetZoom') foreground: boolean = true;
  @Prop topInset: number = 0;
  @Prop bottomInset: number = 0;
  @State private index: number = 0;
  @State private chrome: boolean = true;
  @State private zoomed: boolean = false;
  @State private original: boolean = false;
  private readonly source: PhotoDataSource<QueueItem> = new PhotoDataSource<QueueItem>();
  private readonly strip: Scroller = new Scroller();
  private readonly pager: SwiperController = new SwiperController();

  aboutToAppear(): void {
    this.source.replaceAll(this.items);
    this.index = Math.max(0, this.items.findIndex((item: QueueItem): boolean => item.id === this.initialId));
    this.original = this.originalAtStart;
  }

  private resetZoom(): void {
    this.zoomed = false;
  }

  private select(index: number): void {
    this.zoomed = false;
    this.index = index;
    this.original = false;
    this.onSelection(this.items[index].id, false);
    this.strip.scrollToIndex(index, true, ScrollAlign.CENTER);
  }

  @Builder
  private header() {
    Row({ space: 6 }) {
      Button({ type: ButtonType.Circle }) {
        SymbolGlyph($r('sys.symbol.chevron_left')).fontSize(20).fontColor([Color.White]);
      }.width(42).height(42).backgroundColor('#33000000').accessibilityText('返回')
      .onClick(this.onClose);
      Text(this.items[this.index].displayName).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
        .ellipsisMode(EllipsisMode.CENTER).fontSize(16).fontColor(Color.White).layoutWeight(1)
        .textAlign(TextAlign.Center);
      Button({ type: ButtonType.Circle }) {
        SymbolGlyph($r('sys.symbol.info_circle')).fontSize(20).fontColor([Color.White]);
      }.width(42).height(42).backgroundColor('#33000000').accessibilityText('照片信息')
      .onClick(this.onInfo);
    }
    .width('100%').padding({ left: 10, right: 10, top: this.topInset + 6, bottom: 10 })
    .linearGradient({ direction: GradientDirection.Bottom, colors: [['#A0000000', 0], ['#00000000', 1]] })
    .position({ left: 0, top: 0 });
  }

  @Builder
  private filmstrip() {
    Column({ space: 4 }) {
      if (previewPath(this.items[this.index]) !== this.items[this.index].inputPath) {
        Button(this.original ? '查看成品' : '查看原片').fontColor(Color.White)
          .backgroundColor('#99000000').fontSize(13).height(36)
          .onClick((): void => {
            this.original = !this.original;
            this.zoomed = false;
            this.onSelection(this.items[this.index].id, this.original);
          });
      }
      List({ space: 6, scroller: this.strip, initialIndex: this.index }) {
        LazyForEach(this.source, (item: QueueItem, index: number) => {
          ListItem() {
            Image(item.inputPath ? fileUri.getUriFromPath(item.inputPath) : $r('sys.symbol.picture'))
              .width(index === this.index ? 50 : 40).height(54).borderRadius(8)
              .orientation(ImageRotateOrientation.AUTO).objectFit(ImageFit.Cover).autoResize(true)
              .dynamicRangeMode(DynamicRangeMode.STANDARD)
              .border({ width: index === this.index ? 2 : 0, color: Color.White })
              .opacity(index === this.index ? 1 : 0.65);
          }.onClick((): void => {
            this.pager.changeIndex(index, false);
          });
        }, (item: QueueItem): string => item.id);
      }
      .height(62).width('100%').listDirection(Axis.Horizontal).scrollBar(BarState.Off);
    }.padding({ left: 12, right: 12, bottom: this.bottomInset + 10 }).width('100%').position({ bottom: 0, left: 0 })
      .linearGradient({ direction: GradientDirection.Bottom, colors: [['#00000000', 0], ['#CC000000', 1]] });
  }

  build() {
    Stack() {
      Swiper(this.pager) {
        LazyForEach(this.source, (item: QueueItem, index: number) => {
          PhotoPreview({
            full: true, topInset: this.topInset, bottomInset: this.bottomInset,
            active: this.index === index && this.foreground,
            chrome: this.chrome,
            path: previewPath(item, this.index === index && this.original),
            label: previewBadge(item, this.index === index && this.original),
            embedded: previewEmbedded(item, this.index === index && this.original),
            movie: previewPath(item, this.index === index && this.original) === item.inputPath ?
              item.appleLiveMoviePath ?? '' : '',
            onTap: (): void => { this.chrome = !this.chrome; },
            onDrag: (up: boolean): void => {
              if (up) this.onInfo();
              else this.onClose();
            },
            onZoom: (zoomed: boolean): void => { this.zoomed = zoomed; }
          });
        }, (item: QueueItem): string => item.id);
      }
      .width('100%').height('100%').index(this.index).loop(false).indicator(false).cachedCount(1)
      .disableSwipe(this.zoomed).onChange((index: number): void => this.select(index));
      if (this.chrome) {
        this.header();
        this.filmstrip();
      }
    }
    .width('100%').height('100%').backgroundColor(Color.Black).expandSafeArea([SafeAreaType.SYSTEM], []);
  }
}
