import { QueuePersistenceError } from './QueuePersistence.ts';
import type { QueuePersistenceSnapshot } from './QueuePersistence.ts';
import type { AppleLivePhotoMode, SettingsOutputContainer } from '../settings/SettingsModel.ts';
import type {
  NativeClassificationResult,
  NativeConversionResult,
  NativeConvertConfig,
  NativePhotoDetails,
  NativeProgress
} from './NativeTypes';

export interface AppleLivePairUpdate {
  moviePath?: string;
  pairError?: string;
  timestampUs?: number;
  timestampSource?: string;
  ownedMoviePath?: string;
}

export type QueueItemStatus = 'pending' | 'running' | 'succeeded' | 'failed';
export type QueueAttemptStatus = 'idle' | 'pending' | 'running' | 'succeeded' | 'failed';

export interface QueueModeSnapshot {
  modeKey: string;
  modeLabel: string;
  config: NativeConvertConfig;
  /** PS3 is a bridge-only option and therefore stays outside five-byte Rust config. */
  applePhotographicStyles3?: boolean;
  /** Defaults to 'heic' when omitted in legacy records. */
  outputContainer?: SettingsOutputContainer;
  /** Integer 50..100; defaults to 95 when omitted in legacy records. */
  jpegQuality?: number;
}

export interface QueueResult {
  outputPath: string;
  modeKey: string;
  modeLabel: string;
  conversion: NativeConversionResult;
  /** Exact imported input used by this successful conversion; older records may omit it. */
  sourceInputPath?: string;
  savedAsMovingPhoto?: boolean;
  applePhotographicStyles?: boolean;
  applePhotographicStyles3?: boolean;
  outputContainer?: SettingsOutputContainer;
  appleLivePhotoMode?: AppleLivePhotoMode;
}

export interface QueueItemInput {
  displayName: string;
  sourceUri: string;
  sourceKind?: 'share';
  sourceToken?: string;
  inputPath?: string;
  details?: NativePhotoDetails;
  classification?: NativeClassificationResult;
  sourceStyles?: number;
  sourcePortrait?: boolean;
  appleLiveMoviePath?: string;
  appleLivePairError?: string;
  appleLiveTimestampUs?: number;
  appleLiveTimestampSource?: string;
  appleLivePhotoMode?: AppleLivePhotoMode;
  extraOwnedPaths?: Array<string>;
  /** Optional per-item conversion settings, captured by this queue record. */
  modeOverride?: QueueModeSnapshot;
}

export interface PhotoPlanInput {
  id: string;
  displayName: string;
  inputPath: string;
  details?: NativePhotoDetails;
  classification?: NativeClassificationResult;
  sourceStyles?: number;
  sourcePortrait?: boolean;
  appleLiveMoviePath?: string;
  appleLivePhotoMode?: AppleLivePhotoMode;
  result?: QueueResult;
  modeOverride?: QueueModeSnapshot;
}

export interface QueueItem extends PhotoPlanInput {
  /** Monotonic view revision used as a ForEach key for ArkUI row refresh. */
  revision: number;
  sourceUri: string;
  sourceKind?: 'share';
  sourceToken?: string;
  status: QueueItemStatus;
  attemptStatus: QueueAttemptStatus;
  externalBusy: boolean;
  appleLivePairError?: string;
  appleLiveTimestampUs?: number;
  appleLiveTimestampSource?: string;
  progress: NativeProgress;
  exportedUri: string;
  originalSavedAsMovingPhoto?: boolean;
  errorMessage: string;
  lastAttemptModeKey: string;
  lastAttemptModeLabel: string;
  cleanupStatus: 'none' | 'pending' | 'failed';
  cleanupErrorMessage: string;
  /** Every sandbox path allocated for this item, including failed attempts. */
  ownedPaths: Array<string>;
}

export type QueueExecute = (
  item: QueueItem,
  mode: QueueModeSnapshot,
  reportProgress: (progress: NativeProgress) => void
) => Promise<QueueResult>;

export type QueueCleanup = (item: QueueItem) => Promise<void>;
export interface QueuePrepared {
  inputPath: string;
  details: NativePhotoDetails;
  classification: NativeClassificationResult;
}
export type QueuePrepare = (item: QueueItem) => Promise<QueuePrepared>;
export type QueueModeCapture = () => QueueModeSnapshot;
export type QueueChanged = () => void;
export type QueuePersist = (snapshot: QueuePersistenceSnapshot) => Promise<void>;

interface JournalWaiter {
  ticket: number;
  resolve: () => void;
  reject: (error: Object) => void;
}

