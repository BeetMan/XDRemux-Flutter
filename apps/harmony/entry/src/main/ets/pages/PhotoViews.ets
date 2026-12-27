import { FrameCallback, UIContext } from '@kit.ArkUI';

export class PhotoDataSource<T> implements IDataSource {
  private items: Array<T> = [];
  private listeners: Array<DataChangeListener> = [];

  totalCount(): number {
    return this.items.length;
  }

  getData(index: number): T {
    return this.items[index];
  }

  registerDataChangeListener(listener: DataChangeListener): void {
    if (this.listeners.indexOf(listener) < 0) this.listeners.push(listener);
  }

  unregisterDataChangeListener(listener: DataChangeListener): void {
    const index: number = this.listeners.indexOf(listener);
    if (index >= 0) this.listeners.splice(index, 1);
  }

  replaceAll(items: Array<T>): void {
    this.items = items.slice();
    this.listeners.forEach((listener: DataChangeListener): void => {
      listener.onDataReloaded();
    });
  }
}

/** Runs an action at the start of a later frame, once the frames before it have been drawn. */
export class AfterFrames extends FrameCallback {
  private remaining: number;
  private readonly uiContext: UIContext;
  private readonly action: () => void;

  constructor(uiContext: UIContext, frames: number, action: () => void) {
    super();
    this.uiContext = uiContext;
    this.remaining = frames;
    this.action = action;
  }

  onFrame(frameTimeInNano: number): void {
    this.remaining -= 1;
    if (this.remaining > 0) {
      this.uiContext.postFrameCallback(this);
      return;
    }
    this.action();
  }
}
