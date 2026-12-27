import {
  AppleLivePhotoDefaultPolicy, AppleLivePhotoMode, DEFAULT_SETTINGS, MAX_JPEG_QUALITY, MIN_JPEG_QUALITY,
  NativeSettings, OPPO_COMPAT_OPTIONS, OPPO_CAMERA_TAIL_OPTIONS, SettingsOption, SettingsOutputTarget,
  applyOutputTarget, cloneSettings, effectiveAppleLivePhotoMode, normalizeSettings, outputTargetOf, usesJpegQuality
} from '../settings/SettingsModel';
import xdremuxNative from 'libentry.so';
import { NativeAdmissionOptions, NativeOutputPlan } from '../queue/NativeTypes';
import { decodeOutputPlan, outputOptionRefusal } from '../queue/PlanAdmission';
import { PhotoPlanInput } from '../queue/QueueController';
import { hasLivePair, itemSettings, liveTitle, photoOutput, photoSettings, resultName, supportsAppleData,
  supportsPortrait, targetTitle } from '../queue/PhotoWorkflow';

interface OutputChoice {
  title: string;
  detail: string;
  checked: boolean;
  action: () => void;
}

@Component
export struct PhotoOptions {
  defaults: NativeSettings = cloneSettings(DEFAULT_SETTINGS);
  item?: PhotoPlanInput;
  liveFirst: boolean = false;
  onApply: (settings: NativeSettings, live: AppleLivePhotoMode | undefined, follow: boolean) => Promise<void> =
    async () => {};
  @State private draft: NativeSettings = cloneSettings(DEFAULT_SETTINGS);
  @State private follow: boolean = true;
  @State private policy: AppleLivePhotoDefaultPolicy = 'auto';
  @State private saving: boolean = false;
  @State private message: string = '';
  @State private admission: NativeOutputPlan | undefined = undefined;
  @State private checking: boolean = false;

  aboutToAppear(): void {
    this.draft = this.item === undefined ? cloneSettings(this.defaults) : itemSettings(this.item, this.defaults);
    this.follow = this.item?.modeOverride === undefined;
    this.policy = this.item === undefined ? this.defaults.appleLivePhotoDefaultPolicy :
      this.item.appleLivePhotoMode ?? 'auto';
    if (this.item?.inputPath) void this.readChoices(this.item.inputPath);
  }

  private async readChoices(path: string): Promise<void> {
    this.checking = true;
    try {
      this.admission = decodeOutputPlan(await xdremuxNative.planOutput(path, '{"includeAdmissionOptions":true}'));
    } catch (_error) {
      this.message = '无法预读可用格式，转换前将按所选设置检查';
    } finally {
      this.checking = false;
    }
  }

  private refusal(): string {
    if (this.item === undefined) return '';
    const output = photoOutput(this.item, this.draft, this.override());
    return outputOptionRefusal(this.admission, output.settings, output.liveMode);
  }

  private styleChoices(): Array<number> {
    const choices: NativeAdmissionOptions | undefined = this.admission?.admissionOptions;
    const levels: Array<number> = [0];
    if (!choices?.styles2 || this.item?.details?.huaweiHdr) levels.push(2);
    if (!choices?.styles3 || this.item?.details?.huaweiHdr) levels.push(3);
    return levels;
  }

  private styleTitle(level: number): string {
    return level === 0 ? '关闭' : '风格 ' + String(level);
  }

  private showAppleTarget(): boolean {
    if (!this.item) return true;
    if (!this.admission?.admissionOptions?.apple || this.item.details?.huaweiHdr) return true;
    return (supportsAppleData(this.item) && this.styleChoices().length > 1) ||
      (supportsPortrait(this.item) && !this.admission.admissionOptions.portrait);
  }

  private isPair(): boolean {
    return this.item !== undefined && hasLivePair(this.item);
  }

  private override(): AppleLivePhotoMode | undefined {
    return this.policy === 'auto' ? undefined : this.policy;
  }

  private update(settings: NativeSettings): void {
    this.follow = false;
    this.draft = normalizeSettings(settings);
    this.message = '';
  }