export interface QueueControllerOptions {
  captureMode: QueueModeCapture;
  execute: QueueExecute;
  prepare?: QueuePrepare;
  cleanup?: QueueCleanup;
  cancelActive?: (itemId: string) => void;
  onChanged?: QueueChanged;
  persistence?: QueuePersist;
  errorMessage?: (error: Object) => string;
}

/**
 * Foreground process-session queue. Critical state is journaled through the
 * optional persistence callback; progress ticks stay in memory. A detached
 * page stops after the current native call and never starts later work.
 */
export class QueueController {
  private readonly itemList: Array<QueueItem> = [];
  private readonly captureMode: QueueModeCapture;
  private readonly execute: QueueExecute;
  private readonly prepare?: QueuePrepare;
  private readonly cleanup?: QueueCleanup;
  private readonly cancelActive?: (itemId: string) => void;
  private readonly formatError: (error: Object) => string;
  private readonly persistence: QueuePersist | undefined;
  private persistenceError: Object | undefined;
  // Journal writes are coalesced: every durable change or persist() takes a
  // ticket, and a single writer loop saves the latest snapshot, covering all
  // tickets handed out before that write started. Each checkpoint used to
  // write its own full snapshot (with fsync), so a 200-photo import or run
  // wrote the whole queue thousands of times.
  private journalRequested: number = 0;
  private journalCovered: number = 0;
  private journalWriting: boolean = false;
  private journalWriter: Promise<void> = Promise.resolve();
  private journalWaiters: Array<JournalWaiter> = [];
  private listener: QueueChanged | undefined;
  private attached: boolean = false;
  private nextId: number = 1;
  private activeId: string = '';
  private stopRequested: boolean = false;
  private cancelCurrentRequested: boolean = false;
  private runnerTask: Promise<void> | undefined;

  constructor(options: QueueControllerOptions) {
    this.captureMode = options.captureMode;
    this.execute = options.execute;
    this.prepare = options.prepare;
    this.cleanup = options.cleanup;
    this.cancelActive = options.cancelActive;
    this.listener = options.onChanged;
    this.persistence = options.persistence;
    this.formatError = options.errorMessage === undefined
      ? (error: Object): string => String(error)
      : options.errorMessage;
  }

  public attach(listener?: QueueChanged): void {
    this.attached = true;
    this.listener = listener;
    this.notify();
  }

  public detach(): void {
    this.attached = false;
    this.listener = undefined;
    // Leaving the foreground pauses scheduling without cancelling the current conversion.
    this.stop();
  }

  public get isRunning(): boolean {
    return this.runnerTask !== undefined;
  }

  public get isStopRequested(): boolean {
    return this.stopRequested;
  }

  public get activeItemId(): string {
    return this.activeId;
  }

  public get hasPendingItems(): boolean {
    return this.itemList.some((item: QueueItem): boolean => item.status === 'pending' &&
      !item.externalBusy && !item.appleLivePairError && item.cleanupStatus === 'none');
  }

  public items(): Array<QueueItem> {
    return this.itemList.map((item: QueueItem): QueueItem => this.copyItem(item));
  }

  public get(id: string): QueueItem | undefined {
    return this.itemList.find((item: QueueItem): boolean => item.id === id);
  }

  public snapshot(): QueuePersistenceSnapshot {
    return { nextId: this.nextId, items: this.items() };
  }

  public get hasPersistenceError(): boolean {
    return this.persistenceError !== undefined;
  }

  public get isPersistenceBusy(): boolean {
    return this.journalWriting || this.journalCovered < this.journalRequested;
  }

  /** Resolve once a journal write that started after this call has saved the
   * current state. A previous write failure intentionally blocks this
   * checkpoint; the UI must call retryPersistence explicitly before
   * scheduling work. */
  public async persist(): Promise<void> {
    if (this.persistence === undefined) {
      return;
    }
    if (this.persistenceError !== undefined) {
      throw this.persistenceFailure(this.persistenceError);
    }
    await this.requestJournal();
  }

  public async retryPersistence(): Promise<void> {
    if (this.persistence === undefined) {
      return;
    }
    await this.journalIdle();
    this.persistenceError = undefined;
    await this.requestJournal();
  }

  /** Replace the in-memory session after startup validation. Restoring never
   * starts a runner and deliberately does not write until a later checkpoint.
   */
  public async restore(snapshot: QueuePersistenceSnapshot): Promise<void> {
    if (this.runnerTask !== undefined) {
      throw new Error('cannot restore while queue is running');
    }
    // Startup restores are called before attach, but waiting here also makes
    // the method safe if a caller reuses a controller after a journal write.
    await this.journalIdle();
    if (this.persistenceError !== undefined) {
      throw this.persistenceFailure(this.persistenceError);
    }
    this.itemList.length = 0;
    for (const item of snapshot.items) {
      this.itemList.push(this.copyItem(item));
    }
    this.nextId = snapshot.nextId;
    this.activeId = '';
    this.stopRequested = false;
    this.notify();
  }

