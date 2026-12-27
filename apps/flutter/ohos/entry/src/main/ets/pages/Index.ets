import { common } from '@kit.AbilityKit';
import { FlutterPage } from '@ohos/flutter_ohos';
import { PHOTO_LAYERS, PhotoLayer } from '../PhotoPreview';

let storage = LocalStorage.getShared();
const EVENT_BACK_PRESS = 'EVENT_BACK_PRESS';

@Entry(storage)
@Component
struct Index {
  private ability = this.getUIContext().getHostContext() as common.UIAbilityContext;
  @LocalStorageLink('viewId') viewId: string = '';
  @State photos: PhotoLayer[] = [];
  private updatePhotos = (photos: PhotoLayer[]): void => {
    this.photos = photos;
  };

  aboutToAppear(): void {
    this.ability.eventHub.on(PHOTO_LAYERS, this.updatePhotos);
  }

  aboutToDisappear(): void {
    this.ability.eventHub.off(PHOTO_LAYERS, this.updatePhotos);
  }

  build() {
    Stack({ alignContent: Alignment.TopStart }) {
      ForEach(this.photos, (_photo: PhotoLayer, index: number) => {
        Image(this.photos[index].pixels)
          .dynamicRangeMode(this.photos[index].high ? DynamicRangeMode.HIGH : DynamicRangeMode.STANDARD)
          .objectFit(ImageFit.Fill)
          .syncLoad(true)
          .width(this.photos[index].w)
          .height(this.photos[index].h)
          .position({ x: this.photos[index].x, y: this.photos[index].y })
          .draggable(false)
          .hitTestBehavior(HitTestMode.None)
      }, (photo: PhotoLayer, index: number) => index.toString() + ':' + photo.surface.toString())
      FlutterPage({ viewId: this.viewId, xComponentColor: Color.Transparent })
    }
    .width('100%')
    .height('100%')
    .expandSafeArea([SafeAreaType.SYSTEM, SafeAreaType.CUTOUT], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
  }

  onBackPress(): boolean {
    this.ability.eventHub.emit(EVENT_BACK_PRESS);
    return true;
  }
}