  private reset(): void {
    this.follow = true;
    this.policy = 'auto';
    this.draft = this.item === undefined ? cloneSettings(DEFAULT_SETTINGS) : photoSettings(this.item, this.defaults);
    if (this.item === undefined) this.policy = this.draft.appleLivePhotoDefaultPolicy;
    this.message = '';
  }

  private choosePolicy(mode: AppleLivePhotoDefaultPolicy): void {
    if (mode === 'auto' && this.item !== undefined) {
      this.reset();
      return;
    }
    this.policy = mode;
    if (this.item === undefined) {
      const next: NativeSettings = cloneSettings(this.draft);
      next.appleLivePhotoDefaultPolicy = mode;
      this.update(next);
    }
  }

  private automaticTitle(): string {
    if (this.item !== undefined) return liveTitle(effectiveAppleLivePhotoMode(this.defaults));
    const automatic: NativeSettings = cloneSettings(this.draft);
    automatic.appleLivePhotoDefaultPolicy = 'auto';
    return liveTitle(effectiveAppleLivePhotoMode(automatic));
  }

  private selectedPolicy(): AppleLivePhotoDefaultPolicy {
    if (this.item && !this.follow && this.policy === 'auto') return effectiveAppleLivePhotoMode(this.draft);
    return this.policy;
  }

  private showsStaticTargets(): boolean {
    return !this.isPair() || effectiveAppleLivePhotoMode(this.draft, this.override()) === 'stillOnly';
  }

  private showsQuality(): boolean {
    if (this.item === undefined) return usesJpegQuality(this.draft);
    return photoOutput(this.item, this.draft, this.override()).settings.outputContainer === 'jpeg';
  }

  private async apply(): Promise<void> {
    if (this.saving || this.checking || this.refusal()) return;
    this.saving = true;
    this.message = '';
    try {
      await this.onApply(this.draft, this.item === undefined ? undefined : this.override(), this.follow);
    } catch (error) {
      this.message = (error as Error).message || '保存失败，请重试';
    } finally {
      this.saving = false;
    }
  }

  @Builder
  private choice(params: OutputChoice) {
    Row({ space: 10 }) {
      Column({ space: 3 }) {
        Text(params.title).fontSize(16).fontWeight(FontWeight.Medium)
          .fontColor(params.checked ? $r('sys.color.font_emphasize') : $r('sys.color.font_primary'));
        Text(params.detail).fontSize(13).fontColor($r('sys.color.font_secondary'));
      }
      .alignItems(HorizontalAlign.Start).layoutWeight(1);
      if (params.checked) {
        SymbolGlyph($r('sys.symbol.checkmark')).fontSize(17).fontColor([$r('sys.color.font_emphasize')]);
      }
    }
    .padding({ left: 12, right: 12, top: 10, bottom: 10 }).constraintSize({ minHeight: 60 })
    .width('100%').borderRadius(14)
    .backgroundColor(params.checked ? '#192F7CF6' : Color.Transparent)
    .accessibilityGroup(true).accessibilitySelected(params.checked).onClick(params.action);
  }

  @Builder
  private liveOptions() {
    this.choice({
      title: this.item === undefined ? '跟随照片格式' : '跟随默认',
      detail: this.automaticTitle(),
      checked: this.selectedPolicy() === 'auto',
      action: (): void => this.choosePolicy('auto')
    });
    this.choice({
      title: 'Apple 实况',
      detail: '压缩包内含照片和配对视频',
      checked: this.selectedPolicy() === 'appleLivePhoto',
      action: (): void => this.choosePolicy('appleLivePhoto')
    });
    this.choice({
      title: 'Google 动态 HEIC',
      detail: '将视频封装进一个 HEIC 文件',
      checked: this.selectedPolicy() === 'googleHeic',
      action: (): void => this.choosePolicy('googleHeic')
    });
    if (!this.admission?.admissionOptions?.jpeg) {
      this.choice({
        title: 'Google 动态 JPEG',
        detail: '将视频封装进一个 HDR JPEG 文件',
        checked: this.selectedPolicy() === 'googleJpeg',
        action: (): void => this.choosePolicy('googleJpeg')
      });
    }
    this.choice({
      title: '仅静帧',
      detail: '只输出照片，本次不带视频',
      checked: this.selectedPolicy() === 'stillOnly',
      action: (): void => this.choosePolicy('stillOnly')
    });
  }