  public add(input: QueueItemInput): QueueItem {
    const item: QueueItem = {
      id: 'job-' + String(this.nextId),
      revision: 0,
      displayName: input.displayName,
      sourceUri: input.sourceUri,
      sourceKind: input.sourceKind,
      sourceToken: input.sourceToken,
      inputPath: input.inputPath === undefined ? '' : input.inputPath,
      status: 'pending',
      attemptStatus: 'idle',
      externalBusy: false,
      modeOverride: input.modeOverride === undefined ? undefined : this.copyMode(input.modeOverride),
      details: input.details,
      classification: input.classification,
      sourceStyles: input.sourceStyles,
      sourcePortrait: input.sourcePortrait,
      appleLiveMoviePath: input.appleLiveMoviePath,
      appleLivePairError: input.appleLivePairError,
      appleLiveTimestampUs: input.appleLiveTimestampUs,
      appleLiveTimestampSource: input.appleLiveTimestampSource,
      appleLivePhotoMode: input.appleLivePhotoMode,
      progress: { stage: 0, current: 0, total: 0 },
      errorMessage: '',
      exportedUri: '',
      lastAttemptModeKey: '',
      lastAttemptModeLabel: '',
      cleanupStatus: 'none',
      cleanupErrorMessage: '',
      ownedPaths: []
    };
    if (input.inputPath !== undefined && input.inputPath.length > 0) {
      this.addOwnedPath(item, input.inputPath);
    }
    if (input.extraOwnedPaths !== undefined) {
      for (const extraPath of input.extraOwnedPaths) {
        if (extraPath.length > 0) {
          this.addOwnedPath(item, extraPath);
        }
      }
    }
    this.nextId += 1;
    this.itemList.push(item);
    this.notify(item, true);
    return item;
  }

  public beginExternal(id: string): void {
    const item = this.require(id);
    this.assertEditable(item);
    this.assertCleanupUsable(item);
    item.externalBusy = true;
    this.notify(item, true);
  }

  public endExternal(id: string): void {
    const item = this.get(id);
    if (item !== undefined) {
      item.externalBusy = false;
      this.notify(item, true);
    }
  }
  /** Lock a batch in one journal snapshot so a large export does not enqueue
   * one full queue write per item. All IDs are validated before any mutation. */
  public beginExternalBatch(ids: Array<string>): void {
    const items: Array<QueueItem> = [];
    const seen: Set<string> = new Set<string>();
    for (const id of ids) {
      if (seen.has(id)) {
        throw new Error('批量文件项目 ID 重复');
      }
      seen.add(id);
      const item: QueueItem = this.require(id);
      this.assertEditable(item);
      this.assertCleanupUsable(item);
      items.push(item);
    }
    for (const item of items) {
      item.externalBusy = true;
    }
    if (items.length > 0) {
      this.notifyItems(items, true);
    }
  }

  /** Release a batch lock in one journal snapshot. Missing IDs are tolerated
   * so cleanup of a canceled UI batch cannot mask the original error. */
  public endExternalBatch(ids: Array<string>): void {
    const changed: Array<QueueItem> = [];
    const seen: Set<string> = new Set<string>();
    for (const id of ids) {
      if (seen.has(id)) {
        continue;
      }
      seen.add(id);
      const item: QueueItem | undefined = this.get(id);
      if (item !== undefined && item.externalBusy) {
        item.externalBusy = false;
        changed.push(item);
      }
    }
    if (changed.length > 0) {
      this.notifyItems(changed, true);
    }
  }

  public updatePhotoDetails(id: string, inputPath: string, details: NativePhotoDetails): void {
    const item = this.require(id);
    if (item.inputPath !== inputPath) return;
    item.details = details;
    this.notify(item, true);
  }

  public setPrepared(
    id: string,
    inputPath: string,
    details: NativePhotoDetails,
    classification: NativeClassificationResult
  ): void {
    const item = this.require(id);
    if (!item.externalBusy) {
      throw new Error('item is not locked for preparation');
    }
    this.assertCleanupUsable(item);
    if (inputPath !== item.inputPath) item.originalSavedAsMovingPhoto = undefined;
    item.inputPath = inputPath;
    if (item.sourceKind === 'share') {
      // Once a shared image is copied into the app sandbox, do not retain its
      // temporary external URI as the queue's source identity.
      item.sourceUri = inputPath;
    }
    this.addOwnedPath(item, inputPath);
    item.details = details;
    item.classification = classification;
    item.status = 'pending';
    item.attemptStatus = 'idle';
    item.errorMessage = '';
    this.notify(item, true);
  }