  @Builder
  private target(target: SettingsOutputTarget, help: string) {
    this.choice({
      title: targetTitle(target),
      detail: help,
      checked: outputTargetOf(this.draft) === target,
      action: (): void => this.update(applyOutputTarget(this.draft, target))
    });
  }

  @Builder
  private extraOptions(title: string, options: Array<SettingsOption>, tail: boolean) {
    Column({ space: 6 }) {
      Text(title).fontSize(14).fontColor($r('sys.color.font_secondary'));
      Select(options.map((option: SettingsOption): SelectOption => ({ value: option.label })))
        .selected(options.findIndex((option: SettingsOption): boolean => option.value === (tail ? this.draft.oppoCameraTail : this.draft.oppoCompat)))
        .value(options.find((option: SettingsOption): boolean => option.value === (tail ? this.draft.oppoCameraTail : this.draft.oppoCompat))?.label ?? '')
        .onSelect((index: number): void => {
          const next: NativeSettings = cloneSettings(this.draft);
          if (tail) next.oppoCameraTail = options[index].value;
          else next.oppoCompat = options[index].value;
          this.update(next);
        });
      Text(options.find((option: SettingsOption): boolean => option.value === (tail ? this.draft.oppoCameraTail : this.draft.oppoCompat))?.help ?? '')
        .fontSize(12).fontColor($r('sys.color.font_secondary'));
    }.width('100%').alignItems(HorizontalAlign.Start).padding(12);
  }

  @Builder
  private appleOptions() {
    if (this.item === undefined || (supportsAppleData(this.item) &&
      (this.styleChoices().length > 1 || this.draft.applePhotographicStyles))) {
      Row({ space: 8 }) {
        Text('摄影风格').fontSize(15).layoutWeight(1);
        Select(this.styleChoices().map((level: number): SelectOption => ({ value: this.styleTitle(level) })))
          .selected(this.styleChoices().indexOf(this.draft.applePhotographicStyles3 ? 3 : this.draft.applePhotographicStyles ? 2 : 0))
          .value(this.styleTitle(this.draft.applePhotographicStyles3 ? 3 : this.draft.applePhotographicStyles ? 2 : 0))
          .onSelect((index: number): void => {
            const level: number = this.styleChoices()[index];
            const next: NativeSettings = applyOutputTarget(this.draft, 'appleHeic');
            next.applePhotographicStyles = level > 0;
            next.applePhotographicStyles3 = level === 3;
            this.update(next);
          });
      }.width('100%').padding(12);
    }
    if (this.item === undefined || (supportsPortrait(this.item) && !this.item.details?.huaweiPortraitReady &&
      (!this.admission?.admissionOptions?.portrait || this.draft.applePortrait))) {
      Row() {
        Text('Apple 人像').fontSize(15).layoutWeight(1);
        Toggle({ type: ToggleType.Switch, isOn: this.draft.applePortrait })
          .onChange((enabled: boolean): void => {
            const next: NativeSettings = applyOutputTarget(this.draft, 'appleHeic');
            next.applePortrait = enabled;
            this.update(next);
          });
      }.width('100%').padding(12);
    }
  }