  public setPhotoOptions(id: string, mode: QueueModeSnapshot | undefined,
    live: AppleLivePhotoMode | undefined): void {
    const item = this.require(id);
    this.assertEditable(item);
    this.assertCleanupUsable(item);
    item.modeOverride = mode === undefined ? undefined : this.copyMode(mode);
    item.appleLivePhotoMode = live;
    this.notify(item, true);
  }

  public setModeOverride(id: string, mode: QueueModeSnapshot | undefined): void {
    this.setPhotoOptions(id, mode, this.require(id).appleLivePhotoMode);
  }

  public setAppleLivePhotoMode(id: string, mode: AppleLivePhotoMode | undefined): void {
    this.setPhotoOptions(id, this.require(id).modeOverride, mode);
  }

  public setAppleLivePair(id: string, pair: AppleLivePairUpdate): void {
    const item = this.require(id);
    // The picker holds an external lock while it copies and verifies the movie.
    // A deferred preparation can also discover a sibling before its still is ready.
    if (this.activeId === id && item.inputPath.length > 0) {
      throw new Error('active item cannot be changed');
    }
    this.assertCleanupUsable(item);
    if (item.appleLiveMoviePath !== pair.moviePath) item.originalSavedAsMovingPhoto = undefined;
    item.appleLiveMoviePath = pair.moviePath;
    item.appleLivePairError = pair.pairError;
    item.appleLiveTimestampUs = pair.timestampUs;
    item.appleLiveTimestampSource = pair.timestampSource;
    if (pair.ownedMoviePath !== undefined && pair.ownedMoviePath.length > 0) {
      this.addOwnedPath(item, pair.ownedMoviePath);
    }
    this.notify(item, true);
  }

  public updateSourceTraits(id: string, sourceStyles: number, sourcePortrait: boolean): void {
    const item = this.require(id);
    item.sourceStyles = sourceStyles;
    item.sourcePortrait = sourcePortrait;
    this.notify(item, true);
  }

  public markPreparationFailed(id: string, message: string): void {
    const item = this.require(id);
    if (!item.externalBusy) {
      throw new Error('item is not locked for preparation');
    }
    this.assertCleanupUsable(item);
    item.status = 'failed';
    item.attemptStatus = 'failed';
    item.errorMessage = message;
    this.notify(item, true);
  }

  /** Replace an expired shared source after an explicit in-app picker action. */
  public replaceFailedShareSource(id: string, sourceUri: string): void {
    const item = this.require(id);
    if (!item.externalBusy) {
      throw new Error('item is not locked for preparation');
    }
    this.assertCleanupUsable(item);
    if (item.sourceKind !== 'share' || item.status !== 'failed' || item.inputPath.length > 0 ||
      sourceUri.length === 0 || sourceUri.includes('\u0000')) {
      throw new Error('该分享项目不需要重新选择，或新的图片 URI 无效');
    }
    item.sourceUri = sourceUri;
    if (item.appleLiveMoviePath) {
      item.appleLiveMoviePath = undefined;
      item.appleLiveTimestampUs = undefined;
      item.appleLiveTimestampSource = undefined;
      item.appleLivePairError = '已重新选择照片，请重新配对视频或仅用静帧';
      item.originalSavedAsMovingPhoto = undefined;
    }
    item.status = 'pending';
    item.attemptStatus = 'pending';
    item.errorMessage = '';
    item.progress = { stage: 0, current: 0, total: 0 };
    this.notify(item, true);
  }

  public retry(id: string): void {
    const item = this.require(id);
    this.assertEditable(item);
    this.assertCleanupUsable(item);
    if (item.status !== 'failed') {
      throw new Error('only failed items can be retried');
    }
    if (item.sourceKind === 'share' && item.inputPath.length === 0) {
      throw new Error('分享授权可能已过期，请使用“重新选择失效分享图片”选择新的图片');
    }
    item.status = 'pending';
    item.attemptStatus = 'pending';
    item.errorMessage = '';
    item.progress = { stage: 0, current: 0, total: 0 };
    this.notify(item, true);
  }

  public reconvert(id: string): void {
    const item = this.require(id);
    this.assertEditable(item);
    this.assertCleanupUsable(item);
    if (item.status !== 'succeeded') {
      throw new Error('only succeeded items can be reconverted');
    }
    // The current result and its export destination stay together until replacement.
    item.status = 'pending';
    item.attemptStatus = 'pending';
    item.errorMessage = '';
    item.progress = { stage: 0, current: 0, total: 0 };
    this.notify(item, true);
  }

  public markMovingPhotoSaved(id: string, original: boolean): void {
    const item = this.require(id);
    if (original) item.originalSavedAsMovingPhoto = true;
    else if (item.result !== undefined) item.result.savedAsMovingPhoto = true;
    this.notify(item, true);
  }

  public markExported(id: string, uri: string): void {
    const item = this.require(id);
    if (!item.externalBusy) {
      throw new Error('item is not locked for export');
    }
    this.assertCleanupUsable(item);
    item.exportedUri = uri;
    this.notify(item, true);
  }

  /**
   * Register a sandbox path before a conversion or preparation operation
   * starts using it. The item remains the sole owner until explicit removal.
   * Missing paths are harmless during later cleanup, which also covers a
   * partially failed conversion or copy.
   */
  public registerOwnedPath(id: string, path: string): void {
    this.registerOwnedPaths(id, [path]);
  }

  /** Register a complete attempt allocation atomically before any file write.
   * Paths already owned by the same item are harmless; a path owned by any
   * other item is rejected before the list is mutated. */
  public registerOwnedPaths(id: string, paths: Array<string>): void {
    const item = this.require(id);
    if (!item.externalBusy && item.status !== 'running' && this.activeId !== id) {
      throw new Error('item is not active for sandbox path registration');
    }
    this.assertCleanupUsable(item);
    const seen: Set<string> = new Set<string>();
    for (const path of paths) {
      if (path.length === 0 || path.includes('\u0000') || seen.has(path)) {
        throw new Error('任务归属路径无效或重复');
      }
      seen.add(path);
      for (const candidate of this.itemList) {
        if (candidate.id !== id && candidate.ownedPaths.includes(path)) {
          throw new Error('任务归属路径已被其他项目占用：' + path);
        }
      }
    }
    let changed: boolean = false;
    for (const path of paths) {
      if (!item.ownedPaths.includes(path)) {
        item.ownedPaths.push(path);
        changed = true;
      }
    }
    if (changed) {
      this.notify(item, true);
    }
  }

  /** Check all queue ownership before allocating a new scratch/output set. */
  public assertPathsAvailable(paths: Array<string>): void {
    const seen: Set<string> = new Set<string>();
    for (const path of paths) {
      if (path.length === 0 || path.includes('\u0000') || seen.has(path)) {
        throw new Error('候选沙盒路径无效或重复');
      }
      seen.add(path);
      for (const item of this.itemList) {
        if (item.ownedPaths.includes(path)) {
          throw new Error('候选沙盒路径已被队列项目占用：' + path);
        }
      }
    }
  }

  public async remove(id: string): Promise<void> {
    const item = this.require(id);
    this.assertEditable(item);
    item.externalBusy = true;
    item.cleanupStatus = 'pending';
    item.cleanupErrorMessage = '';
    this.notify(item, true);
    try {
      // Persist the deletion intent before touching any owned file. A crash
      // after this point restores a cleanup-pending record, never a live task.
      await this.persist();
      if (this.cleanup !== undefined) {
        await this.cleanup(item);
      }
    } catch (error) {
      item.status = 'failed';
      item.attemptStatus = 'failed';
      item.externalBusy = false;
      item.cleanupStatus = 'failed';
      item.cleanupErrorMessage = this.formatError(error);
      item.errorMessage = '删除清理失败：' + item.cleanupErrorMessage;
      this.notify(item, true);
      throw error;
    }

    const index: number = this.itemList.findIndex((candidate: QueueItem): boolean => candidate.id === id);
    if (index < 0) {
      throw new Error('queue item disappeared during cleanup');
    }
    this.itemList.splice(index, 1);
    try {
      // Publish the record deletion only after all known paths were cleaned.
      this.notify(undefined, true);
      await this.persist();
    } catch (error) {
      // Keep an explicit retryable record if the final journal write failed;
      // the prior on-disk cleanup-pending record is also safe on restart.
      item.status = 'failed';
      item.attemptStatus = 'failed';
      item.externalBusy = false;
      item.cleanupStatus = 'failed';
      item.cleanupErrorMessage = this.formatError(error);
      item.errorMessage = '删除记录保存失败：' + item.cleanupErrorMessage;
      this.itemList.splice(index, 0, item);
      this.notify(item, true);
      throw error;
    }
  }