  @Builder
  private outputControls() {
    if (this.showsStaticTargets()) {
      if (this.item?.details?.huaweiPortraitReady) {
        this.choice({
          title: 'Apple 人像',
          detail: '保留华为人像的景深信息',
          checked: true,
          action: (): void => {}
        });
      } else {
        if (!this.admission?.admissionOptions?.oppo) {
          this.target('oppoHeic', '适合 OPPO 等支持 HEIC HDR 的设备');
        }
        if (this.showAppleTarget()) {
          this.target('appleHeic', this.admission?.admissionOptions?.apple ?
            '可选择适用的摄影风格或人像数据' : '适合在 Apple 设备上查看和编辑');
        }
        if (!this.admission?.admissionOptions?.jpeg) {
          this.target('hdrJpeg', '带 HDR 增益图，普通屏幕显示 SDR 主图');
        }
      }
    }
    if (this.showsQuality() && !this.admission?.admissionOptions?.jpeg) {
      Row() {
        Text('JPEG 主图质量').fontSize(15).layoutWeight(1);
        Text(String(this.draft.jpegQuality) + '%').fontSize(16).fontWeight(FontWeight.Medium);
      }.width('100%').padding({ left: 12, right: 12, top: 14 });
      Slider({ value: this.draft.jpegQuality, min: MIN_JPEG_QUALITY, max: MAX_JPEG_QUALITY, step: 1 })
        .width('100%').onChange((quality: number): void => {
          const next: NativeSettings = cloneSettings(this.draft);
          next.jpegQuality = Math.round(quality);
          this.update(next);
        });
    }
    if ((this.showsStaticTargets() && outputTargetOf(this.draft) === 'appleHeic') ||
      (this.isPair() && effectiveAppleLivePhotoMode(this.draft, this.override()) === 'appleLivePhoto')) {
      this.appleOptions();
    } else if (this.showsStaticTargets() && outputTargetOf(this.draft) === 'oppoHeic' &&
      (!this.admission?.admissionOptions?.oppo || this.draft.oppoCompat === 0)) {
      this.extraOptions('兼容标记', OPPO_COMPAT_OPTIONS, false);
      this.extraOptions('相机附加信息', OPPO_CAMERA_TAIL_OPTIONS, true);
    }
  }

  build() {
    Column({ space: 10 }) {
      Text(this.item === undefined ? (this.liveFirst ? '默认实况输出' : '默认输出') : this.isPair() ? '实况输出' : '这张照片的输出')
        .fontSize(21).fontWeight(FontWeight.Bold).width('100%').padding({ left: 4, right: 40, top: 15 });
      Scroll() {
        Column({ space: 4 }) {
          if (this.isPair() || this.liveFirst) {
            this.liveOptions();
          }
          if (this.liveFirst) {
            Divider().margin({ top: 8, bottom: 8 });
            Text('照片格式').fontSize(17).fontWeight(FontWeight.Medium).width('100%').padding(8);
          }
          this.outputControls();
          if (this.item === undefined && !this.liveFirst) {
            Divider().margin({ top: 8, bottom: 8 });
            Text('实况照片').fontSize(17).fontWeight(FontWeight.Medium).width('100%').padding(8);
            this.liveOptions();
          }
          if (this.item === undefined || !this.isPair() || !this.follow) {
            Button(this.item === undefined ? '重置为初始设置' : '恢复跟随默认')
              .buttonStyle(ButtonStyleMode.TEXTUAL).height(44).onClick((): void => this.reset());
          }
        }.width('100%');
      }.layoutWeight(1).width('100%').align(Alignment.Top).scrollBar(BarState.Auto);
      if (this.item !== undefined) {
        Column({ space: 4 }) {
          if (this.item.result !== undefined) {
            Text('上次成品 · ' + resultName(this.item)).fontSize(12).maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis }).ellipsisMode(EllipsisMode.CENTER)
              .fontColor($r('sys.color.font_secondary'));
          }
          Text((this.refusal() ? '当前设置不可用 · ' : '本次输出 · ') + photoOutput(this.item, this.draft, this.override()).name)
            .fontSize(15).fontWeight(FontWeight.Medium).maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis });
          Text(this.refusal() || photoOutput(this.item, this.draft, this.override()).description)
            .fontSize(13).maxLines(3).textOverflow({ overflow: TextOverflow.Ellipsis })
            .fontColor(this.refusal() ? $r('sys.color.ohos_id_color_alert') : $r('sys.color.font_secondary'));
        }.width('100%').alignItems(HorizontalAlign.Start).padding(12)
        .backgroundColor($r('sys.color.background_secondary')).borderRadius(14);
      }
      if (this.message.length > 0) {
        Text(this.message).fontSize(13).fontColor($r('sys.color.ohos_id_color_alert')).width('100%');
      }
      Button(this.saving ? '保存中…' : this.item === undefined ? '应用默认设置' :
        this.item.result === undefined ? '应用到这张' : '重新转换这张')
        .width('100%').height(48).enabled(!this.saving && !this.checking && !this.refusal())
        .onClick((): void => { void this.apply(); });
    }.padding({ left: 16, right: 16, top: 6, bottom: 16 }).width('100%').height('100%');
  }
}