  public stop(cancelCurrent: boolean = false): void {
    if (this.runnerTask !== undefined) {
      this.stopRequested = true;
      if (cancelCurrent && this.activeId.length > 0) {
        this.cancelCurrentRequested = true;
        this.cancelActive?.(this.activeId);
      }
      this.notify(undefined, true);
    }
  }

  /** Also covers preparation and packaging, which have no native progress handle. */
  public checkCancellation(id: string): void {
    if (this.cancelCurrentRequested && this.activeId === id) throw new Error('已取消转换');
  }

  public start(ids?: Array<string>): Promise<void> {
    if (!this.attached) {
      return Promise.reject(new Error('queue requires a foreground attachment'));
    }
    if (this.runnerTask !== undefined) {
      // A second click cannot create a second runner. Treat it as an explicit
      // resume when a stop-after-current request was set.
      this.stopRequested = false;
      return this.runnerTask;
    }

    return this.startRunner(ids);
  }

  /** Run only the requested item, leaving every other pending task untouched. */
  public startSingle(id: string): Promise<void> {
    if (!this.attached) {
      return Promise.reject(new Error('queue requires a foreground attachment'));
    }
    if (this.runnerTask !== undefined) {
      return Promise.reject(new Error('queue is already running'));
    }
    const item: QueueItem | undefined = this.get(id);
    if (item === undefined || item.status !== 'pending' || item.externalBusy || item.appleLivePairError ||
      item.cleanupStatus !== 'none') {
      return Promise.reject(new Error('该项目当前不能单独开始转换'));
    }
    return this.startRunner([id]);
  }

  private startRunner(ids?: Array<string>): Promise<void> {
    const selection: Set<string> | undefined = ids === undefined ? undefined : new Set<string>(ids);
    this.stopRequested = false;
    // Install the runner guard before scheduling the loop. This closes the
    // empty-start/add/start and same-tick double-click races.
    const task: Promise<void> = Promise.resolve().then(async (): Promise<void> => {
      await this.persist();
      await this.runLoop(selection);
    });
    this.runnerTask = task;
    // Register cleanup before returning task so an empty start cannot leave a
    // resolved old Promise that blocks a later add->start sequence.
    task.then(
      (): void => this.finishRunner(task),
      (): void => this.finishRunner(task)
    );
    return task;
  }

  private async runLoop(selection?: Set<string>): Promise<void> {
    while (!this.stopRequested && this.attached) {
      const item: QueueItem | undefined = this.itemList.find(
        (candidate: QueueItem): boolean => candidate.status === 'pending' &&
          !candidate.externalBusy && !candidate.appleLivePairError && candidate.cleanupStatus === 'none' &&
          (selection === undefined || selection.has(candidate.id))
      );
      if (item === undefined) {
        return;
      }

      this.cancelCurrentRequested = false;
      this.activeId = item.id;
      item.status = 'running';
      item.attemptStatus = 'running';
      item.errorMessage = '';
      item.progress = { stage: 0, current: 0, total: 0 };
      this.notify(item, true);
      try {
        if (item.inputPath.length === 0) {
          if (this.prepare === undefined) {
            throw new Error('沙盒输入不可用，请重试导入');
          }
          const prepared: QueuePrepared = await this.prepare(item);
          item.inputPath = prepared.inputPath;
          item.originalSavedAsMovingPhoto = undefined;
          this.addOwnedPath(item, prepared.inputPath);
          item.details = prepared.details;
          item.classification = prepared.classification;
          this.notify(item, true);
          await this.persist();
        }
        if (item.appleLivePairError) throw new Error(item.appleLivePairError);
        // Capture immediately before the actual native conversion start.
        // Preparation can be asynchronous, and the copy prevents later global
        // UI mutations from changing this run's config object.
        const mode: QueueModeSnapshot = this.copyMode(
          item.modeOverride === undefined ? this.captureMode() : item.modeOverride
        );
        item.lastAttemptModeKey = mode.modeKey;
        item.lastAttemptModeLabel = mode.modeLabel;
        this.notify(item, true);
        await this.persist();
        this.checkCancellation(item.id);
        const conversionInputPath: string = item.inputPath;
        const executedResult: QueueResult = await this.execute(
          item,
          mode,
          (progress: NativeProgress): void => this.reportProgress(item.id, progress)
        );
        const result: QueueResult = { ...executedResult, sourceInputPath: conversionInputPath };
        this.addOwnedPath(item, result.outputPath);
        item.result = result;
        item.exportedUri = '';
        item.status = 'succeeded';
        item.attemptStatus = 'succeeded';
        item.errorMessage = '';
        this.notify(item, true);
        // If the native operation succeeded but journaling fails, this catch
        // preserves result/ownedPaths, marks the item for manual retry, and
        // stops the queue instead of launching the next item.
        await this.persist();
      } catch (error) {
        if (error instanceof QueuePersistenceError) {
          this.stopRequested = true;
        }
        // Failure is isolated to this item unless persistence failed; the
        // latter stops later scheduling while preserving any native result.
        this.markFailed(item, this.formatError(error as Object));
      } finally {
        this.activeId = '';
        this.notify(item, true);
      }
    }
  }

  private reportProgress(id: string, progress: NativeProgress): void {
    const item = this.get(id);
    if (item === undefined || item.status !== 'running' || this.activeId !== id) {
      return;
    }
    item.progress = {
      stage: progress.stage,
      current: progress.current,
      total: progress.total
    };
    this.notify(item);
  }

  private markFailed(item: QueueItem, message: string): void {
    item.status = 'failed';
    item.attemptStatus = 'failed';
    item.errorMessage = message.length === 0 ? '未知错误' : message;
    this.notify(item, true);
  }

  private finishRunner(task: Promise<void>): void {
    if (this.runnerTask !== task) {
      return;
    }
    this.runnerTask = undefined;
    this.activeId = '';
    this.notify();
  }

  private require(id: string): QueueItem {
    const item = this.get(id);
    if (item === undefined) {
      throw new Error('queue item not found: ' + id);
    }
    return item;
  }

  private assertEditable(item: QueueItem): void {
    if (item.status === 'running' || item.externalBusy || this.activeId === item.id) {
      throw new Error('active item cannot be changed');
    }
  }

  private assertCleanupUsable(item: QueueItem): void {
    if (item.cleanupStatus === 'failed') {
      throw new Error('item cleanup failed; retry remove before other actions');
    }
  }

  private copyMode(captured: QueueModeSnapshot): QueueModeSnapshot {
    const copy: QueueModeSnapshot = {
      modeKey: captured.modeKey,
      modeLabel: captured.modeLabel,
      applePhotographicStyles3: captured.applePhotographicStyles3 === true,
      config: {
        oppoCompat: captured.config.oppoCompat,
        oppoCameraTail: captured.config.oppoCameraTail,
        strictTmap: 0,
        applePhotographicStyles: captured.config.applePhotographicStyles,
        applePortrait: captured.config.applePortrait
      }
    };
    if (captured.outputContainer !== undefined) {
      copy.outputContainer = captured.outputContainer;
    }
    if (captured.jpegQuality !== undefined) {
      copy.jpegQuality = captured.jpegQuality;
    }
    return copy;
  }

  private copyItem(item: QueueItem): QueueItem {
    const copy: QueueItem = {
      id: item.id,
      revision: item.revision,
      displayName: item.displayName,
      sourceUri: item.sourceUri,
      sourceKind: item.sourceKind,
      sourceToken: item.sourceToken,
      inputPath: item.inputPath,
      status: item.status,
      attemptStatus: item.attemptStatus,
      externalBusy: item.externalBusy,
      sourceStyles: item.sourceStyles,
      sourcePortrait: item.sourcePortrait,
      appleLiveMoviePath: item.appleLiveMoviePath,
      appleLivePairError: item.appleLivePairError,
      appleLiveTimestampUs: item.appleLiveTimestampUs,
      appleLiveTimestampSource: item.appleLiveTimestampSource,
      appleLivePhotoMode: item.appleLivePhotoMode,
      modeOverride: item.modeOverride === undefined ? undefined : this.copyMode(item.modeOverride),
      progress: {
        stage: item.progress.stage,
        current: item.progress.current,
        total: item.progress.total
      },
      result: item.result === undefined ? undefined : {
        outputPath: item.result.outputPath,
        modeKey: item.result.modeKey,
        modeLabel: item.result.modeLabel,
        sourceInputPath: item.result.sourceInputPath,
        savedAsMovingPhoto: item.result.savedAsMovingPhoto,
        applePhotographicStyles: item.result.applePhotographicStyles,
        applePhotographicStyles3: item.result.applePhotographicStyles3,
        outputContainer: item.result.outputContainer,
        appleLivePhotoMode: item.result.appleLivePhotoMode,
        conversion: {
          success: item.result.conversion.success,
          mode: item.result.conversion.mode,
          family: item.result.conversion.family,
          edrScale: item.result.conversion.edrScale,
          gainMapMax: item.result.conversion.gainMapMax,
          errorMessage: item.result.conversion.errorMessage
        }
      },
      exportedUri: item.exportedUri,
      originalSavedAsMovingPhoto: item.originalSavedAsMovingPhoto,
      errorMessage: item.errorMessage,
      lastAttemptModeKey: item.lastAttemptModeKey,
      lastAttemptModeLabel: item.lastAttemptModeLabel,
      cleanupStatus: item.cleanupStatus,
      cleanupErrorMessage: item.cleanupErrorMessage,
      ownedPaths: item.ownedPaths.slice()
    };
    if (item.details !== undefined) {
      copy.details = { ...item.details };
    }
    if (item.classification !== undefined) {
      copy.classification = { ...item.classification };
    }
    return copy;
  }

  private notify(item?: QueueItem, durable: boolean = false): void {
    if (item !== undefined) {
      item.revision += 1;
    }
    this.notifyChanged(durable);
  }

  private notifyItems(items: Array<QueueItem>, durable: boolean): void {
    for (const item of items) {
      item.revision += 1;
    }
    this.notifyChanged(durable);
  }

  private notifyChanged(durable: boolean): void {
    if (durable) {
      this.schedulePersistence();
    }
    if (this.listener !== undefined) {
      try {
        this.listener();
      } catch (error) {
        // UI refresh failures must not stop the native queue.
      }
    }
  }

  private schedulePersistence(): void {
    if (this.persistence === undefined || this.persistenceError !== undefined) {
      return;
    }
    // State transitions may checkpoint without an awaiter. Sink the rejection:
    // a failed write is latched by the writer, not an unhandled rejection.
    this.requestJournal().catch((): void => {
      // persistenceFailure is recorded by the writer loop.
    });
  }

  /** Take a ticket; it settles when a write covering it finishes or fails. */
  private requestJournal(): Promise<void> {
    this.journalRequested += 1;
    const ticket: number = this.journalRequested;
    const done: Promise<void> = new Promise<void>((resolve: () => void, reject: (error: Object) => void): void => {
      this.journalWaiters.push({ ticket: ticket, resolve: resolve, reject: reject });
    });
    if (!this.journalWriting && this.persistence !== undefined) {
      const writer: QueuePersist = this.persistence;
      this.journalWriting = true;
      // Start on the next microtask, so the common "change state, then
      // await persist()" pair in the same turn becomes one write.
      this.journalWriter = Promise.resolve().then((): Promise<void> => this.runJournalWriter(writer));
    }
    return done;
  }

  private async runJournalWriter(writer: QueuePersist): Promise<void> {
    try {
      while (this.journalCovered < this.journalRequested) {
        if (this.persistenceError !== undefined) {
          // A latched failure must not let later checkpoints mask it.
          this.failJournalWaiters(this.persistenceError);
          return;
        }
        // Snapshot when the write starts, so it includes every change made
        // while the previous write was in flight.
        const covers: number = this.journalRequested;
        try {
          await writer(this.snapshot());
        } catch (error) {
          this.recordPersistenceFailure(error as Object);
          this.failJournalWaiters(error as Object);
          return;
        }
        this.journalCovered = covers;
        const settled: Array<JournalWaiter> = this.journalWaiters.filter(
          (waiter: JournalWaiter): boolean => waiter.ticket <= covers);
        this.journalWaiters = this.journalWaiters.filter((waiter: JournalWaiter): boolean => waiter.ticket > covers);
        for (const waiter of settled) waiter.resolve();
      }
    } finally {
      // Cleared synchronously at loop exit: a request made after this point
      // starts a new writer instead of waiting on a finished one.
      this.journalWriting = false;
      // Observers must see the idle writer before enabling the next operation.
      this.notify();
    }
  }

  private failJournalWaiters(error: Object): void {
    const failure: QueuePersistenceError = this.persistenceFailure(error);
    const waiters: Array<JournalWaiter> = this.journalWaiters;
    this.journalWaiters = [];
    this.journalCovered = this.journalRequested;
    for (const waiter of waiters) waiter.reject(failure);
  }

  private async journalIdle(): Promise<void> {
    while (this.journalWriting) {
      await this.journalWriter;
    }
  }

  private recordPersistenceFailure(error: Object): void {
    if (this.persistenceError === undefined) {
      this.persistenceError = error;
    }
    this.stopRequested = true;
    // Surface the durable write failure without scheduling another write.
    this.notify();
  }

  private persistenceFailure(error: Object): QueuePersistenceError {
    if (error instanceof QueuePersistenceError) {
      return error;
    }
    return new QueuePersistenceError('队列记录保存失败；已停止后续排程，请重试保存', error);
  }

  private addOwnedPath(item: QueueItem, path: string): void {
    if (path.length === 0 || item.ownedPaths.includes(path)) {
      return;
    }
    item.ownedPaths.push(path);
  }
}
