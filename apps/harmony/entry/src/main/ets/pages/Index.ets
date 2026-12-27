import { VERSION_NAME, VERSION_CODE } from 'BuildProfile';
import { MovingPhotoJob, MovingFiles, clearInterruptedPreviews } from '../media/HarmonyMovingPhotoWriter';
import { MovingPhotoSheet } from '../media/MovingPhotoSheet';
import { AfterFrames, PhotoDataSource } from './PhotoViews';
import { media } from '@kit.MediaKit';
import { canRetryPhoto, canRunPhoto, deliveryLocation, fileStem, groupPickedFiles, hasLivePair, ImportSelection,
  itemSettings, itemStatus, matchesFilter, needsSource, hasMovingSource, unsavedMovingPhotos, PhotoFilter, PhotoOutput, photoOutput, photoSettings, photoSource,
  previewEmbedded, previewPath, resultName, resultTitle, settingsFromSnapshot, targetTitle } from '../queue/PhotoWorkflow';
import { PhotoInfo } from './PhotoInfo';
import { PhotoOptions } from './PhotoOptions';
import { PhotoViewer, PhotoPreview, previewBadge } from './PhotoViewer';
import { Available } from '@kit.BasicServicesKit';
import {
  ColorMetrics, LengthMetrics, promptAction, UIContext, uiMaterial, window
} from '@kit.ArkUI';
import { common, ConfigurationConstant } from '@kit.AbilityKit';
import { uniformTypeDescriptor as utd } from '@kit.ArkData';
import { image } from '@kit.ImageKit';
import {
  BlurStrategy,
  HdsNavigation,
  HdsNavigationTitleMode,
  HdsTabs,
  bleedIconStyle,
  hdsMaterial
} from '@kit.UIDesignKit';
import { fileIo } from '@kit.CoreFileKit';
import { fileUri } from '@kit.CoreFileKit';
import { picker } from '@kit.CoreFileKit';
import { photoAccessHelper } from '@kit.MediaLibraryKit';
import { systemShare } from '@kit.ShareKit';
import xdremuxNative from 'libentry.so';
import {
  AppleLivePhotoMode,
  DEFAULT_SETTINGS,
  NativeSettings,
  SettingsOutputContainer,
  SettingsOutputTarget,
  appleLivePhotoDefaultPolicyLabel,
  appleLivePhotoModeLabel,
  cloneSettings,
  modeKeyForSettings,
  modeLabel,
  normalizeSettings,
  outputTargetOf,
  settingsEqual,
  settingsToPipelineConfigJson
} from '../settings/SettingsModel';
import { SettingsLoadResult, SettingsStore } from '../settings/SettingsStore';
import {
  NativeAppleLiveDiscoverResult,
  NativeAppleLivePairExportResult,
  NativeAppleLivePairResult,
  NativeClassificationResult,
  NativeConversionResult,
  NativeGoogleMotionExportResult,
  NativeOutputPlan,
  NativePhotoDetails,
  NativePipelineResult,
  NativeProgress
} from '../queue/NativeTypes';
import {
  PlanAdmissionDecision,
  decodeAppleLiveDiscoverResult,
  decodeAppleLivePairExportResult,
  decodeAppleLivePairResult,
  decodeGoogleMotionExportResult,
  decodeOutputPlan,
  decodePipelineResult,
  detectSourceStylesLevel,
  evaluatePlanAdmission
} from '../queue/PlanAdmission';
import {
  VendorPrivateBlock,
  VendorPrivateRow,
  appleMetadataRows,
  formatEdrScale,
  formatGainMapMax,
  formatHdrKindLabel,
  vendorPrivateBlocks
} from '../queue/VendorPrivateInfo';
import {
  AppleLivePairUpdate,
  QueueController,
  PhotoPlanInput,
  QueueItem,
  QueueItemInput,
  QueueModeSnapshot,
  QueuePrepared,
  QueueResult
} from '../queue/QueueController';
import { copyBatchOutput } from '../queue/BatchExportCopy';
import type { BatchExportFileIo, BatchExportFileStat } from '../queue/BatchExportCopy';
import { HarmonyQueueSandbox } from '../queue/HarmonyQueueSandbox';
import { HarmonyQueueStorage } from '../queue/HarmonyQueueStorage';
import { HarmonyShareInbox, getHarmonyShareInbox } from '../queue/HarmonyShareInbox';
import { persistQueueBeforeInboxRemoval } from '../queue/ShareImportModel';
import type { ShareInboxItem } from '../queue/ShareImportModel';
import { QueuePersistenceError, QueueStateStore, emptyQueueSnapshot, restoreQueueSnapshot } from '../queue/QueuePersistence';
import {
  BatchExportEntry,
  batchExportNotice,
  reconcileBatchExport,
  canBatchExport,
  outputPhotoName,
  batchExportExtensionForPath,
  queueOutputNames,
  attachBatchExportTargets,
  markBatchExportNotStarted,
  markBatchExportWaiting,
  buildBatchExportPlan,
  runBatchExport,
  summarizeBatchExport
} from '../queue/BatchExport';
import type {
  QueuePathProbe,
  QueuePathStatus,
  QueuePersistenceSnapshot,
  QueueStoreLoadResult
} from '../queue/QueuePersistence';
import {
  emptyMotionPhotoInspection,
  motionPhotoStateLabel,
  parseMotionPhotoJson
} from '../queue/MotionPhotoModel';
import type { MotionPhotoInspection } from '../queue/MotionPhotoModel';
import {
  buildMotionSplitPathPlan,
  runMotionSplitPipeline
} from '../queue/MotionPhotoSplitModel';
import type {
  MotionPhotoSplitAsset,
  MotionPhotoSplitResult,
  MotionSplitFileStat,
  MotionSplitPathPlan
} from '../queue/MotionPhotoSplitModel';
import {
  buildLivePhotoPairPathPlan,
  runLivePhotoPairPipeline
} from '../queue/LivePhotoPairModel';
import type {
  LivePhotoFileStat,
  LivePhotoPairPathPlan,
  LivePhotoPairResult
} from '../queue/LivePhotoPairModel';
import {
  attachLivePhotoExportTargets,
  buildLivePhotoExportPlan,
  livePhotoExportStem,
  runLivePhotoPairExport,
  summarizeLivePhotoExport
} from '../queue/LivePhotoPairExport';
import type { LivePhotoExportEntry } from '../queue/LivePhotoPairExport';
import {
  buildStoredZip,
  livePhotoBundleName,
  livePhotoBundleZipEntries,
  parseLivePhotoBundleReport
} from '../queue/LivePhotoBundleZip';
import type { LivePhotoBundleFile, LivePhotoBundleReport } from '../queue/LivePhotoBundleZip';
import { TransferPanel } from '../transfer/TransferPanel';
import { isLivePhotoZipName } from '../transfer/TransferInbox';
import { unpackLivePhotoBundle } from '../transfer/LivePhotoImport';
import type { LivePhotoBundleParts } from '../transfer/TransferInbox';
import { LicensePanel } from '../settings/LicensePanel';
import type { TransferSendRequest, TransferSendSource } from '../transfer/TransferPanel';
import { stableGrainSeed } from '../queue/Ps3Model';
import { convertHuaweiHdr, convertHuaweiPortrait, livePhotoStylesCompatible, mergeHuaweiInspection } from '../queue/HuaweiPhotoModel';
import { HarmonyGalleryLibrary } from '../gallery/HarmonyGalleryLibrary';
import {
  GALLERY_LIBRARY_DIRECTORY,
  galleryMimeTypeForExtension,
  galleryItemPath
} from '../gallery/GalleryLibraryModel';
import type { GalleryLibraryItem } from '../gallery/GalleryLibraryModel';
import { GalleryThumbnailStore, decodeGalleryPixelMap } from '../gallery/GalleryThumbnailStore';
import type { GalleryDecodedImage, GalleryThumbnailInfo } from '../gallery/GalleryThumbnailStore';
import { galleryLongEdgeDecodeSize } from '../gallery/GalleryThumbnailModel';
import type { GallerySize, GalleryThumbnailSource } from '../gallery/GalleryThumbnailModel';

interface NativeError {
  message?: string;
  code?: number;
}

interface GalleryPhotoTile {
  item: GalleryLibraryItem;
  path: string;
}

interface GalleryPhotoInspection {
  details: NativePhotoDetails;
  classification: NativeClassificationResult;
  displayImageWidth: number;
  displayImageHeight: number;
  sourceStyles?: number;
  sourcePortrait?: boolean;
}

const TRANSPARENT_SYSTEM_BAR_COLOR: string = '#00000000';
const GALLERY_DETAIL_HDR_SETTLE_DELAY_MS: number = 260;
const GALLERY_PHOTO_HEADER_REFRESH_DELAY_MS: number = 120;
const GALLERY_HERO_PREVIEW_MAX_EDGE: number = 1920;
/** Holding the photo this long shows SDR; quicker touches stay taps and swipes. */
const GALLERY_SDR_HOLD_MS: number = 250;
/** How long an HDR photo stays current before its SDR comparison is decoded. */
const GALLERY_SDR_PREPARE_DELAY_MS: number = 600;
const GALLERY_DETAIL_BAR_HEIGHT: number = 56;
const GALLERY_DETAIL_BAR_BOTTOM_MARGIN: number = 28;
const GALLERY_DETAIL_PANEL_COLLAPSED_HEIGHT: number = 92;
const GALLERY_DETAIL_PANEL_HANDLE_HEIGHT: number = 36;
const GALLERY_DETAIL_PANEL_BOTTOM_INSET: number = GALLERY_DETAIL_BAR_BOTTOM_MARGIN;
const GALLERY_DETAIL_PANEL_TOP_CLEARANCE: number = 120;
const GALLERY_DETAIL_PANEL_CONTENT_CLEARANCE: number = 48;
const GALLERY_DETAIL_PANEL_SNAP_DRAG_THRESHOLD: number = 32;
const GALLERY_DETAIL_PANEL_FLICK_OFFSET_THRESHOLD: number = 12;
const GALLERY_DETAIL_PANEL_FLICK_VELOCITY_THRESHOLD: number = 450;
const GALLERY_DETAIL_THUMBNAIL_STRIP_HEIGHT: number = 74;
const GALLERY_DETAIL_THUMBNAIL_GAP: number = 10;
const GALLERY_THUMBNAIL_CACHE_LIMIT: number = 96;
const GALLERY_THUMBNAIL_DECODE_WIDTH: number = 200;
const GALLERY_THUMBNAIL_DECODE_HEIGHT: number = 240;

class QueueHeicCompatibleCapability implements photoAccessHelper.AssetCompatibleCapability {
  supportedHighResolution: boolean = true;
  supportedMimeType: Array<string> = ['image/heic'];
}

class OriginalPhotoSelectOptions extends photoAccessHelper.PhotoSelectOptions {
  // CURRENT is 1 in API 26. Keep the value numeric so older API runtimes can
  // ignore this extension field without resolving the API-26 enum at startup.
  preferredCompatibleMode: number = 1;
  assetCompatibleCapability: QueueHeicCompatibleCapability = new QueueHeicCompatibleCapability();
}

enum MainTab {
  Convert,
  Gallery,
  Transfer
}

type WorkspacePanel = 'options' | 'galleryOptions' | 'storage' | 'about' | 'info' | 'motion' | 'settings' | 'moving';

interface QueueAction {
  title: string;
  primary: boolean;
  action: () => void;
}

interface QueueNotice {
  text: string;
  action: string;
  callback: () => void;
}

interface SettingLine {
  title: string;
  detail: string;
  action: () => void;
}

@Entry
@Component
struct Index {
  @State private coreVersion: string = '加载中…';
  @State private operationStatus: string = '准备就绪';
  @State private settingsLoaded: boolean = false;
  @State private settingsLoading: boolean = true;
  @State private settingsSaving: boolean = false;
  @State private settingsWarning: string = '';
  @State private settingsError: string = '';
  @State private committedSettingsView: NativeSettings = cloneSettings(DEFAULT_SETTINGS);
  @State private queueItems: Array<QueueItem> = [];
  @State private selectedItemId: string = '';
  @State private visibleQueue: Array<QueueItem> = [];
  @State private activeStage: number = 0;
  @State @Watch('refreshVisibleQueue') private queueFilter: PhotoFilter = 'all';
  @State private photoOpen: boolean = false;
  @State private viewerOpen: boolean = false;
  @State private previewOriginal: boolean = false;
  @State private panel: WorkspacePanel = 'settings';
  @State private panelVisible: boolean = false;
  private movingJobs: Array<MovingPhotoJob> = [];
  private writingMovingPhotos: boolean = false;
  private editLiveFirst: boolean = false;
  @State private editorItem: PhotoPlanInput | undefined = undefined;
  @State private workspaceWidth: number = 0;
  @State private workspaceHeight: number = 0;
  @State private runIds: Array<string> = [];
  @State private importProgress: string = '';
  @State private importReport: string = '';
  @State private exportReport: string = '';
  @State private videoDuration: number = 0;
  @State private videoAudio: boolean | undefined = undefined;
  private inspectedMovie: string = '';
  private viewerItems: Array<QueueItem> = [];
  private readonly detailScroll: Scroller = new Scroller();
  @State private queueRunning: boolean = false;
  @State private queueWriting: boolean = false;
  @State private stopRequested: boolean = false;
  @State private activeItemId: string = '';
  @State private pageBusy: boolean = false;
  @State private queueLoading: boolean = true;
  @State private queueLoaded: boolean = false;
  @State private queueReady: boolean = false;
  @State private queueRecoveryRequired: boolean = false;
  @State private queueWarning: string = '';
  @State private queueError: string = '';
  @State private cacheUsage: string = '缓存占用读取中…';
  @State private cleanupRunning: boolean = false;
  @State private batchExportRunning: boolean = false;
  @State private batchExportStopRequested: boolean = false;
  @State private batchExportEntries: Array<BatchExportEntry> = [];
  @State private motionInspection: MotionPhotoInspection = emptyMotionPhotoInspection();
  @State private motionInspectionItemId: string = '';
  @State private motionInspecting: boolean = false;
  @State private motionInspectingItemId: string = '';
  @State private motionSplitResult: MotionPhotoSplitResult | undefined = undefined;
  @State private motionSplitting: boolean = false;
  @State private motionSplittingItemId: string = '';
  @State private livePhotoPairing: boolean = false;
  @State private livePhotoPairExporting: boolean = false;
  @State private livePhotoPairResult: LivePhotoPairResult | undefined = undefined;
  @State private livePhotoPairExportEntries: Array<LivePhotoExportEntry> = [];
  @State private livePhotoBundleBusy: boolean = false;
  @State private livePhotoBundleStatus: string = '';
  // LocalSend device transfer tab (TransferPanel owns the runtime).
  @State private licensesVisible: boolean = false;
  @State private transferSendRequest: TransferSendRequest = { id: 0, sources: [], label: '' };
  @State private transferPendingOffers: number = 0;
  @State private transferTab: number = 1;
  @State private transferAppVisible: boolean = true;
  private readonly transferScrollController: Scroller = new Scroller();
  @State private mainTab: MainTab = MainTab.Convert;
  private readonly mainPager: SwiperController = new SwiperController();
  private headerDragX: number = 0;
  @State private galleryDetailVisible: boolean = false;
  /** Brand ids whose private-info panel is open. Empty means every block is collapsed. */
  @State private expandedVendorBrands: string[] = [];
  @State private galleryDetailMounted: boolean = false;
  @State private galleryHeroPreloadPending: boolean = false;
  @State private galleryHeroPreloadItemId: string = '';
  @State private galleryHeroPlaceholderReady: boolean = false;
  @State private galleryHeroMetadataReady: boolean = false;
  @State private galleryHeroTransitionActive: boolean = false;
  @State private galleryHeroOpening: boolean = false;
  @State private galleryHeroBackdropOpacity: number = 0;
  @State private topInset: number = 42;
  @State private bottomInset: number = 20;
  @State private leftInset: number = 0;
  @State private rightInset: number = 0;
  private workspaceWindow?: window.Window;
  private readonly updateInsets = (): void => {
    const win: window.Window | undefined = this.workspaceWindow;
    if (!win) return;
    const system: window.AvoidArea = win.getWindowAvoidArea(window.AvoidAreaType.TYPE_SYSTEM);
    const indicator: window.AvoidArea = win.getWindowAvoidArea(window.AvoidAreaType.TYPE_NAVIGATION_INDICATOR);
    const cutout: window.AvoidArea = win.getWindowAvoidArea(window.AvoidAreaType.TYPE_CUTOUT);
    const ui: UIContext = this.getUIContext();
    this.topInset = ui.px2vp(Math.max(system.topRect.height, cutout.topRect.height));
    this.bottomInset = ui.px2vp(Math.max(system.bottomRect.height, indicator.bottomRect.height, cutout.bottomRect.height));
    this.leftInset = ui.px2vp(Math.max(system.leftRect.width, cutout.leftRect.width));
    this.rightInset = ui.px2vp(Math.max(system.rightRect.width, cutout.rightRect.width));
  };
  @State private galleryPhotoHeaderModel: string = '';
  @State private galleryPhotoHeaderMode: string = '';
  @State private galleryDisplayImageWidth: number = 0;
  @State private galleryDisplayImageHeight: number = 0;
  @State private galleryZoomScale: number = 1;
  @State private galleryPanOffsetX: number = 0;
  @State private galleryPanOffsetY: number = 0;
  @State private galleryDismissOffsetY: number = 0;
  @State private galleryViewportWidth: number = 0;
  @State private galleryViewportHeight: number = 0;
  @State private galleryInfoPanelVisible: boolean = false;
  @State private galleryChromeVisible: boolean = true;
  @State private galleryPanelHeight: number = GALLERY_DETAIL_PANEL_COLLAPSED_HEIGHT;
  @State private galleryPhotoSettingsView: NativeSettings = cloneSettings(DEFAULT_SETTINGS);
  @State private galleryPlan?: NativeOutputPlan = undefined;
  private activeProgressHandle: number = 0;
  @State private galleryPhotos: Array<GalleryPhotoTile> = [];
  @State private galleryLoadedPreviewIds: Array<string> = [];
  @State private galleryDetailLoadedImageId: string = '';
  @State private galleryHeroFallbackItemId: string = '';
  @State private galleryHeroPreviewPixelMap: image.PixelMap | undefined = undefined;
  @State private galleryHeroPreviewItemId: string = '';
  @State private galleryCachedThumbnailIds: Array<string> = [];
  @State private galleryThumbnailDecodeFailedIds: Array<string> = [];
  @State private gallerySdrCompareHolding: boolean = false;
  @State private gallerySdrCompareLocked: boolean = false;
  @State private gallerySdrCompareLoading: boolean = false;
  @State private gallerySdrCompareActive: boolean = false;
  /** Screen-size SDR decode of the current photo, shown while it is held. */
  @State private gallerySdrPixelMap: image.PixelMap | undefined = undefined;
  @State private galleryMediaCount: number = 0;
  @State private galleryLoading: boolean = true;
  @State private galleryLibraryReady: boolean = false;
  @State private galleryLoadError: string = '';
  @State private galleryImporting: boolean = false;
  @State private supportsHdsImmersiveMaterial: boolean = false;
  @State private galleryQueuePreparing: boolean = false;
  @State private galleryQueueItemId: string = '';
  @State private galleryStatus: string = '选择一张照片查看信息并开始转换';
  @State private galleryMimeType: string = '';
  @State private gallerySandboxPath: string = '';
  @State private galleryCopiedBytes: number = 0;
  @State private galleryCurrentItem: GalleryLibraryItem | undefined = undefined;
  @State private galleryDetails: NativePhotoDetails | undefined = undefined;
  @State private galleryClassification: NativeClassificationResult | undefined = undefined;
  @State private gallerySystemImageIsHdr: boolean = false;

  private queueController: QueueController | undefined = undefined;
  private queueStore: QueueStateStore | undefined = undefined;
  private queueSandbox: HarmonyQueueSandbox | undefined = undefined;
  private shareInbox: HarmonyShareInbox | undefined = undefined;
  private shareInboxUnsubscribe: (() => void) | undefined = undefined;
  private shareDrainInFlight: boolean = false;
  private shareDrainWakePending: boolean = false;
  private pageVisible: boolean = false;
  private queueRestoreStarted: boolean = false;
  private queueRestoreInFlight: boolean = false;
  private readonly settingsStore: SettingsStore = new SettingsStore();
  private readonly galleryScrollController: Scroller = new Scroller();
  private readonly queueScrollController: Scroller = new Scroller();
  private galleryLibrary: HarmonyGalleryLibrary | undefined = undefined;
  private committedSettings: NativeSettings = cloneSettings(DEFAULT_SETTINGS);
  private readonly galleryPhotoSettings: Map<string, NativeSettings> = new Map<string, NativeSettings>();
  private readonly galleryInspectionCache: Map<string, GalleryPhotoInspection> =
    new Map<string, GalleryPhotoInspection>();
  private readonly gallerySystemHdrCache: Map<string, boolean> = new Map<string, boolean>();
  private readonly galleryDecodedDimensionsCache: Map<string, Array<number>> = new Map<string, Array<number>>();
  // Bumped when a photo's size becomes known. The cache is a plain Map, and
  // with a lazy grid most sizes arrive while detail pages are already shown,
  // so the frame-size builders read this to re-layout.
  @State private galleryDimensionsVersion: number = 0;
  // Grid thumbnails live on disk (GalleryThumbnailStore); this is bumped when
  // one becomes ready for a built tile, or when a tile must fall back to its
  // original.
  @State private galleryThumbnailVersion: number = 0;
  private galleryThumbnails: GalleryThumbnailStore | undefined = undefined;
  /** Grid tiles that are built: on screen or in the preload rows. */
  private readonly galleryGridLiveIds: Set<string> = new Set<string>();
  private readonly galleryThumbnailPixelMapCache: Map<string, image.PixelMap> = new Map<string, image.PixelMap>();
  private readonly galleryHeroPreviewDecodeFailedIds: Set<string> = new Set<string>();
  private readonly galleryDetailDecodedImageIds: Set<string> = new Set<string>();
  private readonly galleryThumbnailDecodeInFlight: Set<string> = new Set<string>();
  private readonly gallerySwiperDataSource: PhotoDataSource<GalleryPhotoTile> = new PhotoDataSource<GalleryPhotoTile>();
  private readonly galleryDetailSwiperController: SwiperController = new SwiperController();
  private readonly galleryThumbnailScroller: Scroller = new Scroller();
  private inputSerial: number = 0;
  private outputSerial: number = 0;
  private motionSplitSerial: number = 0;
  private livePhotoPairSerial: number = 0;
  private galleryPinchStartScale: number = 1;
  private galleryPinchStartPanX: number = 0;
  private galleryPinchStartPanY: number = 0;
  private galleryPinchCenterX: number = 0.5;
  private galleryPinchCenterY: number = 0.5;
  private galleryPanStartX: number = 0;
  private galleryPanStartY: number = 0;
  @State private galleryInfoPanelContentHeight: number = 0;
  @State private galleryInfoPanelScrollViewportHeight: number = 0;
  private galleryPanelDragStartHeight: number = GALLERY_DETAIL_PANEL_COLLAPSED_HEIGHT;
  private galleryPanelBodyDragStartHeight: number = GALLERY_DETAIL_PANEL_COLLAPSED_HEIGHT;
  private galleryPanelBodyDragActive: boolean = false;
  private galleryPanelBodyDragVertical: boolean = false;
  private galleryPageGestureAxis: 'none' | 'horizontal' | 'vertical' = 'none';
  private galleryPagePanBlockedByPanel: boolean = false;
  private galleryPanBlockedByInfoPanel: boolean = false;
  private galleryPinchBlockedByInfoPanel: boolean = false;
  private galleryGestureAxis: 'none' | 'horizontal' | 'vertical' = 'none';
  private gallerySelectionSerial: number = 0;
  private galleryDetailSelectionUsesDelayedReveal: boolean = false;
  private galleryDetailSelectionIsSwipe: boolean = false;
  private gallerySdrPixelMapItemId: string = '';
  private gallerySdrDecodingItemId: string = '';
  private gallerySdrDecodeSerial: number = 0;
  private gallerySdrPrepareTimer: number = -1;
  private gallerySdrButtonDownAt: number = 0;
  private gallerySdrButtonTouchHadLocked: boolean = false;
  private galleryChromeToggleBlockedUntil: number = 0;
  private galleryStatusBarResetTimer: number = -1;
  private galleryStatusBarUpdate: Promise<void> = Promise.resolve();
  private galleryHeroBackdropResetTimer: number = -1;
  private galleryDetailImageRevealTimer: number = -1;
  private galleryPhotoHeaderRefreshTimer: number = -1;
  private readonly queuePhotoPickerOptions: OriginalPhotoSelectOptions = new OriginalPhotoSelectOptions();
  private readonly galleryPhotoPickerOptions: OriginalPhotoSelectOptions = new OriginalPhotoSelectOptions();
  private batchPickerActive: boolean = false;
  private batchPageShowWaiters: Array<(visible: boolean) => void> = [];
  private readonly motionInspectionCache: Map<string, MotionPhotoInspection> =
    new Map<string, MotionPhotoInspection>();
  private readonly motionSplitCache: Map<string, MotionPhotoSplitResult> =
    new Map<string, MotionPhotoSplitResult>();
  private readonly livePhotoPairCache: Map<string, LivePhotoPairResult> = new Map<string, LivePhotoPairResult>();
  private livePhotoPairExportKey: string = '';
  private livePhotoPairItemId: string = '';

  aboutToAppear(): void {
    this.pageVisible = true;
    const context = this.getUIContext().getHostContext();
    if (context) void clearInterruptedPreviews(context.cacheDir);
    void this.observeWindowInsets();
    this.updateHdsImmersiveMaterialSupport();
    this.queuePhotoPickerOptions.MIMEType = photoAccessHelper.PhotoViewMIMETypes.IMAGE_TYPE;
    this.queuePhotoPickerOptions.maxSelectNumber = 500;
    this.galleryPhotoPickerOptions.MIMEType = photoAccessHelper.PhotoViewMIMETypes.IMAGE_TYPE;
    this.galleryPhotoPickerOptions.maxSelectNumber = 200;
    this.refreshVersion();
    this.loadSettings();
    void this.loadGalleryLibrary();
    this.restoreQueueSession();
  }

  onBackPress(): boolean {
    if (this.galleryHeroPreloadPending) {
      this.galleryHeroPreloadPending = false;
      this.galleryHeroPreloadItemId = '';
      this.galleryHeroPlaceholderReady = false;
      this.galleryHeroMetadataReady = false;
      this.galleryHeroOpening = false;
      this.cancelGalleryInspection();
      this.getUIContext().animateTo({ duration: 180, curve: Curve.EaseOut }, () => {
        this.galleryHeroBackdropOpacity = 0;
      });
      return true;
    }
    if (this.viewerOpen) {
      this.closeViewer();
      return true;
    }
    if (this.compactDetail()) {
      this.leavePhoto();
      return true;
    }
    if (!this.galleryDetailVisible) {
      return this.galleryDetailMounted;
    }
    this.closeGalleryDetail();
    return true;
  }

  onPageShow(): void {
    // Returning to the foreground only reattaches the view. A stopped queue
    // requires an explicit Start/Resume click so no later native work starts
    // silently after a foreground transition.
    this.pageVisible = true;
    this.transferAppVisible = true;
    this.galleryThumbnails?.setPaused(false);
    this.ensureGalleryStatusBarVisible();
    this.attachShareInbox();
    this.attachQueueSession();
    this.requestShareInboxDrain();
    this.resolveBatchPageShowWaiters(!this.batchExportStopRequested);
  }

  onPageHide(): void {
    this.pageVisible = false;
    this.transferAppVisible = false;
    this.galleryThumbnails?.setPaused(true);
    // A system picker temporarily hides the page. Its onPageHide callback is
    // not a user stop. Once the picker has returned, leaving the page stops
    // only later batch exports; the current FD copy is allowed to settle.
    if (this.batchPickerActive) {
      return;
    }
    if (this.batchExportRunning) {
      this.batchExportStopRequested = true;
    }
    this.resolveBatchPageShowWaiters(false);
    this.detachQueueSession();
  }

  aboutToDisappear(): void {
    this.workspaceWindow?.off('avoidAreaChange', this.updateInsets);
    this.pageVisible = false;
    this.clearGalleryPhotoHeaderRefreshTimer();
    this.ensureGalleryStatusBarVisible();
    this.resetGallerySdrCompare();
    this.galleryThumbnails?.dispose();
    // Page teardown is a real departure, unlike the temporary hide caused by
    // the system picker. Finish the current copy and stop later batch items.
    if (this.batchExportRunning) {
      this.batchExportStopRequested = true;
    }
    this.resolveBatchPageShowWaiters(false);
    this.detachShareInbox();
    this.detachQueueSession();
  }

  private async loadSettings(): Promise<void> {
    this.settingsLoading = true;
    this.settingsLoaded = false;
    this.settingsWarning = '';
    this.settingsError = '';
    try {
      const context = this.getUIContext().getHostContext();
      if (context === undefined) {
        throw new Error('应用上下文不可用');
      }
      const loaded: SettingsLoadResult = await this.settingsStore.load(context);
      this.committedSettings = cloneSettings(loaded.values);
      this.committedSettingsView = cloneSettings(loaded.values);
      this.settingsWarning = loaded.warning;
      this.settingsLoaded = true;
      this.operationStatus = loaded.warning.length > 0
        ? loaded.warning
        : '设置已加载；运行中的项目使用各自的设置快照，队列记录会持久化';
    } catch (error) {
      this.settingsError = '设置加载失败：' + this.errorMessage(error);
      this.operationStatus = this.settingsError + '；请重试';
    } finally {
      this.settingsLoading = false;
    }
  }

  private openPanel(panel: WorkspacePanel): void {
    this.panel = panel;
    this.panelVisible = true;
  }

  private showOptions(item?: QueueItem, liveFirst: boolean = false): void {
    if (!this.settingsLoaded || this.settingsSaving) return;
    this.editLiveFirst = liveFirst;
    this.editorItem = item;
    this.openPanel('options');
  }

  private async applyOptions(settings: NativeSettings, live: AppleLivePhotoMode | undefined,
    follow: boolean): Promise<void> {
    if (this.settingsSaving) return;
    const item: PhotoPlanInput | undefined = this.editorItem;
    this.settingsSaving = true;
    try {
      const snapshot: NativeSettings = normalizeSettings(settings);
      if (item === undefined) {
        await this.settingsStore.save(snapshot);
        this.committedSettings = cloneSettings(snapshot);
        this.committedSettingsView = cloneSettings(snapshot);
        this.settingsError = '';
        this.settingsWarning = '';
        this.panelVisible = false;
        this.toast('已更新默认输出');
      } else if (this.panel === 'galleryOptions') {
        if (this.galleryCurrentItem?.id !== item.id) throw new Error('请重新打开当前照片');
        if (follow) this.galleryPhotoSettings.delete(item.id);
        else this.galleryPhotoSettings.set(item.id, cloneSettings(snapshot));
        this.galleryPhotoSettingsView = photoSettings(item, follow ? this.committedSettings : snapshot);
        this.panelVisible = false;
        this.toast(follow ? '已恢复跟随默认' : '已应用到这张照片');
        void this.refreshGalleryPlan();
      } else {
        const controller: QueueController = this.getController();
        if (this.queueRunning || !this.queueReady || this.pageBusy || this.cleanupRunning) {
          throw new Error('当前有任务运行中，请稍后再试');
        }
        controller.setPhotoOptions(item.id, follow ? undefined : this.modeSnapshotForSettings(snapshot), live);
        await controller.persist();
        this.panelVisible = false;
        if (item.result !== undefined) {
          this.previewOriginal = false;
          void this.runPhotos([item.id], true);
        } else {
          this.toast(follow && !live ? '已恢复跟随默认' : '已应用到这张照片');
        }
      }
    } finally {
      this.settingsSaving = false;
    }
  }

  private toast(message: string): void {
    this.getUIContext().getPromptAction().showToast({ message: message, duration: 2500 });
  }

  private async restoreQueueSession(): Promise<void> {
    if (this.queueRestoreInFlight || this.queueRestoreStarted) {
      return;
    }
    if (this.queueController !== undefined &&
      (this.queueController.isRunning || this.queueController.isPersistenceBusy)) {
      this.operationStatus = '队列或记录保存正在进行，暂不能重试读取';
      return;
    }
    this.queueRestoreInFlight = true;
    this.queueLoading = true;
    this.queueRecoveryRequired = false;
    this.queueWarning = '';
    this.queueError = '';
    try {
      const context = this.getUIContext().getHostContext();
      if (context === undefined) {
        throw new Error('应用上下文不可用');
      }
      const root: string = context.filesDir;
      this.shareInbox = getHarmonyShareInbox(root);
      this.attachShareInbox();
      this.shareDrainWakePending = true;
      this.queueStore = new QueueStateStore(root, new HarmonyQueueStorage());
      this.queueSandbox = new HarmonyQueueSandbox(root);
      const loaded: QueueStoreLoadResult = await this.queueStore.load();
      if (loaded.corrupt || loaded.snapshot === undefined) {
        this.queueRecoveryRequired = true;
        this.queueLoaded = false;
        this.queueReady = false;
        this.queueWarning = loaded.warning.length > 0
          ? loaded.warning
          : '队列记录无法安全读取；请使用安全恢复入口备份后新建队列';
        this.operationStatus = this.queueWarning;
        return;
      }

      const pathStates: Map<string, QueuePathStatus> = new Map<string, QueuePathStatus>();
      for (const item of loaded.snapshot.items) {
        for (const path of item.ownedPaths) {
          if (!pathStates.has(path)) {
            pathStates.set(path, await this.queueSandbox.status(path));
          }
        }
      }
      const probe: QueuePathProbe = {
        status: (path: string): QueuePathStatus => {
          const state: QueuePathStatus | undefined = pathStates.get(path);
          return state === undefined ? 'unsafe' : state;
        }
      };
      const restored = restoreQueueSnapshot(loaded.snapshot, probe);
      const controller: QueueController = this.getController();
      await controller.restore(restored.snapshot);
      this.queueLoaded = true;
      // Do not expose start/import/cleanup until the normalized recovery
      // snapshot has been written successfully.
      this.queueReady = false;
      this.queueRecoveryRequired = false;
      const warnings: Array<string> = [];
      if (loaded.warning.length > 0) {
        warnings.push(loaded.warning);
      }
      for (const warning of restored.warnings) {
        warnings.push(warning);
      }
      this.queueWarning = warnings.join('；');
      this.syncQueue();
      if (this.pageVisible) {
        this.attachQueueSession();
      }
      try {
        // Persist recovery state changes such as interrupted/running and
        // missing-result transitions before allowing a new run.
        await controller.persist();
        this.queueReady = true;
      } catch (error) {
        this.queueError = '恢复后的队列记录保存失败：' + this.errorMessage(error) + '；请重试保存';
      }
      await this.refreshCacheUsage();
      if (this.queueWarning.length > 0) {
        this.operationStatus = this.queueWarning;
      } else if (this.queueError.length === 0) {
        this.operationStatus = '队列已恢复；重启会保留项目，转换仍需前台手动开始';
      }
      if (this.queueReady) this.shareDrainWakePending = true;
      this.queueRestoreStarted = true;
    } catch (error) {
      this.queueLoaded = false;
      this.queueReady = false;
      this.queueRecoveryRequired = true;
      this.queueError = '队列恢复失败：' + this.errorMessage(error);
      this.queueWarning = this.queueError + '；未执行沙盒清理';
      this.operationStatus = this.queueWarning;
      this.queueRestoreStarted = false;
    } finally {
      this.queueLoading = false;
      this.queueRestoreInFlight = false;
      this.syncQueue();
    }
  }

  private async recoverQueueRecord(): Promise<void> {
    if (!this.queueRecoveryRequired || this.queueLoading || this.cleanupRunning ||
      this.queueStore === undefined || this.pageBusy) {
      return;
    }
    if (this.queueController !== undefined && this.queueController.isRunning) {
      this.operationStatus = '队列仍在运行，暂不能恢复记录';
      return;
    }
    this.pageBusy = true;
    try {
      const backups: Array<string> = await this.queueStore.quarantine();
      const empty: QueuePersistenceSnapshot = emptyQueueSnapshot();
      await this.queueStore.save(empty);
      const controller: QueueController = this.getController();
      await controller.restore(empty);
      this.queueLoaded = true;
      this.queueReady = true;
      this.queueRecoveryRequired = false;
      this.queueRestoreStarted = true;
      this.queueWarning = '原队列记录已备份：' + backups.join('、') + '；已新建空队列';
      this.queueError = '';
      this.shareDrainWakePending = true;
      this.attachQueueSession();
      this.operationStatus = '已安全备份损坏记录并新建空队列';
      await this.refreshCacheUsage();
    } catch (error) {
      this.queueError = '安全恢复失败：' + this.errorMessage(error) + '；原记录仍保留';
      this.operationStatus = this.queueError;
    } finally {
      this.pageBusy = false;
      this.syncQueue();
    }
  }

  private async retryQueuePersistence(): Promise<void> {
    const controller: QueueController | undefined = this.queueController;
    if (controller === undefined || !this.queueLoaded || this.queueLoading ||
      this.queueRecoveryRequired || this.pageBusy) {
      return;
    }
    this.pageBusy = true;
    try {
      await controller.retryPersistence();
      if (this.batchExportEntries.some((entry: BatchExportEntry): boolean => entry.status === 'journal-failed')) {
        this.batchExportEntries = reconcileBatchExport(this.batchExportEntries, controller.items());
        this.exportReport = batchExportNotice(this.batchExportEntries);
      }
      this.queueReady = true;
      this.queueError = '';
      this.operationStatus = '队列记录已保存；可以继续前台操作';
    } catch (error) {
      this.queueError = '队列记录重试保存失败：' + this.errorMessage(error);
      this.operationStatus = this.queueError;
    } finally {
      this.pageBusy = false;
      this.syncQueue();
    }
  }

  private async refreshCacheUsage(): Promise<void> {
    const sandbox: HarmonyQueueSandbox | undefined = this.queueSandbox;
    if (sandbox === undefined) {
      this.cacheUsage = '沙盒尚未加载';
      return;
    }
    try {
      const usage = await sandbox.usage();
      this.cacheUsage = '沙盒占用：' + String(usage.inputBytes + usage.outputBytes) +
        ' 字节（输入 ' + String(usage.inputFiles) + '，输出 ' + String(usage.outputFiles) + '）';
    } catch (error) {
      this.cacheUsage = '沙盒占用读取失败：' + this.errorMessage(error);
    }
  }

  private queueHasBlockingOperation(controller: QueueController): boolean {
    if (controller.isRunning || controller.activeItemId.length > 0 || controller.isPersistenceBusy) {
      return true;
    }
    return controller.items().some((item: QueueItem): boolean => item.externalBusy);
  }

  private queuePersistenceFailed(): boolean {
    return this.queueController !== undefined && this.queueController.hasPersistenceError;
  }

  private async cleanupOrphanFiles(): Promise<void> {
    const sandbox: HarmonyQueueSandbox | undefined = this.queueSandbox;
    const controller: QueueController | undefined = this.queueController;
    if (!this.queueLoaded || !this.queueReady || this.queueLoading || this.queueRecoveryRequired ||
      sandbox === undefined || controller === undefined || this.pageBusy || this.cleanupRunning) {
      return;
    }
    if (this.settingsSaving || this.queueHasBlockingOperation(controller)) {
      this.operationStatus = '有设置保存、文件操作、转换或队列保存正在进行，暂不能清理沙盒';
      return;
    }
    this.pageBusy = true;
    this.cleanupRunning = true;
    try {
      const referenced: Set<string> = new Set<string>();
      for (const item of controller.items()) {
        for (const path of item.ownedPaths) {
          referenced.add(path);
        }
      }
      if (this.shareInbox !== undefined) {
        for (const incoming of await this.shareInbox.pending()) {
          if (incoming.inputPath.length > 0) referenced.add(incoming.inputPath);
        }
      }
      const report = await sandbox.cleanupOrphans(referenced, this.queueHasBlockingOperation(controller));
      this.operationStatus = '已清理未引用沙盒文件：' + String(report.deletedPaths.length) +
        ' 个，共 ' + String(report.deletedBytes) + ' 字节';
      await this.refreshCacheUsage();
    } catch (error) {
      this.operationStatus = '清理沙盒失败：' + this.errorMessage(error) + '；可在无操作时重试';
      await this.refreshCacheUsage();
    } finally {
      this.cleanupRunning = false;
      this.pageBusy = false;
      this.syncQueue();
    }
  }

  private attachQueueSession(): void {
    if (!this.queueLoaded || this.queueController === undefined) {
      return;
    }
    const controller: QueueController = this.queueController;
    controller.attach((): void => this.syncQueue());
    this.syncQueue();
  }

  private attachShareInbox(): void {
    if (this.shareInbox === undefined || this.shareInboxUnsubscribe !== undefined) return;
    this.shareInboxUnsubscribe = this.shareInbox.subscribe((): void => this.requestShareInboxDrain());
  }

  private detachShareInbox(): void {
    if (this.shareInboxUnsubscribe !== undefined) {
      this.shareInboxUnsubscribe();
      this.shareInboxUnsubscribe = undefined;
    }
  }

  private requestShareInboxDrain(): void {
    this.shareDrainWakePending = true;
    this.scheduleShareInboxDrain();
  }

  private scheduleShareInboxDrain(): void {
    const controller: QueueController | undefined = this.queueController;
    if (!this.shareDrainWakePending || this.shareInbox === undefined || !this.pageVisible ||
      !this.queueLoaded || !this.queueReady || this.queueRecoveryRequired || this.queueLoading ||
      this.pageBusy || this.queueRunning || this.cleanupRunning || this.batchExportRunning ||
      this.settingsSaving || (controller !== undefined && controller.hasPersistenceError) ||
      this.shareDrainInFlight) {
      return;
    }
    this.shareDrainWakePending = false;
    void this.drainShareInbox();
  }

  private async drainShareInbox(): Promise<void> {
    const inbox: HarmonyShareInbox | undefined = this.shareInbox;
    if (inbox === undefined || this.shareDrainInFlight || !this.queueReady || this.queueRecoveryRequired) {
      this.shareDrainWakePending = true;
      return;
    }
    this.shareDrainInFlight = true;
    this.pageBusy = true;
    try {
      const controller: QueueController = this.getController();
      const incomingItems: Array<ShareInboxItem> = await inbox.pending();
      let imported: number = 0;
      let failed: number = 0;
      for (const incoming of incomingItems) {
        const alreadyQueued: QueueItem | undefined = controller.items().find((item: QueueItem): boolean =>
          item.sourceToken === incoming.id ||
          (incoming.inputPath.length > 0 && item.inputPath === incoming.inputPath));
        if (alreadyQueued !== undefined) {
          // The queue journal wins after a crash between its commit and inbox
          // removal. The file is already queue-owned, so forget metadata only.
          // Re-check durable queue ownership before dropping the inbox row;
          // an in-memory item after a failed journal write is not a handoff.
          await persistQueueBeforeInboxRemoval(
            async (): Promise<void> => controller.persist(),
            async (): Promise<void> => inbox.remove(incoming.id)
          );
          continue;
        }
        const ready: boolean = incoming.status === 'ready' && incoming.inputPath.length > 0;
        const queued: QueueItem = controller.add({
          displayName: incoming.displayName,
          // Once copied, the owned sandbox path is the durable source identity;
          // only failed copies retain the temporary external share URI for retry.
          sourceUri: ready ? incoming.inputPath : incoming.sourceUri,
          sourceKind: 'share',
          sourceToken: incoming.id,
          inputPath: ready ? incoming.inputPath : undefined
        });
        if (this.selectedItemId.length === 0) this.selectQueueItem(queued.id);
        controller.beginExternal(queued.id);
        try {
          if (!ready && incoming.inputPath.length > 0) {
            controller.registerOwnedPath(queued.id, incoming.inputPath);
          }
          // Persist queue ownership before Rust inspection or removing the
          // inbox row. Failed queue saves leave the staged copy retryable.
          try {
            await persistQueueBeforeInboxRemoval(
              async (): Promise<void> => controller.persist(),
              async (): Promise<void> => inbox.remove(incoming.id)
            );
          } catch (error) {
            if (controller.hasPersistenceError || error instanceof QueuePersistenceError) {
              throw new Error(this.errorMessage(error));
            }
            // A later startup reconciles by sourceToken/path without unlinking.
          }
          if (!ready) {
            controller.markPreparationFailed(queued.id, incoming.errorMessage.length > 0
              ? incoming.errorMessage
              : '分享导入未完成，请重新分享图片或在应用内重新选择照片。');
            failed += 1;
          } else {
            const details: NativePhotoDetails = await this.inspectNativePhoto(incoming.inputPath);
            if (!details.success) throw new Error(this.display(details.errorMessage));
            const classification: NativeClassificationResult =
              await xdremuxNative.classify(incoming.inputPath) as NativeClassificationResult;
            controller.setPrepared(queued.id, incoming.inputPath, details, classification);
            imported += 1;
          }
          await controller.persist();
        } catch (error) {
          if (controller.hasPersistenceError || error instanceof QueuePersistenceError) {
            throw new Error(this.errorMessage(error));
          }
          controller.markPreparationFailed(queued.id, this.errorMessage(error));
          failed += 1;
          await controller.persist();
        } finally {
          controller.endExternal(queued.id);
        }
      }
      const notice: string = await inbox.takeNotice();
      if (incomingItems.length > 0) {
        this.operationStatus = '系统分享已加入队列：成功 ' + String(imported) + '，失败 ' + String(failed) +
          '；失败项目可重试或删除';
      } else if (notice.length > 0) {
        this.operationStatus = notice;
      }
      this.syncQueue();
      await this.refreshCacheUsage();
    } catch (error) {
      this.operationStatus = '系统分享暂未加入队列：' + this.errorMessage(error) +
        '；可以重新分享，或在应用内重新选择照片';
      if (this.queueController?.hasPersistenceError !== true) this.shareDrainWakePending = false;
    } finally {
      this.pageBusy = false;
      this.shareDrainInFlight = false;
      this.syncQueue();
      this.scheduleShareInboxDrain();
    }
  }

  private detachQueueSession(): void {
    // The active Promise still owns its native progress handle until it
    // settles; detach only stops later queued work and UI polling.
    if (this.queueController !== undefined) {
      this.queueController.detach();
    }
  }

  private getController(): QueueController {
    if (this.queueController === undefined) {
      this.queueController = new QueueController({
        captureMode: (): QueueModeSnapshot => this.modeSnapshot(),
        prepare: (item: QueueItem): Promise<QueuePrepared> => this.prepareQueueItem(item),
        execute: (
          item: QueueItem,
          mode: QueueModeSnapshot,
          reportProgress: (progress: NativeProgress) => void
        ): Promise<QueueResult> => this.executeQueueItem(item, mode, reportProgress),
        cleanup: (item: QueueItem): Promise<void> => this.cleanupQueueItem(item),
        cancelActive: (_itemId: string): void => this.cancelActiveConversion(),
        persistence: async (snapshot: QueuePersistenceSnapshot): Promise<void> => {
          if (this.queueStore === undefined) {
            throw new Error('队列存储尚未加载');
          }
          await this.queueStore.save(snapshot);
        },
        errorMessage: (error: Object): string => this.errorMessage(error)
      });
    }
    return this.queueController;
  }

  private syncQueue(): void {
    const controller: QueueController | undefined = this.queueController;
    if (controller === undefined) {
      return;
    }
    this.queueItems = controller.items();
    this.queueRunning = controller.isRunning;
    this.queueWriting = controller.isPersistenceBusy;
    this.stopRequested = controller.isStopRequested;
    this.activeItemId = controller.activeItemId;
    this.activeStage = controller.get(this.activeItemId)?.progress.stage ?? 0;
    this.refreshVisibleQueue();
    if (controller.hasPersistenceError) {
      this.queueReady = false;
      if (this.queueError.length === 0) {
        this.queueError = '队列记录保存失败，请重试保存';
      }
    }
    if (this.selectedItemId.length === 0 ||
      this.queueItems.find((item: QueueItem): boolean => item.id === this.selectedItemId) === undefined) {
      this.selectedItemId = this.visibleQueue[0]?.id ?? '';
      this.previewOriginal = false;
    }
    const validMotionKeys: Set<string> = new Set<string>();
    for (const item of this.queueItems) {
      if (item.inputPath.length > 0) {
        validMotionKeys.add(this.motionCacheKey(item));
      }
    }
    for (const key of this.motionInspectionCache.keys()) {
      if (!validMotionKeys.has(key)) {
        this.motionInspectionCache.delete(key);
      }
    }
    for (const key of this.motionSplitCache.keys()) {
      if (!validMotionKeys.has(key)) {
        this.motionSplitCache.delete(key);
      }
    }
    const validPairKeys: Set<string> = new Set<string>();
    for (const item of this.queueItems) {
      const pairKey: string = this.livePhotoPairCacheKey(item);
      if (pairKey.length > 0) validPairKeys.add(pairKey);
    }
    for (const key of this.livePhotoPairCache.keys()) {
      if (!validPairKeys.has(key)) this.livePhotoPairCache.delete(key);
    }
    this.syncMotionSelection();
    if (this.photoOpen || this.splitLayout()) this.refreshVideoDetails();
    void this.refreshSelectedPhotoCapabilities();
    this.scheduleShareInboxDrain();
  }

  private readonly capabilityRefreshKeys: Set<string> = new Set<string>();

  private async refreshSelectedPhotoCapabilities(): Promise<void> {
    const item: QueueItem | undefined = this.selectedItem();
    if (item === undefined || item.inputPath.length === 0 || !this.queueReady ||
      this.queueRunning || this.pageBusy || item.externalBusy ||
      item.details?.huaweiPortraitReady !== undefined) return;
    const key: string = this.motionCacheKey(item);
    if (this.capabilityRefreshKeys.has(key)) return;
    this.capabilityRefreshKeys.add(key);
    try {
      const details: NativePhotoDetails = await this.inspectNativePhoto(item.inputPath);
      const controller: QueueController = this.getController();
      if (controller.get(item.id)?.inputPath !== item.inputPath) return;
      controller.updatePhotoDetails(item.id, item.inputPath, details);
      await controller.persist();
    } catch (error) {
      console.warn('Queue capability refresh failed: ' + this.errorMessage(error));
    }
  }

  private selectedItem(): QueueItem | undefined {
    return this.queueItems.find((item: QueueItem): boolean => item.id === this.selectedItemId);
  }

  private motionCacheKey(item: QueueItem): string {
    return item.id + '\u0000' + item.inputPath;
  }

  private livePhotoPairCacheKey(item: QueueItem): string {
    const result: QueueResult | undefined = item.result;
    if (item.inputPath.length === 0 || result === undefined || result.modeKey !== 'apple' ||
      result.sourceInputPath !== item.inputPath ||
      (!result.outputPath.endsWith('.heic') && !result.outputPath.endsWith('.pvt.zip'))) {
      return '';
    }
    return item.id + '\u0000' + item.inputPath + '\u0000' + result.outputPath;
  }

  private syncMotionSelection(): void {
    const item: QueueItem | undefined = this.selectedItem();
    const pairKey: string = item === undefined ? '' : this.livePhotoPairCacheKey(item);
    if (this.livePhotoPairExportKey !== pairKey) {
      this.livePhotoPairExportKey = pairKey;
      this.livePhotoPairExportEntries = [];
      this.livePhotoBundleStatus = '';
    }
    this.livePhotoPairResult = pairKey.length === 0 ? undefined : this.livePhotoPairCache.get(pairKey);
    if (item === undefined || item.inputPath.length === 0) {
      if (this.motionInspectionItemId.length !== 0 || this.motionInspection.inputPath.length !== 0) {
        this.motionInspectionItemId = item === undefined ? '' : item.id;
        this.motionInspection = emptyMotionPhotoInspection();
      }
      this.motionSplitResult = undefined;
      return;
    }
    if (this.motionInspectionItemId === item.id && this.motionInspection.inputPath === item.inputPath) {
      return;
    }
    const cached: MotionPhotoInspection | undefined = this.motionInspectionCache.get(this.motionCacheKey(item));
    const splitCached: MotionPhotoSplitResult | undefined = this.motionSplitCache.get(this.motionCacheKey(item));
    this.motionInspectionItemId = item.id;
    this.motionInspection = cached === undefined
      ? { inputPath: item.inputPath, state: 'unidentified', message: '尚未识别当前输入' }
      : cached;
    this.motionSplitResult = splitCached;
  }

  private selectQueueItem(id: string): void {
    if (this.selectedItemId !== id) {
      this.previewOriginal = false;
    }
    this.selectedItemId = id;
    if ((this.photoOpen || this.splitLayout()) && !this.viewerOpen && this.selectedItem()) {
      this.detailScroll.scrollEdge(Edge.Top);
    }
    this.syncMotionSelection();
    if (this.photoOpen || this.splitLayout()) this.refreshVideoDetails();
    void this.refreshSelectedPhotoCapabilities();
  }

  private motionInspectButtonLabel(): string {
    if (!this.motionInspecting) {
      return '识别当前沙盒输入';
    }
    return this.motionInspectingItemId === this.selectedItemId
      ? '识别中…'
      : '识别中：另一个项目';
  }

  private motionSplitButtonLabel(): string {
    if (!this.motionSplitting) {
      return this.motionSplitResult === undefined ? '拆分 Motion Photo 资源' : '重新拆分 Motion Photo 资源';
    }
    return this.motionSplittingItemId === this.selectedItemId ? '拆分中…' : '拆分中：另一个项目';
  }

  private canMakeLivePhotoPair(): boolean {
    const item: QueueItem | undefined = this.selectedItem();
    return item !== undefined && this.livePhotoPairCacheKey(item).length > 0 &&
      item.result !== undefined && livePhotoStylesCompatible(item.result) &&
      this.motionInspection.state === 'motion' && this.motionInspection.inputPath === item.inputPath &&
      this.motionInspection.report !== undefined;
  }

  private livePhotoPairButtonLabel(): string {
    if (this.livePhotoPairing) {
      return this.livePhotoPairItemId === this.selectedItemId ? 'Live Photo 配对中…' : 'Live Photo 配对中：另一个项目';
    }
    return this.livePhotoPairResult === undefined ? '生成 Live Photo 配对文件' : '重新生成 Live Photo 配对文件';
  }

  private livePhotoExportStatusLabel(entry: LivePhotoExportEntry): string {
    if (entry.status === 'succeeded') return entry.label + '：已写入 ' + entry.targetUri;
    if (entry.status === 'failed') return entry.label + '：写入失败：' + entry.errorMessage;
    return entry.label + '：尚未写入';
  }

  private livePhotoExportSummaryText(): string {
    const summary = summarizeLivePhotoExport(this.livePhotoPairExportEntries);
    return '成对文件写入：' + String(summary.succeeded) + ' / ' + String(summary.total) +
      '；失败 ' + String(summary.failed) + '；待处理 ' + String(summary.waiting);
  }

  private motionSplitAsset(kind: 'still' | 'video' | 'primary'): MotionPhotoSplitAsset | undefined {
    if (this.motionSplitResult === undefined) {
      return undefined;
    }
    return this.motionSplitResult.assets.find((asset: MotionPhotoSplitAsset): boolean => asset.kind === kind);
  }

  private motionSplitAssetDescription(kind: 'still' | 'video' | 'primary'): string {
    const asset: MotionPhotoSplitAsset | undefined = this.motionSplitAsset(kind);
    return asset === undefined ? '' : asset.label + ' · ' + asset.fileName + ' · ' + String(asset.size) + ' 字节';
  }

  private selectedItemRequired(): QueueItem {
    const item: QueueItem | undefined = this.selectedItem();
    if (item === undefined) {
      // The details builder can be evaluated during the frame in which the
      // last item is removed. Return a safe empty value instead of throwing
      // while the parent conditional is being reconciled.
      return {
        id: '',
        revision: 0,
        displayName: '',
        sourceUri: '',
        inputPath: '',
        status: 'failed',
        attemptStatus: 'idle',
        externalBusy: false,
        progress: { stage: 0, current: 0, total: 0 },
        exportedUri: '',
        errorMessage: '',
        lastAttemptModeKey: '',
        lastAttemptModeLabel: '',
        cleanupStatus: 'none',
        cleanupErrorMessage: '',
        ownedPaths: []
      };
    }
    return item;
  }

  private async refreshVersion(): Promise<void> {
    this.pageBusy = true;
    this.operationStatus = '正在异步读取 Rust 核心版本…';
    try {
      this.coreVersion = await xdremuxNative.version();
      this.operationStatus = 'Rust 核心已加载；队列记录会在关键状态变化时保存';
    } catch (error) {
      this.coreVersion = '不可用';
      this.operationStatus = '读取核心版本失败：' + this.errorMessage(error);
    } finally {
      this.pageBusy = false;
    }
  }

  private async chooseMatchingMovie(name: string, movies: Array<string>): Promise<string | undefined> {
    if (movies.length <= 1) return movies[0];
    for (let offset: number = 0; offset < movies.length; offset += 5) {
      const page: Array<string> = movies.slice(offset, offset + 5);
      const buttons: Array<promptAction.Button> = page.map((uri: string, i: number): promptAction.Button => {
        const parent: string = this.parentDirectory(uri);
        return { text: String(offset + i + 1) + ' · ' + this.displayNameFromUri(parent, i) + '/' +
          this.displayNameFromUri(uri, i), color: $r('sys.color.font_primary') };
      });
      if (offset + 5 < movies.length) buttons.push({ text: '更多视频', color: $r('sys.color.font_emphasize') });
      try {
        const menu: promptAction.ActionMenuOptions = {
          title: '为 ' + name + ' 选择同名视频', buttons: [buttons[0]]
        };
        for (const button of buttons.slice(1)) menu.buttons.push(button);
        const chosen = await this.getUIContext().getPromptAction().showActionMenu(menu);
        if (chosen.index < page.length) return page[chosen.index];
      } catch (_error) {
        return undefined;
      }
    }
    return undefined;
  }

  private async chooseAndImport(
    usePhotoLibraryPicker: boolean = true,
    allowReselectSelectedShare: boolean = false
  ): Promise<void> {
    if (!this.queueLoaded || !this.queueReady || this.queueLoading || this.queueRecoveryRequired) {
      this.operationStatus = this.queueRecoveryRequired
        ? '队列记录需要安全恢复，暂不能加入照片'
        : '队列记录加载中，暂不能加入照片';
      return;
    }
    if (!this.settingsLoaded || this.pageBusy || this.queueRunning) {
      if (!this.settingsLoaded) {
        this.operationStatus = '设置尚未加载完成，暂不能加入队列';
      }
      return;
    }
    const existingController: QueueController | undefined = this.queueController;
    if (existingController !== undefined && existingController.hasPersistenceError) {
      this.operationStatus = '队列记录保存失败，请先重试保存';
      return;
    }
    const selectedBeforePicker: QueueItem | undefined = this.selectedItem();
    const reselectingShare: boolean = allowReselectSelectedShare && selectedBeforePicker !== undefined &&
      selectedBeforePicker.sourceKind === 'share' && selectedBeforePicker.status === 'failed' &&
      selectedBeforePicker.inputPath.length === 0;
    const reselectTargetId: string = reselectingShare && selectedBeforePicker !== undefined
      ? selectedBeforePicker.id
      : '';
    this.pageBusy = true;
    this.operationStatus = reselectingShare || !usePhotoLibraryPicker
      ? '正在打开系统文件选择器…'
      : '正在打开图库选择器…';
    try {
      const context = this.getUIContext().getHostContext();
      if (context === undefined) {
        throw new Error('应用上下文不可用');
      }
      let selected: Array<string> = [];
      if (reselectingShare || !usePhotoLibraryPicker) {
        const options: picker.DocumentSelectOptions = new picker.DocumentSelectOptions();
        options.fileSuffixFilters = reselectingShare ? ['照片|.heic,.heif,.jpg,.jpeg,.png'] :
          ['照片、实况视频与压缩包|.heic,.heif,.jpg,.jpeg,.png,.mov,.mp4,.zip'];
        options.maxSelectNumber = reselectingShare ? 1 : 500;
        const documentPicker: picker.DocumentViewPicker = new picker.DocumentViewPicker(context);
        selected = await documentPicker.select(options);
      } else {
        // API 26's original-format preference belongs to queue imports only.
        // Every selected URI is copied into the queue sandbox before Rust sees it.
        const photoPicker: photoAccessHelper.PhotoViewPicker = new photoAccessHelper.PhotoViewPicker();
        const selection: photoAccessHelper.PhotoSelectResult =
          await photoPicker.select(this.queuePhotoPickerOptions);
        selected = selection.photoUris;
      }
      if (selected.length === 0) {
        this.operationStatus = '未选择照片';
        return;
      }

      if (reselectingShare && reselectTargetId.length > 0) {
        await this.reselectFailedShare(reselectTargetId, selected[0]);
        return;
      }

      const selection: ImportSelection = groupPickedFiles(selected);
      const importUris: Array<string> = selection.photos;
      let paired: number = 0;
      let matched: number = 0;
      let zipErrorMessage: string = '';
      this.importReport = '';
      this.exportReport = '';
      this.queueFilter = 'all';
      let imported: number = 0;
      let failedPairs: number = 0;
      let failed: number = 0;
      const controller: QueueController = this.getController();
      for (let index: number = 0; index < importUris.length; index += 1) {
        this.importProgress = '正在读取 ' + String(index + 1) + ' / ' + String(importUris.length);
        const sourceUri: string = importUris[index];
        const displayName: string = this.displayNameFromUri(sourceUri, index);
        if (isLivePhotoZipName(displayName)) {
          this.operationStatus = '正在解包实况 .pvt.zip（' + String(index + 1) + ' / ' +
            String(importUris.length) + '）…';
          try {
            const added: QueueItem = await this.importPvtZipUriToQueue(sourceUri, displayName, controller);
            if (added.status === 'failed') {
              failed += 1;
            } else {
              if (hasLivePair(added)) paired += 1;
              else if (added.appleLivePairError) failedPairs += 1;
              imported += 1;
            }
          } catch (zipError) {
            if (controller.hasPersistenceError || zipError instanceof QueuePersistenceError) {
              throw new Error('队列记录保存失败：' + this.errorMessage(zipError));
            }
            failed += 1;
            zipErrorMessage = this.errorMessage(zipError);
          }
          continue;
        }
        const candidates: Array<string> = selection.movies.get(fileStem(displayName)) ?? [];
        const pairedMovUri: string | undefined = await this.chooseMatchingMovie(displayName, candidates);
        const input: QueueItemInput = {
          displayName: displayName,
          sourceUri: sourceUri
        };
        const added: QueueItem = controller.add(input);
        if (this.selectedItemId.length === 0) {
          this.selectQueueItem(added.id);
        }
        controller.beginExternal(added.id);
        try {
          // Lock and source ownership are journaled before opening the URI.
          await controller.persist();
          this.operationStatus = '正在准备第 ' + String(index + 1) + ' / ' +
            String(importUris.length) + ' 个文件…';
          const prepared: QueuePrepared = await this.prepareQueueItem(added);
          controller.setPrepared(added.id, prepared.inputPath, prepared.details, prepared.classification);
          const stylesLevel: number = await this.detectInputStylesLevel(prepared.inputPath, prepared.details);
          controller.updateSourceTraits(added.id, stylesLevel, prepared.details.applePortrait === true);
          if (pairedMovUri !== undefined) {
            await this.attachMovieSourceToQueueItem(controller, added.id, prepared.inputPath, pairedMovUri);
            if (controller.get(added.id)?.appleLiveMoviePath) {
              candidates.splice(candidates.indexOf(pairedMovUri), 1);
              paired += 1;
              matched += 1;
            }
          } else if (candidates.length > 1) {
            controller.setAppleLivePair(added.id, { pairError: '同名视频未选择，请重新配对或选择仅用静帧' });
          }
          await controller.persist();
          imported += 1;
        } catch (error) {
          // A journal failure is a session-wide durability fault. Do not turn
          // it into an ordinary per-file preparation failure or continue
          // importing the remaining picker selection after the checkpoint is
          // known to be unavailable.
          if (controller.hasPersistenceError || error instanceof QueuePersistenceError) {
            throw new Error('队列记录保存失败：' + this.errorMessage(error));
          }
          controller.markPreparationFailed(added.id, this.errorMessage(error));
          failed += 1;
        } finally {
          controller.endExternal(added.id);
        }
      }
      const unmatched: number = selection.movieCount - matched;
      this.importReport = '已导入 ' + String(imported) + ' 张' +
        (paired > 0 ? '，含 ' + String(paired) + ' 组实况' : '') +
        (unmatched > 0 ? '，另有 ' + String(unmatched) + ' 段视频未配对' : '') +
        (failedPairs > 0 ? '，' + String(failedPairs) + ' 组压缩包需要重新配对' : '') +
        (failed > 0 ? '，' + String(failed) + ' 张读取失败' : '') +
        (zipErrorMessage.length > 0 ? ' · ' + zipErrorMessage : '');
      this.operationStatus = this.importReport;
      if (unmatched === 0 && failedPairs === 0 && failed === 0) {
        this.toast(this.importReport);
        this.importReport = '';
      }
    } catch (error) {
      this.operationStatus = '导入失败：' + this.errorMessage(error);
      this.importReport = this.operationStatus;
    } finally {
      this.importProgress = '';
      this.pageBusy = false;
      this.syncQueue();
    }
  }

  private async reselectFailedShare(itemId: string, sourceUri: string): Promise<void> {
    const controller: QueueController = this.getController();
    const item: QueueItem | undefined = controller.get(itemId);
    if (item === undefined) {
      throw new Error('原分享项目已不存在，请重新选择图片并加入新队列项目');
    }
    controller.beginExternal(itemId);
    try {
      controller.replaceFailedShareSource(itemId, sourceUri);
      await controller.persist();
      const updated: QueueItem | undefined = controller.get(itemId);
      if (updated === undefined) throw new Error('重新选择的队列项目已不存在');
      const prepared: QueuePrepared = await this.prepareQueueItem(updated, true);
      controller.setPrepared(itemId, prepared.inputPath, prepared.details, prepared.classification);
      const styles: number = await this.detectInputStylesLevel(prepared.inputPath, prepared.details);
      controller.updateSourceTraits(itemId, styles, prepared.details.applePortrait === true);
      await controller.persist();
      this.operationStatus = '已重新选择并准备图片；原队列项目已恢复，可开始处理';
    } catch (error) {
      if (controller.hasPersistenceError || error instanceof QueuePersistenceError) {
        throw new Error('队列记录保存失败：' + this.errorMessage(error));
      }
      controller.markPreparationFailed(itemId, this.errorMessage(error));
      await controller.persist();
      throw new Error(this.errorMessage(error));
    } finally {
      controller.endExternal(itemId);
    }
  }

  private async inspectNativePhoto(path: string): Promise<NativePhotoDetails> {
    let details: NativePhotoDetails = JSON.parse(await xdremuxNative.inspect(path)) as NativePhotoDetails;
    if (!details.success) throw new Error(this.display(details.errorMessage));
    try {
      details = mergeHuaweiInspection(details, await xdremuxNative.huaweiInspect(path));
    } catch (error) {
      console.warn('Huawei inspection unavailable: ' + this.errorMessage(error));
    }
    try {
      const stat: fileIo.Stat = await fileIo.stat(path);
      const motion: MotionPhotoInspection = parseMotionPhotoJson(
        await xdremuxNative.motionInspect(path), path, stat.size);
      details.motionPhoto = motion.state === 'motion';
    } catch (error) {
      console.warn('Motion inspection unavailable: ' + this.errorMessage(error));
    }
    return details;
  }

  private async prepareQueueItem(item: QueueItem, allowFreshShareUri: boolean = false): Promise<QueuePrepared> {
    let newPath: string = '';
    try {
      if (item.sourceKind === 'share' && item.inputPath.length === 0 && !allowFreshShareUri) {
        throw new Error('分享授权可能已过期；请使用应用内选择器重新选择图片，不会重试旧 URI');
      }
      newPath = await this.materializeUri(item.sourceUri, item.id);
      // Register before metadata/classification so an import failure still
      // leaves an explicit task-owned path for best-effort cleanup.
      this.getController().registerOwnedPath(item.id, newPath);
      // The path must be durable before metadata/classification can publish
      // details for a task that may outlive this process.
      await this.getController().persist();
      const details: NativePhotoDetails = await this.inspectNativePhoto(newPath);
      if (!details.success) {
        throw new Error(this.display(details.errorMessage));
      }
      const classification: NativeClassificationResult =
        await xdremuxNative.classify(newPath) as NativeClassificationResult;
      if (item.sourceUri.startsWith('/') && (item.appleLiveMoviePath === undefined || item.appleLiveMoviePath.length === 0)) {
        try {
          const discovered: NativeAppleLiveDiscoverResult = decodeAppleLiveDiscoverResult(
            await xdremuxNative.discoverAppleLiveMovie(item.sourceUri)
          );
          if (discovered.found && discovered.moviePath !== undefined && discovered.moviePath.length > 0) {
            await this.attachMovieSourceToQueueItem(this.getController(), item.id, newPath, discovered.moviePath);
          }
        } catch (discoverError) {}
      }
      return { inputPath: newPath, details: details, classification: classification };
    } catch (error) {
      if (newPath.length > 0 && this.queueSandbox !== undefined) {
        try {
          await this.queueSandbox.cleanupOwned([newPath]);
        } catch (cleanupError) {
          // Preserve the metadata/classification error; explicit removal
          // retries any path that could not be deleted here.
        }
      }
      const detail: string = this.errorMessage(error);
      const message: string = item.sourceKind === 'share' && item.inputPath.length === 0
        ? '无法重新读取分享图片；分享授权可能已过期，请重新分享或在应用内重新选择照片。' +
          (detail.length > 0 ? '（' + detail + '）' : '')
        : detail;
      throw new Error(message);
    }
  }

  private refreshVisibleQueue(): void {
    if (this.queueFilter === 'all') {
      this.visibleQueue = this.queueItems;
      return;
    }
    const retry: boolean = this.queueFilter === 'failed' && this.runIds.length > 0;
    this.visibleQueue = this.queueItems.filter((item: QueueItem): boolean => matchesFilter(item, this.queueFilter) ||
      (retry && (item.status === 'running' || item.status === 'pending') && this.runIds.includes(item.id)));
  }

  private actionPhotos(retry: boolean): Array<QueueItem> {
    return this.visibleQueue.filter((item: QueueItem): boolean => retry ? canRetryPhoto(item) : canRunPhoto(item));
  }

  private exportCount(): number {
    return this.visibleQueue.filter((item: QueueItem): boolean => canBatchExport(item)).length;
  }

  private async startBatch(retry: boolean): Promise<void> {
    const ids: Array<string> = this.actionPhotos(retry).map((item: QueueItem): string => item.id);
    await this.runPhotos(ids, false);
  }

  private async runPhotos(ids: Array<string>, single: boolean): Promise<void> {
    if (!this.canEditQueue() || ids.length === 0) return;
    const controller: QueueController = this.getController();
    this.runIds = ids;
    this.importReport = '';
    this.exportReport = '';
    this.pageBusy = true;
    try {
      for (const id of ids) {
        const item: QueueItem | undefined = controller.get(id);
        if (item === undefined) throw new Error('照片已被移除');
        if (canRetryPhoto(item)) {
          controller.retry(id);
        } else if (single && item.status === 'succeeded' && !item.appleLivePairError) {
          controller.reconvert(id);
        } else if (!canRunPhoto(item)) {
          throw new Error('请先处理照片来源或实况配对问题');
        }
      }
      await controller.persist();
      if (!this.pageVisible) return;
      this.operationStatus = single ? '正在转换这张照片' : '正在转换 ' + String(ids.length) + ' 张照片';
      if (single) {
        await controller.startSingle(ids[0]);
      } else {
        await controller.start(ids);
      }
      const errors: number = ids.filter((id: string): boolean => controller.get(id)?.status === 'failed').length;
      if (controller.isStopRequested) {
        this.operationStatus = '转换已停止，尚未开始的照片保留在队列中';
      } else if (errors > 0) {
        this.operationStatus = String(errors) + ' 张未完成，可点开照片查看原因';
      } else {
        this.operationStatus = '已生成 ' + String(ids.length) + ' 张';
      }
      if (this.pageVisible && (!single || errors > 0)) this.toast(this.operationStatus);
    } catch (error) {
      this.operationStatus = '转换失败：' + this.errorMessage(error);
      this.toast(this.operationStatus);
    } finally {
      this.pageBusy = false;
      this.runIds = [];
      this.syncQueue();
    }
  }

  private confirmRemove(item: QueueItem): void {
    const unsaved: boolean = item.result !== undefined && item.exportedUri.length === 0;
    this.getUIContext().showAlertDialog({
      title: '移除 ' + item.displayName + '？',
      message: (unsaved ? '成品还没有导出，移除后将无法找回。' : '') +
        '将删除转换列表中的照片副本、配对视频及成品。原片、应用图库和已导出的文件保留。',
      primaryButton: { value: '取消', action: (): void => {} },
      secondaryButton: { value: '移除', fontColor: $r('sys.color.ohos_id_color_alert'),
        action: (): void => { void this.removePhoto(item.id); } }
    });
  }

  private async removePhoto(id: string): Promise<void> {
    if (!this.canEditQueue()) return;
    this.pageBusy = true;
    try {
      await this.getController().remove(id);
      this.photoOpen = false;
      this.chooseVisiblePhoto();
      this.toast('已从转换列表移除');
    } catch (error) {
      this.operationStatus = '移除失败：' + this.errorMessage(error);
      this.toast(this.operationStatus);
    } finally {
      this.pageBusy = false;
      this.syncQueue();
    }
  }


  private cancelActiveConversion(): void {
    if (this.activeProgressHandle !== 0) {
      try {
        xdremuxNative.progressCancel(this.activeProgressHandle);
      } catch (error) {
        // Ignore stale progress cancel failures.
      }
    }
  }

  private stopQueue(): void {
    if (!this.queueRunning) {
      this.operationStatus = '队列当前未运行';
      return;
    }
    if (this.queueController === undefined) {
      this.operationStatus = '队列尚未加载';
      return;
    }
    this.queueController.stop(true);
    this.operationStatus = '正在取消当前转换并停止队列';
    this.syncQueue();
  }

  private async exportSelected(): Promise<void> {
    if (this.pageBusy || this.batchExportRunning) {
      this.operationStatus = '当前有文件操作正在进行，暂不能导出项目';
      return;
    }
    if (!this.queueLoaded || !this.queueReady || this.queueRecoveryRequired) {
      this.operationStatus = '队列记录尚未恢复，暂不能导出';
      return;
    }
    const item: QueueItem | undefined = this.selectedItem();
    if (item === undefined || item.result === undefined) {
      this.operationStatus = '请先完成一个项目的转换';
      return;
    }
    this.pageBusy = true;
    let locked: boolean = false;
    const controller: QueueController = this.getController();
    let copied: boolean = false;
    try {
      controller.beginExternal(item.id);
      locked = true;
      await controller.persist();
      this.operationStatus = '正在打开系统保存位置选择器…';
      const destination: string | undefined = await this.exportItem(item, controller);
      if (destination === undefined) {
        this.operationStatus = '未选择导出位置；沙盒结果仍保留';
      } else {
        // exportItem returns only after the destination FD was copied, size
        // checked and closed. The queue journal may still fail afterward.
        copied = true;
        controller.markExported(item.id, destination);
        await controller.persist();
        this.operationStatus = '导出成功：已关闭目标文件并写入系统位置';
      }
    } catch (error) {
      if (copied) {
        this.operationStatus = '图片已导出，队列状态保存失败：' + this.errorMessage(error) + '；沙盒结果仍保留';
      } else {
        this.operationStatus = '导出失败：' + this.errorMessage(error) + '；沙盒结果仍保留，可重试';
      }
    } finally {
      if (locked) {
        controller.endExternal(item.id);
        try {
          await controller.persist();
        } catch (persistError) {
          this.queueError = '导出状态保存失败：' + this.errorMessage(persistError) + '；请重试保存';
        }
      }
      this.pageBusy = false;
      this.syncQueue();
      this.toast(copied ? (controller.hasPersistenceError ? '文件已写入，请重试保存记录' :
        '已导出到所选位置') : this.operationStatus);
    }
  }

  private async exportItem(item: QueueItem, controller: QueueController): Promise<string | undefined> {
    if (item.result === undefined) {
      throw new Error('转换结果不可用');
    }
    const context = this.getUIContext().getHostContext();
    if (context === undefined) {
      throw new Error('应用上下文不可用');
    }
    const documentPicker: picker.DocumentViewPicker = new picker.DocumentViewPicker(context);
    const options: picker.DocumentSaveOptions = new picker.DocumentSaveOptions();
    const outName: string = resultName(item);
    options.newFileNames = [outName];
    options.fileSuffixChoices = [this.fileSuffixChoiceForName(outName)];
    const saved: Array<string> = await documentPicker.save(options);
    if (saved.length === 0) {
      return undefined;
    }
    if (saved.length !== 1) {
      throw new Error('单项导出选择器返回多个位置；未写入图片');
    }
    const destinationUri: string = saved[0];
    await copyBatchOutput(
      this.batchFileIo(),
      item.result.outputPath,
      destinationUri,
      item.sourceUri,
      this.batchProtectedPaths(controller)
    );
    return destinationUri;
  }

  private async exportMotionSplitAsset(kind: 'still' | 'video' | 'primary'): Promise<void> {
    if (this.pageBusy || this.batchExportRunning || this.motionSplitting || this.motionInspecting ||
      this.queueRunning || this.cleanupRunning || this.settingsSaving) {
      this.operationStatus = '当前有文件操作正在进行，暂不能导出 Motion Photo 资源';
      return;
    }
    if (!this.queueLoaded || !this.queueReady || this.queueRecoveryRequired) {
      this.operationStatus = '队列记录尚未恢复，暂不能导出 Motion Photo 资源';
      return;
    }
    const item: QueueItem | undefined = this.selectedItem();
    const controller: QueueController | undefined = this.queueController;
    if (item === undefined || controller === undefined) {
      this.operationStatus = '请先选择队列项目';
      return;
    }
    if (controller.hasPersistenceError || controller.isPersistenceBusy || this.queueHasBlockingOperation(controller)) {
      this.operationStatus = '队列仍有未完成文件操作或保存，请稍后重试导出';
      return;
    }
    const cached: MotionPhotoSplitResult | undefined = this.motionSplitCache.get(this.motionCacheKey(item));
    const asset: MotionPhotoSplitAsset | undefined = cached === undefined
      ? undefined
      : cached.assets.find((candidate: MotionPhotoSplitAsset): boolean => candidate.kind === kind);
    if (cached === undefined || cached.inputPath !== item.inputPath || asset === undefined) {
      this.operationStatus = '当前 Motion Photo 资源不可用，请重新拆分';
      return;
    }
    const context = this.getUIContext().getHostContext();
    if (context === undefined) {
      this.operationStatus = '应用上下文不可用';
      return;
    }
    let locked: boolean = false;
    this.pageBusy = true;
    try {
      controller.beginExternal(item.id);
      locked = true;
      await controller.persist();
      if (this.queueSandbox === undefined) {
        throw new Error('沙盒尚未加载');
      }
      const assetState: QueuePathStatus = await this.queueSandbox.status(asset.path);
      if (assetState !== 'file') {
        throw new Error('拆分资源不可用：' + assetState);
      }
      const assetStat: MotionSplitFileStat = await this.motionSplitStat(asset.path);
      if (assetStat.isSymbolicLink || assetStat.isDirectory || !assetStat.isFile ||
        assetStat.size !== asset.size || assetStat.size <= 0) {
        throw new Error('拆分资源大小或文件类型已变化');
      }
      const documentPicker: picker.DocumentViewPicker = new picker.DocumentViewPicker(context);
      const options: picker.DocumentSaveOptions = new picker.DocumentSaveOptions();
      options.newFileNames = [asset.fileName];
      options.fileSuffixChoices = [asset.mime + '|' + asset.suffix];
      const saved: Array<string> = await documentPicker.save(options);
      if (saved.length === 0) {
        this.operationStatus = item.displayName + '：未选择导出位置；拆分资源仍保留';
        return;
      }
      if (saved.length !== 1) {
        throw new Error('资源导出选择器返回多个位置；未写入资源');
      }
      await copyBatchOutput(
        this.batchFileIo(),
        asset.path,
        saved[0],
        item.sourceUri,
        this.batchProtectedPaths(controller)
      );
      this.operationStatus = item.displayName + '：' + asset.label + '导出成功；原转换结果状态未改变';
    } catch (error) {
      this.operationStatus = item.displayName + '：' + asset.label + '导出失败：' +
        this.errorMessage(error) + '；拆分资源仍保留，可重试';
    } finally {
      if (locked) {
        controller.endExternal(item.id);
        try {
          await controller.persist();
        } catch (persistError) {
          this.queueError = 'Motion Photo 资源导出结束后队列状态保存失败：' +
            this.errorMessage(persistError) + '；请重试保存';
        }
      }
      this.pageBusy = false;
      this.syncQueue();
    }
  }

  private batchExportStatusLabel(entry: BatchExportEntry): string {
    if (entry.status === 'waiting') {
      return '等待写入';
    }
    if (entry.status === 'copying') {
      return '正在写入';
    }
    if (entry.status === 'succeeded') {
      return '已写入并保存状态';
    }
    if (entry.status === 'journal-failed') {
      return entry.exported ? '已写入，队列状态保存失败' : '状态保存失败';
    }
    if (entry.status === 'canceled') {
      return '已停止，未写入';
    }
    return '未写入';
  }

  private batchExportSummaryText(): string {
    const summary = summarizeBatchExport(this.batchExportEntries);
    return '批量导出：已写入 ' + String(summary.exported) + ' / ' + String(summary.total) +
      '，成功保存 ' + String(summary.succeeded) +
      '，失败 ' + String(summary.failed) +
      '，状态保存失败 ' + String(summary.journalFailed) +
      '，已停止 ' + String(summary.canceled);
  }

  private batchProtectedPaths(controller: QueueController): Array<string> {
    const paths: Array<string> = [];
    for (const item of controller.items()) {
      if (!paths.includes(item.sourceUri)) {
        paths.push(item.sourceUri);
      }
      for (const path of item.ownedPaths) {
        if (!paths.includes(path)) {
          paths.push(path);
        }
      }
    }
    return paths;
  }

  private stopBatchExport(): void {
    if (!this.batchExportRunning) {
      this.operationStatus = '批量导出当前未运行';
      return;
    }
    this.batchExportStopRequested = true;
    this.resolveBatchPageShowWaiters(false);
    this.operationStatus = '已请求停止：当前文件完成后不再写入后续项目';
  }

  private resolveBatchPageShowWaiters(visible: boolean): void {
    const waiters: Array<(visible: boolean) => void> = this.batchPageShowWaiters;
    this.batchPageShowWaiters = [];
    for (const waiter of waiters) {
      try {
        waiter(visible);
      } catch (error) {
        // A page teardown must not prevent other waiters from settling.
      }
    }
  }

  private waitForBatchPageShow(): Promise<boolean> {
    if (this.batchExportStopRequested) {
      return Promise.resolve(false);
    }
    if (this.pageVisible) {
      return Promise.resolve(true);
    }
    return new Promise<boolean>((resolve: (visible: boolean) => void): void => {
      this.batchPageShowWaiters.push(resolve);
    });
  }

  private async releaseBatchExportLocks(controller: QueueController, ids: Array<string>): Promise<void> {
    controller.endExternalBatch(ids);
    try {
      await controller.persist();
    } catch (error) {
      this.queueError = '批量导出结束后队列状态保存失败：' + this.errorMessage(error) + '；请重试保存';
    }
  }

  private async inspectSelectedMotionPhoto(): Promise<void> {
    const controller: QueueController | undefined = this.queueController;
    const item: QueueItem | undefined = this.selectedItem();
    if (this.motionInspecting || this.pageBusy || this.batchExportRunning || this.queueRunning ||
      this.cleanupRunning || this.settingsSaving || !this.settingsLoaded || !this.queueLoaded ||
      !this.queueReady || this.queueLoading || this.queueRecoveryRequired || controller === undefined) {
      this.operationStatus = '当前有操作、设置或队列恢复正在进行，暂不能识别 Motion Photo';
      return;
    }
    if (controller.hasPersistenceError || controller.isPersistenceBusy || this.queueHasBlockingOperation(controller)) {
      this.operationStatus = '队列仍有未完成文件操作或保存，请稍后重试识别';
      return;
    }
    if (item === undefined || item.inputPath.length === 0) {
      this.operationStatus = '当前项目还没有可识别的沙盒输入';
      return;
    }
    const itemId: string = item.id;
    const inputPath: string = item.inputPath;
    const cacheKey: string = this.motionCacheKey(item);
    let locked: boolean = false;
    this.pageBusy = true;
    this.motionInspecting = true;
    this.motionInspectingItemId = itemId;
    this.operationStatus = '正在识别 Motion Photo：' + item.displayName;
    try {
      controller.beginExternal(itemId);
      locked = true;
      await controller.persist();
      if (this.queueSandbox === undefined) {
        throw new Error('沙盒尚未加载');
      }
      const pathState: QueuePathStatus = await this.queueSandbox.status(inputPath);
      if (pathState !== 'file') {
        throw new Error(pathState === 'empty' ? '沙盒输入为空' : '沙盒输入不可用：' + pathState);
      }
      const stat: fileIo.Stat = await fileIo.stat(inputPath);
      if (!Number.isSafeInteger(stat.size) || stat.size <= 0) {
        throw new Error('沙盒输入大小不是安全的正整数');
      }
      const rawJson: string = await xdremuxNative.motionInspect(inputPath) as string;
      const parsed: MotionPhotoInspection = parseMotionPhotoJson(rawJson, inputPath, stat.size);
      this.motionInspectionCache.set(cacheKey, parsed);
      if (this.selectedItemId === itemId && this.selectedItem()?.inputPath === inputPath) {
        this.motionInspectionItemId = itemId;
        this.motionInspection = parsed;
      }
      this.operationStatus = 'Motion Photo（' + item.displayName + '）：' +
        motionPhotoStateLabel(parsed.state) + '：' + parsed.message;
    } catch (error) {
      const failed: MotionPhotoInspection = {
        inputPath: inputPath,
        state: 'error',
        message: this.errorMessage(error)
      };
      this.motionInspectionCache.set(cacheKey, failed);
      if (this.selectedItemId === itemId && this.selectedItem()?.inputPath === inputPath) {
        this.motionInspectionItemId = itemId;
        this.motionInspection = failed;
      }
      this.operationStatus = 'Motion Photo（' + item.displayName + '）识别失败：' +
        failed.message + '；转换结果未改变，可重试';
    } finally {
      if (locked) {
        controller.endExternal(itemId);
        try {
          await controller.persist();
        } catch (persistError) {
          this.queueError = 'Motion Photo 识别结束后队列状态保存失败：' +
            this.errorMessage(persistError) + '；请重试保存';
        }
      }
      this.motionInspecting = false;
      this.motionInspectingItemId = '';
      this.pageBusy = false;
      this.syncQueue();
    }
  }

  private async splitSelectedMotionPhoto(): Promise<void> {
    const controller: QueueController | undefined = this.queueController;
    const item: QueueItem | undefined = this.selectedItem();
    if (this.motionSplitting || this.motionInspecting || this.pageBusy || this.batchExportRunning ||
      this.queueRunning || this.cleanupRunning || this.settingsSaving || !this.settingsLoaded ||
      !this.queueLoaded || !this.queueReady || this.queueLoading || this.queueRecoveryRequired ||
      controller === undefined) {
      this.operationStatus = '当前有操作、设置或队列恢复正在进行，暂不能拆分 Motion Photo';
      return;
    }
    if (controller.hasPersistenceError || controller.isPersistenceBusy || this.queueHasBlockingOperation(controller)) {
      this.operationStatus = '队列仍有未完成文件操作或保存，请稍后重试拆分';
      return;
    }
    if (item === undefined || item.inputPath.length === 0) {
      this.operationStatus = '当前项目还没有可拆分的沙盒输入';
      return;
    }
    if (this.motionInspection.state !== 'motion' || this.motionInspection.report === undefined ||
      this.motionInspection.inputPath !== item.inputPath) {
      this.operationStatus = '请先识别当前输入的 Motion Photo 结构';
      return;
    }
    const context = this.getUIContext().getHostContext();
    const sandbox: HarmonyQueueSandbox | undefined = this.queueSandbox;
    if (context === undefined || sandbox === undefined) {
      this.operationStatus = '应用沙盒尚未加载';
      return;
    }
    const itemId: string = item.id;
    const inputPath: string = item.inputPath;
    const cacheKey: string = this.motionCacheKey(item);
    let locked: boolean = false;
    this.pageBusy = true;
    this.motionSplitting = true;
    this.motionSplittingItemId = itemId;
    this.operationStatus = '正在拆分 Motion Photo：' + item.displayName;
    try {
      controller.beginExternal(itemId);
      locked = true;
      await controller.persist();
      const inputState: QueuePathStatus = await sandbox.status(inputPath);
      if (inputState !== 'file') {
        throw new Error(inputState === 'empty' ? '沙盒输入为空' : '沙盒输入不可用：' + inputState);
      }
      const sourceStat: MotionSplitFileStat = await this.motionSplitStat(inputPath);
      if (!Number.isSafeInteger(sourceStat.size) || sourceStat.size <= 0) {
        throw new Error('沙盒输入大小不是安全的正整数');
      }
      this.motionSplitSerial += 1;
      const plan: MotionSplitPathPlan = buildMotionSplitPathPlan(
        context.filesDir,
        itemId,
        Date.now(),
        this.motionSplitSerial,
        inputPath
      );
      // Protect every path already referenced by every queue item before the
      // attempt allocation is journaled. The production controller repeats
      // the check atomically when registering the five paths.
      controller.assertPathsAvailable(plan.ownedPaths);
      const result: MotionPhotoSplitResult = await runMotionSplitPipeline(
        { plan: plan, sourceInputPath: inputPath, sourceBytes: sourceStat.size },
        {
          status: async (path: string): Promise<'file' | 'empty' | 'missing' | 'unsafe'> => {
            return await sandbox.status(path);
          },
          stat: async (path: string): Promise<MotionSplitFileStat> => {
            return await this.motionSplitStat(path);
          },
          register: (paths: Array<string>): void => {
            controller.registerOwnedPaths(itemId, paths);
          },
          persist: async (): Promise<void> => {
            await controller.persist();
          },
          copy: async (source: string, destination: string): Promise<void> => {
            await this.copySandboxPath(source, destination);
          },
          runSplit: async (input: string, outputDirectory: string): Promise<string> => {
            return await xdremuxNative.motionSplit(input, outputDirectory) as string;
          },
          cleanup: async (paths: Array<string>): Promise<void> => {
            await sandbox.cleanupOwned(paths);
          }
        }
      );
      this.motionSplitCache.set(cacheKey, result);
      if (this.selectedItemId === itemId && this.selectedItem()?.inputPath === inputPath) {
        this.motionSplitResult = result;
      }
      this.operationStatus = result.cleanupWarning.length > 0
        ? 'Motion Photo 已拆分；临时输入清理失败：' + result.cleanupWarning + '，仍保留归属可重试删除'
        : 'Motion Photo 已拆分，可分别导出静态图和视频资源';
    } catch (error) {
      this.operationStatus = item.displayName + '：Motion Photo 拆分失败：' +
        this.errorMessage(error) + '；转换结果未改变，可重试';
    } finally {
      if (locked) {
        controller.endExternal(itemId);
        try {
          await controller.persist();
        } catch (persistError) {
          this.queueError = 'Motion Photo 拆分结束后队列状态保存失败：' +
            this.errorMessage(persistError) + '；请重试保存';
        }
      }
      this.motionSplitting = false;
      this.motionSplittingItemId = '';
      this.pageBusy = false;
      this.syncQueue();
    }
  }

  private async makeSelectedLivePhotoPair(): Promise<void> {
    const controller: QueueController | undefined = this.queueController;
    const item: QueueItem | undefined = this.selectedItem();
    if (this.livePhotoPairing || this.livePhotoPairExporting || this.motionSplitting || this.motionInspecting ||
      this.pageBusy || this.batchExportRunning || this.queueRunning || this.cleanupRunning || this.settingsSaving ||
      !this.settingsLoaded || !this.queueLoaded || !this.queueReady || this.queueLoading ||
      this.queueRecoveryRequired || controller === undefined) {
      this.operationStatus = '当前有操作、设置或队列恢复正在进行，暂不能生成 Live Photo 配对';
      return;
    }
    if (controller.hasPersistenceError || controller.isPersistenceBusy || this.queueHasBlockingOperation(controller)) {
      this.operationStatus = '队列仍有未完成文件操作或保存，请稍后重试 Live Photo 配对';
      return;
    }
    if (item === undefined || !this.canMakeLivePhotoPair() || this.motionInspection.report === undefined) {
      this.operationStatus = '请先识别 Motion Photo，并转换 Apple HEIC；旧版本的转换结果缺少风格记录，需重新转换';
      return;
    }
    const result: QueueResult | undefined = item.result;
    if (result === undefined || result.modeKey !== 'apple' || result.sourceInputPath !== item.inputPath) {
      this.operationStatus = 'Apple 转换结果不属于当前输入；请重新执行 Apple 转换';
      return;
    }
    const context = this.getUIContext().getHostContext();
    const sandbox: HarmonyQueueSandbox | undefined = this.queueSandbox;
    if (context === undefined || sandbox === undefined) {
      this.operationStatus = '应用沙盒尚未加载';
      return;
    }

    const itemId: string = item.id;
    const sourceInputPath: string = item.inputPath;
    const convertedStillPath: string = result.outputPath;
    const cacheKey: string = this.livePhotoPairCacheKey(item);
    let locked: boolean = false;
    this.pageBusy = true;
    this.livePhotoPairing = true;
    this.livePhotoPairItemId = itemId;
    this.operationStatus = '正在生成 Live Photo HEIC/MOV 配对：' + item.displayName;
    try {
      controller.beginExternal(itemId);
      locked = true;
      await controller.persist();
      if (await sandbox.status(sourceInputPath) !== 'file') throw new Error('Motion Photo 沙盒原图不可用');
      if (await sandbox.status(convertedStillPath) !== 'file') throw new Error('Apple 转换静态图不可用');
      this.livePhotoPairSerial += 1;
      const plan: LivePhotoPairPathPlan = buildLivePhotoPairPathPlan(
        context.filesDir, itemId, Date.now(), this.livePhotoPairSerial, sourceInputPath, convertedStillPath);
      controller.assertPathsAvailable(plan.ownedPaths);
      const paired: LivePhotoPairResult = await runLivePhotoPairPipeline(
        { plan: plan, sourceInputPath: sourceInputPath, convertedStillPath: convertedStillPath },
        {
          status: async (path: string): Promise<'file' | 'empty' | 'missing' | 'unsafe'> => await sandbox.status(path),
          stat: async (path: string): Promise<LivePhotoFileStat> => await this.motionSplitStat(path),
          register: (paths: Array<string>): void => controller.registerOwnedPaths(itemId, paths),
          persist: async (): Promise<void> => await controller.persist(),
          copy: async (source: string, destination: string): Promise<void> =>
            await this.copySandboxPath(source, destination),
          makeLivePhoto: async (source: string, still: string, outputDirectory: string): Promise<string> =>
            await xdremuxNative.livePhotoMake(source, still, outputDirectory) as string,
          pairValid: async (still: string, mov: string): Promise<boolean> =>
            await xdremuxNative.livePhotoPairValid(still, mov) as boolean,
          cleanup: async (paths: Array<string>): Promise<void> => {
            await sandbox.cleanupOwned(paths);
          }
        });
      this.livePhotoPairCache.set(cacheKey, paired);
      if (this.selectedItemId === itemId) {
        const current: QueueItem | undefined = this.selectedItem();
        if (current !== undefined && this.livePhotoPairCacheKey(current) === cacheKey) {
          this.livePhotoPairResult = paired;
        }
      }
      this.operationStatus = paired.cleanupWarning.length > 0
        ? 'Live Photo 配对已生成；临时输入清理失败：' + paired.cleanupWarning + '，仍由队列管理'
        : 'Live Photo HEIC/MOV 配对已生成，Rust 已确认标识匹配；图库导入与 Apple Photos 播放尚未验证';
    } catch (error) {
      this.operationStatus = item.displayName + '：Live Photo 配对失败：' + this.errorMessage(error) +
        '；本次候选单独清理，旧配对和转换结果保留';
    } finally {
      if (locked) {
        controller.endExternal(itemId);
        try {
          await controller.persist();
        } catch (persistError) {
          this.queueError = 'Live Photo 配对结束后队列状态保存失败：' + this.errorMessage(persistError) + '；请重试保存';
        }
      }
      this.livePhotoPairing = false;
      this.livePhotoPairItemId = '';
      this.pageBusy = false;
      this.syncQueue();
    }
  }

  private async prepareAndExportLivePhoto(target: 'pair' | 'pvt-save' | 'pvt-share'): Promise<void> {
    const item: QueueItem | undefined = this.selectedItem();
    if (item === undefined || this.pageBusy || this.queueRunning) return;
    const key: string = this.livePhotoPairCacheKey(item);
    if (key.length === 0) return;
    if (this.motionInspection.state !== 'motion' || this.motionInspection.inputPath !== item.inputPath) {
      await this.inspectSelectedMotionPhoto();
    }
    if (this.selectedItemId !== item.id || !this.canMakeLivePhotoPair()) {
      this.operationStatus = '当前转换结果不能配对 Live Photo；旧版本的结果缺少风格记录，请重新转换';
      return;
    }
    if (!this.livePhotoPairCache.has(key)) await this.makeSelectedLivePhotoPair();
    if (this.selectedItemId === item.id && this.livePhotoPairCache.has(key)) {
      if (target === 'pair') {
        await this.exportSelectedLivePhotoPair();
      } else {
        await this.exportSelectedLivePhotoBundle(target === 'pvt-share');
      }
    }
  }

  private async exportSelectedLivePhotoPair(): Promise<void> {
    const controller: QueueController | undefined = this.queueController;
    const item: QueueItem | undefined = this.selectedItem();
    if (this.livePhotoPairExporting || this.livePhotoPairing || this.motionSplitting || this.motionInspecting ||
      this.pageBusy || this.batchExportRunning || this.queueRunning || this.cleanupRunning || this.settingsSaving ||
      controller === undefined || item === undefined) {
      this.operationStatus = '当前有文件操作正在进行，暂不能导出 Live Photo 配对';
      return;
    }
    if (!this.queueLoaded || !this.queueReady || this.queueRecoveryRequired || controller.hasPersistenceError ||
      controller.isPersistenceBusy || this.queueHasBlockingOperation(controller)) {
      this.operationStatus = '队列仍在恢复、保存或执行文件操作，暂不能导出 Live Photo 配对';
      return;
    }
    const cacheKey: string = this.livePhotoPairCacheKey(item);
    const pair: LivePhotoPairResult | undefined = cacheKey.length === 0 ? undefined : this.livePhotoPairCache.get(cacheKey);
    if (pair === undefined || pair.inputPath !== item.inputPath || pair.convertedStillPath !== item.result?.outputPath) {
      this.operationStatus = '当前项目没有与原图及 Apple 转换结果匹配的 Live Photo 配对；请重新生成';
      return;
    }
    const context = this.getUIContext().getHostContext();
    const sandbox: HarmonyQueueSandbox | undefined = this.queueSandbox;
    if (context === undefined || sandbox === undefined) {
      this.operationStatus = '应用沙盒尚未加载';
      return;
    }
    const entries: Array<LivePhotoExportEntry> = buildLivePhotoExportPlan(pair, this.livePhotoExportStemFor(item, pair));
    const itemId: string = item.id;
    let locked: boolean = false;
    this.pageBusy = true;
    this.livePhotoPairExporting = true;
    this.livePhotoPairExportEntries = entries;
    this.operationStatus = '正在准备 Live Photo 成对文件导出…';
    try {
      controller.beginExternal(itemId);
      locked = true;
      await controller.persist();
      for (const entry of entries) {
        const state: QueuePathStatus = await sandbox.status(entry.sourcePath);
        if (state !== 'file') throw new Error(entry.label + ' 不可用：' + state);
        const stat: LivePhotoFileStat = await this.motionSplitStat(entry.sourcePath);
        if (stat.isSymbolicLink || stat.isDirectory || !stat.isFile ||
          !Number.isSafeInteger(stat.size) || stat.size <= 0) throw new Error(entry.label + ' 不是非空普通文件');
      }
      const documentPicker: picker.DocumentViewPicker = new picker.DocumentViewPicker(context);
      const options: picker.DocumentSaveOptions = new picker.DocumentSaveOptions();
      options.newFileNames = entries.map((entry: LivePhotoExportEntry): string => entry.fileName);
      this.operationStatus = '请选择两个同名 Live Photo 文件的保存位置…';
      this.batchPickerActive = true;
      let saved: Array<string> = [];
      try {
        saved = await documentPicker.save(options);
      } finally {
        this.batchPickerActive = false;
      }
      if (saved.length === 0) {
        this.operationStatus = '已取消 Live Photo 导出；两个文件都未写入';
        return;
      }
      if (!await this.waitForBatchPageShow()) {
        this.livePhotoPairExportEntries = entries.map((entry: LivePhotoExportEntry): LivePhotoExportEntry => ({
          kind: entry.kind,
          label: entry.label,
          sourcePath: entry.sourcePath,
          fileName: entry.fileName,
          targetUri: entry.targetUri,
          status: 'failed',
          errorMessage: '页面未恢复前台，未写入'
        }));
        this.operationStatus = '页面未恢复前台；Live Photo 两个文件都未写入';
        return;
      }
      const protectedPaths: Array<string> = this.batchProtectedPaths(controller);
      const mapped: Array<LivePhotoExportEntry> = attachLivePhotoExportTargets(entries, saved, protectedPaths);
      this.livePhotoPairExportEntries = mapped;
      const completed: Array<LivePhotoExportEntry> = await runLivePhotoPairExport(mapped,
        async (entry: LivePhotoExportEntry): Promise<void> => await copyBatchOutput(
          this.batchFileIo(), entry.sourcePath, entry.targetUri, item.sourceUri, protectedPaths));
      this.livePhotoPairExportEntries = completed;
      const summary = summarizeLivePhotoExport(completed);
      this.operationStatus = 'Live Photo 成对文件写入 ' + String(summary.succeeded) + ' / ' +
        String(summary.total) + '；失败 ' + String(summary.failed) +
        '。两个文件按顺序写入，不具备原子性；转换结果导出状态未改变';
    } catch (error) {
      const message: string = this.errorMessage(error);
      this.livePhotoPairExportEntries = entries.map((entry: LivePhotoExportEntry): LivePhotoExportEntry => ({
        kind: entry.kind,
        label: entry.label,
        sourcePath: entry.sourcePath,
        fileName: entry.fileName,
        targetUri: entry.targetUri,
        status: 'failed',
        errorMessage: message
      }));
      this.operationStatus = 'Live Photo 成对导出未完成：' + message + '；未修改转换结果导出状态';
    } finally {
      this.batchPickerActive = false;
      if (locked) {
        controller.endExternal(itemId);
        try {
          await controller.persist();
        } catch (persistError) {
          this.queueError = 'Live Photo 导出结束后队列状态保存失败：' + this.errorMessage(persistError) + '；请重试保存';
        }
      }
      this.livePhotoPairExporting = false;
      this.pageBusy = false;
      this.syncQueue();
    }
  }

  private async readLocalFile(path: string): Promise<Uint8Array> {
    const stat: fileIo.Stat = await fileIo.lstat(path);
    if (stat.isSymbolicLink() || !stat.isFile() || !Number.isSafeInteger(stat.size) || stat.size <= 0) {
      throw new Error('不是非空普通文件：' + path.substring(path.lastIndexOf('/') + 1));
    }
    const buffer: ArrayBuffer = new ArrayBuffer(stat.size);
    const file: fileIo.File = await fileIo.open(path, fileIo.OpenMode.READ_ONLY);
    try {
      let offset: number = 0;
      while (offset < stat.size) {
        const read: number = await fileIo.read(file.fd, buffer, { offset: offset, length: stat.size - offset });
        if (read <= 0) throw new Error('读取文件提前结束');
        offset += read;
      }
    } finally {
      await fileIo.close(file.fd);
    }
    return new Uint8Array(buffer);
  }

  /**
   * Package the current pair as `<stem>.pvt` (Rust) and zip it into the cache
   * directory. The work directory only ever holds the latest bundle zip: a
   * share target may still read it after the panel closes, so it is cleared
   * at the start of the next packaging run rather than right after sharing.
   */
  private livePhotoExportStemFor(item: QueueItem, pair: LivePhotoPairResult): string {
    const still: string = pair.stillPath.substring(pair.stillPath.lastIndexOf('/') + 1);
    return livePhotoExportStem(item.displayName, still.substring(0, still.lastIndexOf('.')));
  }

  private async buildLivePhotoBundleZip(pair: LivePhotoPairResult, stem: string, cacheDir: string): Promise<string> {
    const workDir: string = cacheDir + '/pvt-export';
    if (await fileIo.access(workDir)) await fileIo.rmdir(workDir);
    await fileIo.mkdir(workDir);
    const bundleName: string = livePhotoBundleName(stem);
    const bundlePath: string = workDir + '/' + bundleName;
    const report: LivePhotoBundleReport = parseLivePhotoBundleReport(
      await xdremuxNative.livePhotoBundleMake(pair.stillPath, pair.movPath, bundlePath) as string, bundlePath);
    const files: Array<LivePhotoBundleFile> = [];
    for (const leaf of await fileIo.listFile(report.bundlePath)) {
      files.push({ leaf: leaf, data: leaf.startsWith('.') ? new Uint8Array(0) : await this.readLocalFile(bundlePath + '/' + leaf) });
    }
    const zip: Uint8Array = buildStoredZip(livePhotoBundleZipEntries(bundleName, files), new Date());
    const zipPath: string = workDir + '/' + bundleName + '.zip';
    const out: fileIo.File = await fileIo.open(zipPath, fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC | fileIo.OpenMode.WRITE_ONLY);
    try {
      const buffer: ArrayBuffer = zip.buffer.slice(zip.byteOffset, zip.byteOffset + zip.byteLength) as ArrayBuffer;
      let offset: number = 0;
      while (offset < buffer.byteLength) {
        const written: number = await fileIo.write(out.fd, buffer, { offset: offset, length: buffer.byteLength - offset });
        if (written <= 0) throw new Error('写入 .pvt zip 提前结束');
        offset += written;
      }
    } finally {
      await fileIo.close(out.fd);
    }
    await fileIo.rmdir(bundlePath);
    return zipPath;
  }

  private async exportSelectedLivePhotoBundle(share: boolean): Promise<void> {
    const controller: QueueController | undefined = this.queueController;
    const item: QueueItem | undefined = this.selectedItem();
    if (this.livePhotoBundleBusy || this.livePhotoPairExporting || this.livePhotoPairing || this.motionSplitting ||
      this.motionInspecting || this.pageBusy || this.batchExportRunning || this.queueRunning || this.cleanupRunning ||
      this.settingsSaving || controller === undefined || item === undefined) {
      this.operationStatus = '当前有文件操作正在进行，暂不能处理 .pvt 包';
      return;
    }
    if (!this.queueLoaded || !this.queueReady || this.queueRecoveryRequired || controller.hasPersistenceError ||
      controller.isPersistenceBusy || this.queueHasBlockingOperation(controller)) {
      this.operationStatus = '队列仍在恢复、保存或执行文件操作，暂不能处理 .pvt 包';
      return;
    }
    const cacheKey: string = this.livePhotoPairCacheKey(item);
    const pair: LivePhotoPairResult | undefined = cacheKey.length === 0 ? undefined : this.livePhotoPairCache.get(cacheKey);
    if (pair === undefined || pair.inputPath !== item.inputPath || pair.convertedStillPath !== item.result?.outputPath) {
      this.operationStatus = '当前项目没有与原图及 Apple 转换结果匹配的 Live Photo 配对；请重新生成';
      return;
    }
    const uiContext: UIContext = this.getUIContext();
    const context = uiContext.getHostContext();
    if (context === undefined) {
      this.operationStatus = '应用沙盒尚未加载';
      return;
    }
    const itemId: string = item.id;
    let locked: boolean = false;
    this.pageBusy = true;
    this.livePhotoBundleBusy = true;
    this.livePhotoBundleStatus = '正在打包 .pvt…';
    try {
      // Hold the item so cleanup cannot remove the pair while Rust copies it.
      controller.beginExternal(itemId);
      locked = true;
      await controller.persist();
      const zipPath: string = await this.buildLivePhotoBundleZip(pair, this.livePhotoExportStemFor(item, pair), context.cacheDir);
      const zipName: string = zipPath.substring(zipPath.lastIndexOf('/') + 1);
      controller.endExternal(itemId);
      locked = false;
      if (share) {
        const data: systemShare.SharedData = new systemShare.SharedData({
          utd: utd.UniformDataType.FILE_URI,
          uri: fileUri.getUriFromPath(zipPath),
          title: zipName
        });
        await new systemShare.ShareController(data).show(context as common.UIAbilityContext, {
          selectionMode: systemShare.SelectionMode.SINGLE,
          previewMode: systemShare.SharePreviewMode.DEFAULT
        });
        this.livePhotoBundleStatus = '已打开分享面板：' + zipName + '；对方在 Mac 上解压后即为 .pvt 包';
        return;
      }
      const documentPicker: picker.DocumentViewPicker = new picker.DocumentViewPicker(context);
      const options: picker.DocumentSaveOptions = new picker.DocumentSaveOptions();
      options.newFileNames = [zipName];
      this.livePhotoBundleStatus = '请选择 ' + zipName + ' 的保存位置…';
      this.batchPickerActive = true;
      let saved: Array<string> = [];
      try {
        saved = await documentPicker.save(options);
      } finally {
        this.batchPickerActive = false;
      }
      if (saved.length === 0) {
        this.livePhotoBundleStatus = '已取消 .pvt 包导出';
        return;
      }
      if (saved.length !== 1) throw new Error('保存选择器必须只返回一个目标');
      if (!await this.waitForBatchPageShow()) {
        this.livePhotoBundleStatus = '页面未恢复前台；.pvt 包未写入';
        return;
      }
      await copyBatchOutput(this.batchFileIo(), zipPath, saved[0], item.sourceUri, this.batchProtectedPaths(controller));
      this.livePhotoBundleStatus = '已导出 ' + zipName + '；在 Mac 上解压后可直接导入「照片」为一张 Live Photo';
    } catch (error) {
      this.livePhotoBundleStatus = '.pvt 包' + (share ? '分享' : '导出') + '失败：' + this.errorMessage(error);
    } finally {
      this.batchPickerActive = false;
      if (locked) {
        controller.endExternal(itemId);
      }
      try {
        await controller.persist();
      } catch (persistError) {
        this.queueError = '.pvt 包处理结束后队列状态保存失败：' + this.errorMessage(persistError) + '；请重试保存';
      }
      this.livePhotoBundleBusy = false;
      this.pageBusy = false;
      this.syncQueue();
    }
  }

  // ---------- LocalSend device transfer ----------

  private openTransfer(sources: Array<TransferSendSource>, label: string): void {
    // One object, so the panel sees id, files and label together.
    this.transferSendRequest = { id: this.transferSendRequest.id + 1, sources: sources, label: label };
    if (sources.length > 0) this.transferTab = 0;
    this.mainTab = MainTab.Transfer;
  }

  private openTransferForSelected(): void {
    const item: QueueItem | undefined = this.selectedItem();
    const result: QueueResult | undefined = item?.result;
    if (item === undefined || result === undefined) return;
    const output: string = result.outputPath;
    const outputLeaf: string = output.substring(output.lastIndexOf('/') + 1);
    const extension: string = batchExportExtensionForPath(output);
    const stem: string = livePhotoExportStem(item.displayName, outputLeaf.substring(0, outputLeaf.length - extension.length));
    const key: string = this.livePhotoPairCacheKey(item);
    const pair: LivePhotoPairResult | undefined = key.length === 0 ? undefined : this.livePhotoPairCache.get(key);
    if (pair !== undefined && pair.convertedStillPath === output) {
      // Send the verified pair; receivers such as LocalSend on iPhone keep the
      // same-stem HEIC + MOV together.
      this.openTransfer([
        { source: pair.stillPath, name: stem + '.heic' },
        { source: pair.movPath, name: stem + '.mov' }
      ], '成品 · ' + stem + '（照片 + 视频）');
    } else {
      this.openTransfer([{ source: output, name: resultName(item) }], '成品 · ' + resultName(item));
    }
  }

  /** Received photos join the local gallery like an import, ready to convert. */
  private async importTransferPhoto(path: string, name: string, stillOnly: boolean): Promise<GalleryPhotoTile> {
    const library: HarmonyGalleryLibrary | undefined = this.galleryLibrary;
    if (library === undefined || !this.galleryLibraryReady) throw new Error('本地图库尚未加载');
    const item: GalleryLibraryItem = await library.importPhoto(path, name, stillOnly);
    const tile: GalleryPhotoTile = { item: item, path: library.pathFor(item) };
    this.galleryPhotos = [tile, ...this.galleryPhotos];
    this.gallerySwiperDataSource.replaceAll(this.galleryPhotos);
    this.galleryMediaCount += 1;
    return tile;
  }

  /**
   * Received photo -> conversion queue with the current settings. The gallery
   * copy is the durable original (as for gallery imports); the queue then
   * makes its own sandbox input and classifies it.
   */
  private async addTransferPhotoToQueue(
    path: string,
    name: string,
    moviePath?: string,
    _movieName?: string
  ): Promise<void> {
    if (!this.queueLoaded || !this.queueReady || this.queueRecoveryRequired || !this.settingsLoaded ||
      this.queueRunning || this.pageBusy) {
      throw new Error('队列正在运行或尚未就绪，请稍后再加入');
    }
    const queue: QueueController = this.getController();
    if (queue.hasPersistenceError || queue.isPersistenceBusy) throw new Error('队列仍在保存，请稍后再加入');
    const added: QueueItem = await this.enqueueLocalPhoto(queue, path, name, moviePath);
    this.queueFilter = 'all';
    this.selectQueueItem(added.id);
    if (added.status === 'failed') throw new Error(added.errorMessage);
    if (added.appleLivePairError) throw new Error('照片已加入转换，视频配对失败，请在单张详情中重新配对');
  }

  private async enqueueLocalPhoto(
    queue: QueueController,
    path: string,
    name: string,
    moviePath?: string
  ): Promise<QueueItem> {
    const tile: GalleryPhotoTile = await this.importTransferPhoto(path, name, !!moviePath);
    const item: QueueItem = queue.add({ displayName: tile.item.displayName, sourceUri: tile.path });
    queue.beginExternal(item.id);
    try {
      await queue.persist();
      try {
        const prepared: QueuePrepared = await this.prepareQueueItem(item);
        queue.setPrepared(item.id, prepared.inputPath, prepared.details, prepared.classification);
        const stylesLevel: number = await this.detectInputStylesLevel(prepared.inputPath, prepared.details);
        queue.updateSourceTraits(item.id, stylesLevel, prepared.details.applePortrait === true);
        if (moviePath !== undefined && moviePath.length > 0) {
          await this.attachMovieSourceToQueueItem(queue, item.id, prepared.inputPath, moviePath);
        }
      } catch (error) {
        if (queue.hasPersistenceError || error instanceof QueuePersistenceError) throw new Error(this.errorMessage(error));
        queue.markPreparationFailed(item.id, this.errorMessage(error));
      }
      await queue.persist();
    } finally {
      queue.endExternal(item.id);
      this.syncQueue();
    }
    return queue.get(item.id) ?? item;
  }

  @Builder
  private licensesSheet() {
    LicensePanel();
  }

  @Builder
  private transferPage() {
    TransferPanel({
      tab: $transferTab,
      showMoving: (jobs: Array<MovingPhotoJob>): void => this.openMovingSheet(jobs),
      sendRequest: this.transferSendRequest,
      appVisible: this.transferAppVisible,
      tabVisible: this.mainTab === MainTab.Transfer,
      topInset: 8,
      bottomInset: 20,
      scroller: this.transferScrollController,
      onPendingOffers: (count: number): void => {
        this.transferPendingOffers = count;
      },
      importToGallery: async (path: string, name: string, stillOnly: boolean): Promise<void> => {
        await this.importTransferPhoto(path, name, stillOnly);
      },
      addToQueue: async (path: string, name: string, moviePath?: string, movieName?: string): Promise<void> => {
        await this.addTransferPhotoToQueue(path, name, moviePath, movieName);
      }
    });
  }

  private transferTabLabel(): string {
    return this.transferPendingOffers > 0 ? '互传 ' + String(this.transferPendingOffers) : '互传';
  }

  private async startBatchExport(): Promise<void> {
    const controller: QueueController | undefined = this.queueController;
    if (this.batchExportRunning || this.pageBusy || this.queueRunning || this.cleanupRunning ||
      this.settingsSaving || !this.settingsLoaded || !this.queueLoaded || !this.queueReady ||
      this.queueLoading || this.queueRecoveryRequired || controller === undefined) {
      this.operationStatus = '当前有操作、设置或队列恢复正在进行，暂不能批量导出';
      return;
    }
    if (controller.hasPersistenceError || controller.isPersistenceBusy || this.queueHasBlockingOperation(controller)) {
      this.operationStatus = '队列仍有未完成文件操作或保存，请稍后重试';
      return;
    }

    const plan: Array<BatchExportEntry> = buildBatchExportPlan(this.visibleQueue);
    if (plan.length === 0) {
      this.operationStatus = '没有可批量导出的未导出结果';
      this.batchExportEntries = [];
      return;
    }

    const ids: Array<string> = plan.map((entry: BatchExportEntry): string => entry.id);
    let locked: boolean = false;
    this.batchExportEntries = plan;
    this.batchExportRunning = true;
    this.batchExportStopRequested = false;
    this.pageBusy = true;
    try {
      controller.beginExternalBatch(ids);
      locked = true;
      await controller.persist();
      if (this.batchExportStopRequested || !this.pageVisible) {
        this.batchExportEntries = markBatchExportWaiting(plan, 'canceled', '页面已离开前台，未打开导出选择器');
        this.operationStatus = '已停止批量导出；没有写入图片';
        return;
      }
      const context = this.getUIContext().getHostContext();
      if (context === undefined) {
        throw new Error('应用上下文不可用');
      }
      const options: picker.DocumentSaveOptions = new picker.DocumentSaveOptions();
      options.newFileNames = plan.map((entry: BatchExportEntry): string => entry.fileName);
      options.fileSuffixChoices = this.batchSuffixChoices(plan);
      const documentPicker: picker.DocumentViewPicker = new picker.DocumentViewPicker(context);
      this.operationStatus = '正在选择 ' + String(plan.length) + ' 个导出位置…';
      this.batchPickerActive = true;
      let saved: Array<string> = [];
      try {
        saved = await documentPicker.save(options);
      } finally {
        this.batchPickerActive = false;
      }
      if (saved.length === 0) {
        this.batchExportEntries = markBatchExportNotStarted(plan, 'canceled', '用户取消批量导出');
        this.operationStatus = '已取消批量导出；没有写入图片';
        return;
      }
      // DocumentViewPicker temporarily hides this page. Do not let that
      // transient false pageVisible value cancel the actual copy loop; wait
      // for onPageShow, while a real teardown resolves false.
      const returnedToPage: boolean = await this.waitForBatchPageShow();
      if (!returnedToPage || this.batchExportStopRequested) {
        this.batchExportEntries = markBatchExportWaiting(plan, 'canceled', '页面未恢复前台，未写入后续图片');
        this.operationStatus = '已停止批量导出；没有写入图片';
        return;
      }
      let mapped: Array<BatchExportEntry>;
      try {
        mapped = attachBatchExportTargets(plan, saved, this.batchProtectedPaths(controller));
      } catch (error) {
        this.batchExportEntries = markBatchExportNotStarted(plan, 'failed', this.errorMessage(error));
        this.operationStatus = '批量导出目标无效：' + this.errorMessage(error);
        return;
      }
      this.batchExportEntries = mapped;
      const completed: Array<BatchExportEntry> = await runBatchExport(mapped, {
        copy: async (entry: BatchExportEntry): Promise<void> => {
          await copyBatchOutput(this.batchFileIo(), entry.outputPath, entry.targetUri, entry.sourceUri);
        },
        checkpoint: async (entry: BatchExportEntry): Promise<void> => {
          controller.markExported(entry.id, entry.targetUri);
          await controller.persist();
        },
        shouldStop: (): boolean => this.batchExportStopRequested,
        onStatus: (entries: Array<BatchExportEntry>): void => {
          this.batchExportEntries = entries;
          this.syncQueue();
        },
        errorMessage: (error: Object): string => this.errorMessage(error)
      });
      this.batchExportEntries = completed;
      const summary = summarizeBatchExport(completed);
      this.operationStatus = this.batchExportSummaryText();
      if (summary.journalFailed > 0) {
        this.queueError = '批量导出状态保存失败，已停止后续写入；已写入文件仍保留';
      }
    } catch (error) {
      const message: string = this.errorMessage(error);
      this.batchExportEntries = markBatchExportWaiting(this.batchExportEntries, 'failed', message);
      this.operationStatus = '批量导出失败：' + message + '；已写入文件仍保留；' + this.batchExportSummaryText();
    } finally {
      this.batchPickerActive = false;
      if (locked) {
        await this.releaseBatchExportLocks(controller, ids);
      }
      this.batchExportRunning = false;
      const summary = summarizeBatchExport(this.batchExportEntries);
      this.exportReport = batchExportNotice(this.batchExportEntries);
      if (!this.exportReport) this.toast(summary.exported > 0 ?
        '已导出 ' + String(summary.exported) + ' 张' : '未导出文件');
      this.batchExportStopRequested = false;
      this.pageBusy = false;
      this.syncQueue();
    }
  }

  private batchFileIo(): BatchExportFileIo {
    return {
      openUri: async (uri: string): Promise<number> => {
        return (await fileIo.open(uri, fileIo.OpenMode.WRITE_ONLY)).fd;
      },
      statPath: async (path: string): Promise<BatchExportFileStat> => {
        return { size: (await fileIo.stat(path)).size };
      },
      statFd: async (fd: number): Promise<BatchExportFileStat> => {
        return { size: (await fileIo.stat(fd)).size };
      },
      copyPathToFd: async (path: string, fd: number): Promise<void> => {
        await fileIo.copyFile(path, fd);
      },
      close: async (fd: number): Promise<void> => {
        await fileIo.close(fd);
      }
    };
  }

  private async motionSplitStat(path: string): Promise<MotionSplitFileStat> {
    const stat: fileIo.Stat = await fileIo.lstat(path);
    return {
      size: stat.size,
      isFile: stat.isFile(),
      isDirectory: stat.isDirectory(),
      isSymbolicLink: stat.isSymbolicLink()
    };
  }

  private async copySandboxPath(sourcePath: string, destinationPath: string): Promise<void> {
    let sourceFd: number = -1;
    try {
      sourceFd = (await fileIo.open(sourcePath, fileIo.OpenMode.READ_ONLY)).fd;
      await fileIo.copyFile(sourceFd, destinationPath);
    } finally {
      if (sourceFd >= 0) {
        try {
          await fileIo.close(sourceFd);
        } catch (closeError) {
          // Preserve a copy failure; the pipeline owns cleanup of the scratch.
        }
      }
    }
  }

  private async convertPhotoWithCapabilities(
    inputPath: string,
    outputPath: string,
    settings: NativeSettings,
    handle: number,
    details: NativePhotoDetails,
    queueItemId: string = ''
  ): Promise<NativeConversionResult> {
    const normalized: NativeSettings = normalizeSettings(settings);
    if (details.huaweiPortraitReady === true && normalized.outputContainer !== 'jpeg') {
      const basePath: string = outputPath + '.portrait.heic';
      if (queueItemId.length > 0) {
        this.getController().registerOwnedPath(queueItemId, basePath);
        await this.getController().persist();
      }
      try {
        const resultPath: string = await convertHuaweiPortrait({
          remux: async (source: string, target: string): Promise<string> =>
            await xdremuxNative.remuxHuaweiPortrait(source, target),
          verify: async (path: string): Promise<boolean> => await xdremuxNative.verifyHuaweiPortraitOutput(path),
          attach: async (source: string, target: string, seed: number, flags: number): Promise<string> =>
            await xdremuxNative.attachStyleLayers(source, target, seed, flags)
        }, inputPath, basePath, outputPath, stableGrainSeed(inputPath),
          normalized.applePhotographicStyles, normalized.applePhotographicStyles3);
        if (resultPath === basePath) await fileIo.rename(basePath, outputPath);
        else await fileIo.unlink(basePath);
      } catch (error) {
        // Publish only the verified base portrait as a recovery image. The
        // requested styled conversion still fails explicitly.
        if (await xdremuxNative.verifyHuaweiPortraitOutput(basePath) && this.galleryLibrary !== undefined) {
          const recovered: GalleryLibraryItem = await this.galleryLibrary.importPhoto(
            basePath, '华为人像-基础恢复-' + String(Date.now()) + '-apple.heic');
          this.galleryPhotos = [{ item: recovered, path: this.galleryLibrary.pathFor(recovered) }, ...this.galleryPhotos];
          this.gallerySwiperDataSource.replaceAll(this.galleryPhotos);
          this.galleryMediaCount = this.galleryPhotos.length;
          await fileIo.unlink(basePath);
          throw new Error(this.errorMessage(error) + '；基础人像已保存到本地图库');
        }
        if (queueItemId.length === 0) {
          try { await fileIo.unlink(basePath); } catch (cleanupError) {}
        }
        throw new Error(this.errorMessage(error));
      }
      return { success: true, mode: 'apple', family: 'huawei', edrScale: 0,
        gainMapMax: 0, errorMessage: null };
    }

    if (details.huaweiHdr === true && normalized.outputMode === 'apple' &&
      normalized.outputContainer === 'heic' && !normalized.applePortrait) {
      await convertHuaweiHdr({
        motionExtractStill: xdremuxNative.motionExtractStill,
        attachStyleLayers: xdremuxNative.attachStyleLayers,
        copy: async (source: string, target: string): Promise<void> =>
          await this.copySandboxPath(source, target),
        registerTemporary: async (path: string): Promise<void> => {
          if (queueItemId.length > 0) {
            this.getController().registerOwnedPath(queueItemId, path);
            await this.getController().persist();
          }
        },
        removeTemporary: async (path: string): Promise<void> => {
          try { await fileIo.unlink(path); } catch (cleanupError) {}
        },
        inspect: async (path: string): Promise<NativePhotoDetails> => await this.inspectNativePhoto(path)
      }, inputPath, outputPath, details.motionPhoto === true, stableGrainSeed(inputPath),
        normalized.applePhotographicStyles, normalized.applePhotographicStyles3);
      return { success: true, mode: 'apple', family: 'huawei', edrScale: details.edrScale ?? 0,
        gainMapMax: details.gainMapMax ?? 0, errorMessage: null };
    }
    const report: NativePipelineResult = decodePipelineResult(
      await xdremuxNative.convertPipeline(
        inputPath,
        outputPath,
        settingsToPipelineConfigJson(normalized),
        handle
      )
    );
    if (report.success !== true) {
      if (report.cancelled === true || report.errorMessage === 'conversion cancelled') {
        throw new Error('已取消转换');
      }
      const message: string = this.display(report.errorMessage);
      throw new Error(message === '—' ? 'Rust 转换失败' : message);
    }
    const outputValid: boolean = normalized.outputContainer === 'jpeg'
      ? await xdremuxNative.verifyHdrJpegOutput(outputPath)
      : await xdremuxNative.verifyOutput(outputPath);
    if (!outputValid) {
      throw new Error(normalized.outputContainer === 'jpeg'
        ? 'ISO HDR JPEG 输出结构校验失败'
        : 'ISO HEIC 输出结构校验失败');
    }
    return {
      success: true,
      mode: report.mode ?? modeKeyForSettings(normalized),
      family: report.family ?? null,
      edrScale: report.edrScale ?? 0,
      gainMapMax: report.gainMapMax ?? 0,
      errorMessage: null
    };
  }

  private safePvtStem(displayName: string, fallback: string): string {
    const base: string = livePhotoExportStem(displayName, fallback);
    let cleaned: string = '';
    for (let i: number = 0; i < base.length; i += 1) {
      const ch: string = base.charAt(i);
      const code: number = base.charCodeAt(i);
      const isAlphaNum: boolean = (code >= 48 && code <= 57) ||
        (code >= 65 && code <= 90) ||
        (code >= 97 && code <= 122);
      cleaned += (isAlphaNum || ch === '_' || ch === '-') ? ch : '_';
    }
    return cleaned.length > 0 ? cleaned : fallback;
  }

  private fileSuffixChoiceForName(fileName: string): string {
    const lower: string = fileName.toLowerCase();
    if (lower.endsWith('.zip')) return '压缩包|.zip';
    if (lower.endsWith('.jpg') || lower.endsWith('.jpeg')) return 'JPEG 图像|.jpg';
    return 'HEIF 图像|.heic';
  }

  private batchSuffixChoices(plan: Array<BatchExportEntry>): Array<string> {
    const choices: Array<string> = [];
    for (const entry of plan) {
      const choice: string = this.fileSuffixChoiceForName(entry.fileName);
      if (choices.indexOf(choice) < 0) {
        choices.push(choice);
      }
    }
    return choices.length > 0 ? choices : ['HEIF 图像|.heic'];
  }

  private async detectInputStylesLevel(inputPath: string, details: NativePhotoDetails): Promise<number> {
    if (details.applePhotographicStyles !== true) {
      return 0;
    }
    try {
      const isStyles3: boolean = await xdremuxNative.verifyStyles3Output(inputPath);
      return detectSourceStylesLevel(true, isStyles3);
    } catch (error) {
      return 2;
    }
  }

  private async materializeSandboxFile(sourcePathOrUri: string, itemId: string, extension: string): Promise<string> {
    const context = this.getUIContext().getHostContext();
    if (context === undefined) {
      throw new Error('应用上下文不可用');
    }
    this.inputSerial += 1;
    const inputDirectory: string = context.filesDir + '/inputs';
    const destination: string = inputDirectory + '/input-' + itemId + '-' + String(Date.now()) + '-' +
      String(this.inputSerial) + extension;
    let sourceFd: number = -1;
    try {
      const controller: QueueController = this.getController();
      controller.registerOwnedPath(itemId, destination);
      await controller.persist();
      await this.ensureDirectory(inputDirectory);
      sourceFd = (await fileIo.open(sourcePathOrUri, fileIo.OpenMode.READ_ONLY)).fd;
      await fileIo.copyFile(sourceFd, destination);
      const stat: fileIo.Stat = await fileIo.stat(destination);
      if (stat.size <= 0) {
        throw new Error('沙盒文件为空');
      }
      return destination;
    } catch (error) {
      if (this.queueSandbox !== undefined) {
        try {
          await this.queueSandbox.cleanupOwned([destination]);
        } catch (cleanupError) {}
      }
      throw new Error(this.errorMessage(error));
    } finally {
      if (sourceFd >= 0) {
        try {
          await fileIo.close(sourceFd);
        } catch (closeError) {}
      }
    }
  }

  private async attachMovieSourceToQueueItem(
    controller: QueueController,
    itemId: string,
    stillInputPath: string,
    movieSourceUriOrPath: string
  ): Promise<void> {
    const lower: string = movieSourceUriOrPath.split('?')[0].split('#')[0].toLowerCase();
    const movieExt: string = lower.endsWith('.mp4') ? '.mp4' : '.mov';
    let sandboxMoviePath: string = '';
    let pairResult: NativeAppleLivePairResult;
    try {
      sandboxMoviePath = await this.materializeSandboxFile(movieSourceUriOrPath, itemId, movieExt);
      pairResult = decodeAppleLivePairResult(
        await xdremuxNative.verifyAppleLivePair(stillInputPath, sandboxMoviePath)
      );
    } catch (error) {
      if (sandboxMoviePath && this.queueSandbox !== undefined) {
        try { await this.queueSandbox.cleanupOwned([sandboxMoviePath]); } catch (cleanupError) {}
      }
      if (controller.hasPersistenceError || controller.get(itemId)?.appleLiveMoviePath) {
        throw new Error(this.errorMessage(error));
      }
      controller.setAppleLivePair(itemId, { pairError: '视频读取失败，请重新配对或仅用静帧。' + this.errorMessage(error) });
      return;
    }
    if (!pairResult.paired) {
      if (this.queueSandbox !== undefined) {
        try { await this.queueSandbox.cleanupOwned([sandboxMoviePath]); } catch (cleanupError) {}
      }
      if (controller.get(itemId)?.appleLiveMoviePath) {
        throw new Error('新视频和照片未通过配对验证，已保留原配对');
      }
      const pairUpdate: AppleLivePairUpdate = {
        moviePath: undefined,
        pairError: pairResult.code === 'live_photo_pair_mismatch' ? '照片和视频的实况标识不匹配，请选择同一组素材' :
          '无法验证这组实况，请重新选择配对视频或仅用静帧',
        timestampUs: undefined,
        timestampSource: undefined
      };
      controller.setAppleLivePair(itemId, pairUpdate);
      return;
    }
    const matchedUpdate: AppleLivePairUpdate = {
      moviePath: sandboxMoviePath,
      ownedMoviePath: sandboxMoviePath,
      pairError: undefined,
      timestampUs: pairResult.presentationTimestampUs ?? undefined,
      timestampSource: pairResult.presentationTimestampSource
    };
    controller.setAppleLivePair(itemId, matchedUpdate);
  }

  private async importPvtZipUriToQueue(
    sourceUri: string,
    zipDisplayName: string,
    controller: QueueController
  ): Promise<QueueItem> {
    const context = this.getUIContext().getHostContext();
    if (context === undefined) {
      throw new Error('应用上下文不可用');
    }
    const workDir: string = context.cacheDir + '/import-pvt-' + String(Date.now()) + '-' +
      String(Math.floor(Math.random() * 10000));
    const zipPath: string = workDir + '/bundle.zip';
    const extractDir: string = workDir + '/out';
    let sourceFd: number = -1;
    try {
      await this.ensureDirectory(extractDir);
      sourceFd = (await fileIo.open(sourceUri, fileIo.OpenMode.READ_ONLY)).fd;
      await fileIo.copyFile(sourceFd, zipPath);
      await fileIo.close(sourceFd);
      sourceFd = -1;
      const parts: LivePhotoBundleParts = await unpackLivePhotoBundle(zipPath, zipDisplayName, extractDir);
      const bundleName: string = parts.directory;
      const stillPath: string = extractDir + '/' + bundleName + '/' + parts.still;
      const moviePath: string = extractDir + '/' + bundleName + '/' + parts.movie;
      return await this.enqueueLocalPhoto(controller, stillPath, parts.still, moviePath);
    } finally {
      if (sourceFd >= 0) {
        try { await fileIo.close(sourceFd); } catch (closeError) {}
      }
      try {
        if (await fileIo.access(workDir)) {
          await fileIo.rmdir(workDir);
        }
      } catch (cleanupError) {}
    }
  }

  private async pickAndAttachLiveMovieForItem(item: QueueItem): Promise<void> {
    if (this.queueRunning || this.pageBusy || this.cleanupRunning || item.status === 'running' || item.externalBusy) {
      this.operationStatus = '当前有操作正在进行，暂不能配对实况视频';
      return;
    }
    if (item.inputPath.length === 0) {
      this.operationStatus = '请先等待静帧图片导入完成';
      return;
    }
    const context = this.getUIContext().getHostContext();
    if (context === undefined) {
      this.operationStatus = '应用上下文不可用';
      return;
    }
    const controller: QueueController = this.getController();
    this.pageBusy = true;
    try {
      const options: picker.DocumentSelectOptions = new picker.DocumentSelectOptions();
      options.fileSuffixFilters = ['实况伴随视频|.mov,.mp4'];
      options.maxSelectNumber = 1;
      const documentPicker: picker.DocumentViewPicker = new picker.DocumentViewPicker(context);
      const selected: Array<string> = await documentPicker.select(options);
      if (selected.length === 0) {
        this.operationStatus = '未选择实况视频';
        return;
      }
      controller.beginExternal(item.id);
      try {
        await this.attachMovieSourceToQueueItem(controller, item.id, item.inputPath, selected[0]);
      } finally {
        controller.endExternal(item.id);
      }
      const refreshed: QueueItem | undefined = controller.get(item.id);
      await controller.persist();
      this.operationStatus = refreshed?.appleLiveMoviePath !== undefined
        ? '已配对 Apple 实况视频，可开始转换'
        : (refreshed?.appleLivePairError ?? '实况视频与静帧不匹配');
    } catch (error) {
      this.operationStatus = '配对实况视频失败：' + this.errorMessage(error);
    } finally {
      if (!this.panelVisible) this.toast(this.operationStatus);
      this.pageBusy = false;
      this.syncQueue();
    }
  }

  private async clearAppleLivePairForItem(item: QueueItem): Promise<void> {
    if (this.queueRunning || this.pageBusy || this.cleanupRunning || item.status === 'running' || item.externalBusy) {
      return;
    }
    const controller: QueueController = this.getController();
    try {
      controller.setAppleLivePair(item.id, { moviePath: undefined });
      controller.setAppleLivePhotoMode(item.id, undefined);
      await controller.persist();
      this.operationStatus = '已清除此项目的 Apple 实况视频配对';
    } catch (error) {
      this.operationStatus = '取消配对失败：' + this.errorMessage(error);
    } finally {
      this.syncQueue();
    }
  }

  private async packPvtBundleDirToZipFile(
    bundleDir: string,
    bundleName: string,
    destinationZipPath: string
  ): Promise<void> {
    const files: Array<LivePhotoBundleFile> = [];
    for (const leaf of await fileIo.listFile(bundleDir)) {
      files.push({
        leaf: leaf,
        data: leaf.startsWith('.') ? new Uint8Array(0) : await this.readLocalFile(bundleDir + '/' + leaf)
      });
    }
    const zip: Uint8Array = buildStoredZip(livePhotoBundleZipEntries(bundleName, files), new Date());
    const out: fileIo.File = await fileIo.open(
      destinationZipPath,
      fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC | fileIo.OpenMode.WRITE_ONLY
    );
    try {
      const buffer: ArrayBuffer = zip.buffer.slice(zip.byteOffset, zip.byteOffset + zip.byteLength) as ArrayBuffer;
      let offset: number = 0;
      while (offset < buffer.byteLength) {
        const written: number = await fileIo.write(out.fd, buffer, { offset: offset, length: buffer.byteLength - offset });
        if (written <= 0) {
          throw new Error('写入 .pvt.zip 提前结束');
        }
        offset += written;
      }
    } finally {
      await fileIo.close(out.fd);
    }
  }

  private async executeQueueItem(
    item: QueueItem,
    mode: QueueModeSnapshot,
    reportProgress: (progress: NativeProgress) => void
  ): Promise<QueueResult> {
    let temporaryPath: string = '';
    let finalPath: string = '';
    let tempCacheDir: string = '';
    let handle: number = 0;
    let timer: number = -1;
    try {
      const details: NativePhotoDetails = await this.inspectNativePhoto(item.inputPath);
      const sourceStyles: number = await this.detectInputStylesLevel(item.inputPath, details);
      const sourcePortrait: boolean = details.applePortrait === true;
      const controller: QueueController = this.getController();
      controller.updatePhotoDetails(item.id, item.inputPath, details);
      controller.updateSourceTraits(item.id, sourceStyles, sourcePortrait);
      item.details = details;
      item.sourceStyles = sourceStyles;
      item.sourcePortrait = sourcePortrait;

      const output: PhotoOutput = photoOutput(item, this.settingsFromModeSnapshot(mode), item.appleLivePhotoMode);
      const moviePath: string = item.appleLiveMoviePath ?? '';
      let hasLivePair: boolean = false;
      if (moviePath.length > 0) {
        if (!await fileIo.access(moviePath)) {
          throw new Error('已配对的实况视频文件在沙盒中不存在，请重新配对或清除配对');
        }
        hasLivePair = true;
      }
      const effectiveLiveMode: AppleLivePhotoMode | undefined = output.liveMode;
      const effectiveSettings: NativeSettings = output.settings;
      mode = this.modeSnapshotForSettings(effectiveSettings);
      controller.checkCancellation(item.id);
      const plan: NativeOutputPlan = decodeOutputPlan(
        await xdremuxNative.planOutput(item.inputPath, settingsToPipelineConfigJson(effectiveSettings))
      );
      const admission: PlanAdmissionDecision = evaluatePlanAdmission(plan, effectiveSettings, {
        hasVerifiedAppleLivePair: hasLivePair,
        appleLivePhotoModeOverride: item.appleLivePhotoMode
      });
      if (!admission.admitted) {
        throw new Error(admission.reason);
      }

      const targetExtension: string = effectiveSettings.outputContainer === 'jpeg' ? '.jpg' : '.heic';
      const paths: Array<string> = this.nextOutputPaths(item.id, targetExtension, effectiveLiveMode);
      temporaryPath = paths[0];
      finalPath = paths[1];
      controller.registerOwnedPath(item.id, temporaryPath);
      controller.registerOwnedPath(item.id, finalPath);
      await controller.persist();
      if (temporaryPath === item.inputPath || finalPath === item.inputPath) {
        throw new Error('输出路径不能覆盖输入文件');
      }
      await this.ensureDirectory(this.parentDirectory(finalPath));

      controller.checkCancellation(item.id);
      handle = xdremuxNative.progressBegin();
      if (handle === 0) {
        throw new Error('无法创建转换进度句柄');
      }
      this.activeProgressHandle = handle;
      timer = setInterval(() => {
        try {
          const progress: NativeProgress = xdremuxNative.progressRead(handle) as NativeProgress;
          reportProgress(progress);
        } catch (error) {}
      }, 250);

      let conversion: NativeConversionResult;
      let resultModeKey: string = mode.modeKey;
      let resultModeLabel: string = mode.modeLabel;
      let resultContainer: SettingsOutputContainer = effectiveSettings.outputContainer;

      if (effectiveLiveMode === 'googleHeic' || effectiveLiveMode === 'googleJpeg') {
        const googleTarget: string = effectiveLiveMode === 'googleJpeg' ? 'google-jpeg' : 'google-heic';
        controller.checkCancellation(item.id);
        const googleExport: NativeGoogleMotionExportResult = decodeGoogleMotionExportResult(
          await xdremuxNative.exportGoogleMotionPhoto(
            item.inputPath,
            moviePath,
            temporaryPath,
            googleTarget,
            effectiveSettings.jpegQuality
          )
        );
        if (googleExport.success !== true) {
          throw new Error(googleExport.errorMessage ?? 'Google 动态照片封装失败');
        }
        if (!await xdremuxNative.verifyGoogleMotionPhotoOutput(temporaryPath, googleTarget)) {
          throw new Error('Google 动态照片输出结构校验失败');
        }
        resultContainer = effectiveLiveMode === 'googleJpeg' ? 'jpeg' : 'heic';
        resultModeKey = resultContainer === 'jpeg' ? 'jpeg' : 'oppo';
        resultModeLabel = appleLivePhotoModeLabel(effectiveLiveMode) +
          (resultContainer === 'jpeg' ? ' · 质量 ' + String(effectiveSettings.jpegQuality) + '%' : '');
        conversion = {
          success: true,
          mode: googleTarget,
          family: details.hdrKind ?? 'iso',
          edrScale: details.edrScale ?? 0,
          gainMapMax: details.gainMapMax ?? 0,
          errorMessage: null
        };
      } else if (effectiveLiveMode === 'appleLivePhoto') {
        const context = this.getUIContext().getHostContext();
        if (context === undefined) {
          throw new Error('应用上下文不可用');
        }
        const safeStem: string = this.safePvtStem(item.displayName, 'live');
        const bundleName: string = livePhotoBundleName(safeStem);
        tempCacheDir = context.cacheDir + '/apple-live-pack-' + item.id + '-' + String(Date.now());
        await this.ensureDirectory(tempCacheDir);
        const tempStillPath: string = tempCacheDir + '/' + safeStem + '.heic';
        if (admission.stillNeedsConversion) {
          // The pack directory owns the still and its Huawei intermediates. Only the ZIP belongs to the queue.
          conversion = await this.convertPhotoWithCapabilities(
            item.inputPath, tempStillPath, effectiveSettings, handle, details
          );
        } else {
          await this.copySandboxPath(item.inputPath, tempStillPath);
          conversion = {
            success: true,
            mode: 'apple',
            family: details.hdrKind ?? 'iso',
            edrScale: details.edrScale ?? 0,
            gainMapMax: details.gainMapMax ?? 0,
            errorMessage: null
          };
        }
        controller.checkCancellation(item.id);
        const paired: NativeAppleLivePairExportResult = decodeAppleLivePairExportResult(
          await xdremuxNative.pairAppleLiveMovie(tempStillPath, moviePath, true)
        );
        if (paired.success !== true || paired.bundlePath === undefined || paired.bundlePath.length === 0) {
          throw new Error(paired.errorMessage ?? 'Apple 实况 .pvt 打包失败');
        }
        if (!await xdremuxNative.livePhotoBundleValid(paired.bundlePath)) {
          throw new Error('Apple 实况 .pvt 包结构校验失败');
        }
        await this.packPvtBundleDirToZipFile(paired.bundlePath, bundleName, temporaryPath);
        resultContainer = 'heic';
        resultModeKey = 'apple';
        resultModeLabel = 'Apple 实况（.pvt.zip）';
      } else {
        conversion = await this.convertPhotoWithCapabilities(
          item.inputPath, temporaryPath, effectiveSettings, handle, details, item.id
        );
        resultContainer = effectiveSettings.outputContainer;
      }

      if (!conversion.success) {
        const message: string = this.display(conversion.errorMessage);
        throw new Error(message === '—' ? 'Rust 转换失败' : message);
      }
      const temporaryStat = await fileIo.stat(temporaryPath);
      if (temporaryStat.size <= 0) {
        throw new Error('转换输出为空');
      }
      controller.checkCancellation(item.id);
      await fileIo.rename(temporaryPath, finalPath);
      const finalStat = await fileIo.stat(finalPath);
      if (finalStat.size <= 0) {
        throw new Error('转换输出校验失败');
      }
      return {
        outputPath: finalPath,
        modeKey: resultModeKey,
        modeLabel: resultModeLabel,
        applePhotographicStyles: effectiveSettings.applePhotographicStyles,
        applePhotographicStyles3: effectiveSettings.applePhotographicStyles3,
        outputContainer: resultContainer,
        appleLivePhotoMode: effectiveLiveMode,
        conversion: conversion
      };
    } catch (error) {
      const cleanupPaths: Array<string> = [temporaryPath, finalPath].filter(
        (path: string): boolean => path.length > 0
      );
      if (this.queueSandbox !== undefined && cleanupPaths.length > 0) {
        try {
          await this.queueSandbox.cleanupOwned(cleanupPaths);
        } catch (cleanupError) {}
      }
      throw new Error(this.errorMessage(error));
    } finally {
      if (timer >= 0) {
        clearInterval(timer);
      }
      if (tempCacheDir.length > 0) {
        try {
          if (await fileIo.access(tempCacheDir)) {
            await fileIo.rmdir(tempCacheDir);
          }
        } catch (cleanupError) {}
      }
      if (handle !== 0) {
        if (this.activeProgressHandle === handle) {
          this.activeProgressHandle = 0;
        }
        try {
          xdremuxNative.progressEnd(handle);
        } catch (endError) {}
      }
    }
  }

  private modeSnapshot(): QueueModeSnapshot {
    return this.modeSnapshotForSettings(this.committedSettings);
  }

  private modeSnapshotForSettings(values: NativeSettings): QueueModeSnapshot {
    const settings: NativeSettings = normalizeSettings(cloneSettings(values));
    return {
      modeKey: modeKeyForSettings(settings),
      modeLabel: modeLabel(settings),
      applePhotographicStyles3: settings.applePhotographicStyles3,
      outputContainer: settings.outputContainer,
      jpegQuality: settings.jpegQuality,
      config: {
        oppoCompat: settings.oppoCompat,
        oppoCameraTail: settings.oppoCameraTail,
        strictTmap: 0,
        applePhotographicStyles: settings.applePhotographicStyles ? 1 : 0,
        applePortrait: settings.applePortrait ? 1 : 0
      }
    };
  }

  private settingsFromModeSnapshot(snapshot: QueueModeSnapshot): NativeSettings {
    return settingsFromSnapshot(snapshot, this.committedSettings);
  }

  private async inspectGallerySystemHdr(tile: GalleryPhotoTile, selectionSerial: number): Promise<void> {
    let imageSource: image.ImageSource | undefined = undefined;
    let isHdr: boolean = false;
    let inspectionSucceeded: boolean = false;
    try {
      imageSource = image.createImageSource('file://' + tile.path);
      const imageInfo: image.ImageInfo = await imageSource.getImageInfo();
      isHdr = imageInfo.isHdr === true;
      inspectionSucceeded = true;
    } catch (error) {
      console.warn('System HDR recognition failed for gallery item ' + tile.item.id + ': ' +
        this.errorMessage(error));
    } finally {
      if (imageSource !== undefined) {
        try {
          await imageSource.release();
        } catch (releaseError) {
          // The source is no longer used after reading ImageInfo.
        }
      }
    }
    if (inspectionSucceeded) this.gallerySystemHdrCache.set(tile.item.id, isHdr);
    if (selectionSerial === this.gallerySelectionSerial && this.galleryCurrentItem?.id === tile.item.id) {
      this.gallerySystemImageIsHdr = isHdr;
      if (isHdr) this.scheduleGallerySdrPrepare(tile.item.id);
    }
  }

  /**
   * The SDR comparison is on screen for this photo. Its HDR layer is hidden
   * meanwhile, not removed: while HDR content is on screen the system raises
   * the screen brightness, and the SDR layer drawn over it came out brighter
   * than the HDR photo instead of dimmer.
   */
  private galleryShowsSdrCompare(itemId: string): boolean {
    return itemId === this.galleryCurrentItem?.id && this.gallerySdrCompareActive;
  }

  /** Holding the photo shows its SDR rendition, with or without the chrome. */
  private canCompareGallerySdr(): boolean {
    return this.galleryDetailVisible && this.galleryCurrentItem !== undefined &&
      this.gallerySandboxPath.length > 0 && this.gallerySystemImageIsHdr;
  }

  private wantsGallerySdrCompare(): boolean {
    return this.gallerySdrCompareHolding || this.gallerySdrCompareLocked;
  }

  /** Show the SDR rendition while the photo is held or the button toggles SDR. */
  private beginGallerySdrCompare(): void {
    if (!this.canCompareGallerySdr()) return;
    const itemId: string = this.galleryCurrentItem?.id ?? '';
    this.gallerySdrCompareHolding = true;
    if (this.gallerySdrCompareActive) return;
    if (this.gallerySdrPixelMapItemId === itemId && this.gallerySdrPixelMap !== undefined) {
      this.gallerySdrCompareActive = true;
      return;
    }
    // Shown when the decode (already running, or started now) finishes.
    this.gallerySdrCompareLoading = true;
    void this.prepareGallerySdrCompare();
  }

  /** A moment after an HDR photo becomes current, decode its SDR comparison; quick swipes cancel it. */
  private scheduleGallerySdrPrepare(itemId: string): void {
    if (this.gallerySdrPrepareTimer >= 0) clearTimeout(this.gallerySdrPrepareTimer);
    this.gallerySdrPrepareTimer = setTimeout((): void => {
      this.gallerySdrPrepareTimer = -1;
      if (this.galleryCurrentItem?.id === itemId) void this.prepareGallerySdrCompare();
    }, GALLERY_SDR_PREPARE_DELAY_MS);
  }

  /**
   * Decode the SDR comparison at screen size, as sharp as the HDR frame whose
   * Image also decodes at screen size. It is an explicit SDR decode into a
   * PixelMap: a second Image on the same file (tried before) can end up with
   * the HDR Image's decode, and then HDR and SDR look the same. Dimming the HDR
   * Image itself with hdrBrightness(0) (API 19) was also tried on the device and
   * showed no visible change.
   */
  private async prepareGallerySdrCompare(): Promise<void> {
    const itemId: string = this.galleryCurrentItem?.id ?? '';
    const path: string = this.gallerySandboxPath;
    if (itemId.length === 0 || path.length === 0 || !this.canCompareGallerySdr()) return;
    if (this.gallerySdrPixelMapItemId === itemId && this.gallerySdrPixelMap !== undefined) return;
    if (this.gallerySdrDecodingItemId === itemId) return;
    this.gallerySdrDecodingItemId = itemId;
    this.gallerySdrDecodeSerial += 1;
    const serial: number = this.gallerySdrDecodeSerial;
    const screenLongEdge: number = Math.max(1, Math.ceil(this.getUIContext().vp2px(
      Math.max(this.galleryViewportWidth, this.galleryViewportHeight))));
    let pixelMap: image.PixelMap | undefined = undefined;
    try {
      const decoded: GalleryDecodedImage = await decodeGalleryPixelMap(path,
        (width: number, height: number): GallerySize => galleryLongEdgeDecodeSize(width, height, screenLongEdge));
      pixelMap = decoded.pixelMap;
      if (serial !== this.gallerySdrDecodeSerial || this.galleryCurrentItem?.id !== itemId) return;
      this.setGallerySdrPixelMap(itemId, pixelMap);
      pixelMap = undefined;
      if (this.wantsGallerySdrCompare()) this.activateGallerySdrCompareAfterDraw(itemId);
    } catch (error) {
      if (serial === this.gallerySdrDecodeSerial && this.wantsGallerySdrCompare()) {
        this.galleryStatus = 'SDR 对比加载失败：' + this.errorMessage(error);
        this.gallerySdrCompareLocked = false;
        this.gallerySdrCompareHolding = false;
        this.gallerySdrCompareActive = false;
      }
    } finally {
      if (serial === this.gallerySdrDecodeSerial) {
        this.gallerySdrDecodingItemId = '';
        this.gallerySdrCompareLoading = false;
      }
      if (pixelMap !== undefined) {
        try {
          await pixelMap.release();
        } catch (releaseError) {
          // A decode for a photo that is no longer shown.
        }
      }
    }
  }

  private setGallerySdrPixelMap(itemId: string, pixelMap: image.PixelMap | undefined): void {
    const previous: image.PixelMap | undefined = this.gallerySdrPixelMap;
    this.gallerySdrPixelMap = pixelMap;
    this.gallerySdrPixelMapItemId = pixelMap === undefined ? '' : itemId;
    // The old frame may still be drawn once more.
    if (previous !== undefined && previous !== pixelMap) {
      setTimeout((): void => {
        void previous.release();
      }, 180);
    }
  }

  /**
   * The photo is held while its SDR decode finishes. The SDR layer mounts with
   * the PixelMap; hide the HDR layer only once that layer has been drawn, two
   * frames later, or no layer is drawn for a frame and the photo flashes black.
   */
  private activateGallerySdrCompareAfterDraw(itemId: string): void {
    const uiContext: UIContext = this.getUIContext();
    uiContext.postFrameCallback(new AfterFrames(uiContext, 2, (): void => {
      if (this.wantsGallerySdrCompare() && this.gallerySdrPixelMapItemId === itemId &&
        this.galleryCurrentItem?.id === itemId) {
        this.gallerySdrCompareActive = true;
      }
    }));
  }

  private endGallerySdrCompare(): void {
    this.gallerySdrCompareHolding = false;
    if (!this.gallerySdrCompareLocked) {
      this.gallerySdrCompareLoading = false;
      this.gallerySdrCompareActive = false;
    }
  }

  /** The photo changed or the detail closed: drop the comparison and its decode. */
  private resetGallerySdrCompare(): void {
    this.gallerySdrCompareLocked = false;
    this.gallerySdrButtonDownAt = 0;
    this.gallerySdrButtonTouchHadLocked = false;
    this.endGallerySdrCompare();
    if (this.gallerySdrPrepareTimer >= 0) {
      clearTimeout(this.gallerySdrPrepareTimer);
      this.gallerySdrPrepareTimer = -1;
    }
    this.gallerySdrDecodeSerial += 1;
    this.gallerySdrDecodingItemId = '';
    this.setGallerySdrPixelMap('', undefined);
  }

  private canConvertGalleryPhotoDirectly(): boolean {
    return this.galleryLibraryReady && this.galleryLibrary !== undefined && this.galleryCurrentItem !== undefined &&
      this.gallerySandboxPath.length > 0 && this.galleryDetails !== undefined &&
      this.galleryClassification !== undefined && this.galleryCanConvertInSelectedMode() && this.settingsLoaded &&
      !this.galleryImporting && !this.galleryQueuePreparing && !this.pageBusy && !this.queueRunning &&
      !this.cleanupRunning && !this.batchExportRunning && !this.settingsSaving && !this.livePhotoPairing &&
      !this.livePhotoPairExporting && !this.motionSplitting && !this.motionInspecting;
  }

  /** A Motion Photo converted to Apple HEIC keeps its Live part only through the queue. */
  private gallerySingleConvertNeedsQueue(): boolean {
    if (this.galleryDetails?.motionPhoto !== true) return false;
    try {
      return this.galleryEffectiveSettings().outputMode === 'apple' &&
        this.galleryEffectiveSettings().outputContainer === 'heic';
    } catch (error) {
      return false;
    }
  }

  private galleryPlanInput(): PhotoPlanInput {
    return {
      id: this.galleryCurrentItem?.id ?? '',
      inputPath: this.gallerySandboxPath,
      displayName: this.galleryCurrentItem?.displayName ?? '',
      details: this.galleryDetails,
      classification: this.galleryClassification,
      sourcePortrait: this.galleryDetails?.applePortrait === true
    };
  }

  private galleryEffectiveSettings(): NativeSettings {
    return photoSettings(this.galleryPlanInput(), this.galleryPhotoSettingsView);
  }

  private async refreshGalleryPlan(): Promise<void> {
    const path: string = this.gallerySandboxPath;
    const tileId: string = this.galleryCurrentItem?.id ?? '';
    const selectionSerial: number = this.gallerySelectionSerial;
    this.galleryPlan = undefined;
    if (path.length === 0 || tileId.length === 0) return;
    const effective: NativeSettings = this.galleryEffectiveSettings();
    let plan: NativeOutputPlan;
    try {
      plan = decodeOutputPlan(await xdremuxNative.planOutput(path, settingsToPipelineConfigJson(effective)));
    } catch (error) {
      plan = { success: false, errorMessage: this.errorMessage(error) };
    }
    if (selectionSerial !== this.gallerySelectionSerial || this.galleryCurrentItem?.id !== tileId ||
      !settingsEqual(effective, this.galleryEffectiveSettings())) return;
    this.galleryPlan = plan;
  }

  private galleryCanConvertInSelectedMode(): boolean {
    if (this.galleryDetails === undefined || this.galleryClassification === undefined) return false;
    const settings: NativeSettings = this.galleryEffectiveSettings();
    if (this.galleryPlan !== undefined) {
      return evaluatePlanAdmission(this.galleryPlan, settings).admitted;
    }
    return false;
  }

  private galleryConversionUnavailableMessage(): string {
    if (this.galleryDetails === undefined || this.galleryClassification === undefined || this.galleryImporting ||
      this.galleryPlan === undefined) {
      return '照片信息仍在读取，请稍后再试';
    }
    if (this.galleryPlan !== undefined) {
      const decision: PlanAdmissionDecision = evaluatePlanAdmission(this.galleryPlan, this.galleryEffectiveSettings());
      if (!decision.admitted && decision.reason.length > 0) {
        return decision.reason;
      }
    }
    return '当前输出设置暂不适用于此照片';
  }

  private galleryPhotoModeSnapshot(): QueueModeSnapshot {
    if (!this.galleryCanConvertInSelectedMode()) {
      throw new Error(this.galleryConversionUnavailableMessage());
    }
    return this.modeSnapshotForSettings(this.galleryEffectiveSettings());
  }

  private galleryPhotoSettingsSummary(): string {
    try {
      return modeLabel(this.galleryEffectiveSettings());
    } catch (error) {
      return '设置无效';
    }
  }

  private async cleanupQueueItem(item: QueueItem): Promise<void> {
    const sandbox: HarmonyQueueSandbox | undefined = this.queueSandbox;
    if (sandbox === undefined) {
      throw new Error('沙盒尚未加载');
    }
    // QueueSandbox validates every path and uses lstat on both directory and
    // leaf, so source URIs and files belonging to another task are untouched.
    await sandbox.cleanupOwned(item.ownedPaths.slice());
  }

  private async materializeUri(sourceUri: string, itemId: string): Promise<string> {
    const context = this.getUIContext().getHostContext();
    if (context === undefined) {
      throw new Error('应用上下文不可用');
    }
    this.inputSerial += 1;
    const inputDirectory: string = context.filesDir + '/inputs';
    // The shared planner checks Huawei metadata for .heic / .heif paths.
    const suffix: string = this.galleryFileSuffixFromUri(sourceUri);
    const destination: string = inputDirectory + '/input-' + itemId + '-' + String(Date.now()) + '-' +
      String(this.inputSerial) + (suffix === '.heic' || suffix === '.heif' ? suffix : '.photo');
    let sourceFd: number = -1;
    try {
      // Reserve the generated path before any copy operation so a partial
      // destination remains owned by this queue item if a later step fails.
      const controller: QueueController = this.getController();
      controller.registerOwnedPath(itemId, destination);
      // Persist ownership before a URI copy can create a partial file.
      await controller.persist();
      await this.ensureDirectory(inputDirectory);
      sourceFd = (await fileIo.open(sourceUri, fileIo.OpenMode.READ_ONLY)).fd;
      await fileIo.copyFile(sourceFd, destination);
      const stat = await fileIo.stat(destination);
      if (stat.size <= 0) {
        throw new Error('沙盒照片为空');
      }
      return destination;
    } catch (error) {
      if (this.queueSandbox !== undefined) {
        try {
          await this.queueSandbox.cleanupOwned([destination]);
        } catch (cleanupError) {
          // Preserve the source/copy error; explicit item removal retries it.
        }
      }
      throw new Error(this.errorMessage(error));
    } finally {
      if (sourceFd >= 0) {
        try {
          await fileIo.close(sourceFd);
        } catch (closeError) {
          // Preserve the copy error if one already occurred.
        }
      }
    }
  }

  private async loadGalleryLibrary(): Promise<void> {
    if (this.galleryLoading && this.galleryLibraryReady) return;
    const context = this.getUIContext().getHostContext();
    if (context === undefined) {
      this.galleryLoadError = '应用上下文不可用，无法打开本地图库';
      this.galleryLoading = false;
      return;
    }
    this.galleryLoading = true;
    this.galleryLoadError = '';
    try {
      if (this.galleryLibrary === undefined) {
        this.galleryLibrary = new HarmonyGalleryLibrary(context.filesDir);
      }
      const items: Array<GalleryLibraryItem> = await this.galleryLibrary.load();
      this.galleryPhotos = items.map((item: GalleryLibraryItem): GalleryPhotoTile => ({
        item: item,
        path: this.galleryLibrary?.pathFor(item) ?? galleryItemPath(context.filesDir + '/xdremux-gallery', item)
      }));
      this.galleryLoadedPreviewIds = [];
      // Before the first grid frame, so built tiles start from their thumbnails.
      await this.loadGalleryThumbnails(context.filesDir + '/' + GALLERY_LIBRARY_DIRECTORY);
      this.gallerySwiperDataSource.replaceAll(this.galleryPhotos);
      this.galleryMediaCount = items.length;
      this.galleryLibraryReady = true;
      this.galleryStatus = this.galleryLibrary.recoveredOnLoad
        ? '本地图库索引已损坏，已按备份和现有照片文件恢复 ' + String(items.length) + ' 张'
        : items.length > 0
          ? '本地图库已加载 ' + String(items.length) + ' 张照片'
          : '导入照片后会保存在 XDRemux 本地图库中';
      if (this.galleryLibrary.recoveredOnLoad) {
        this.getUIContext().getPromptAction().showToast({ message: this.galleryStatus });
      }
    } catch (error) {
      this.galleryLibraryReady = false;
      this.galleryLoadError = '读取本地图库失败：' + this.errorMessage(error);
    } finally {
      this.galleryLoading = false;
    }
  }

  /**
   * Index the grid thumbnails. Without them (the folder cannot be used) the
   * grid falls back to decoding originals, as before.
   */
  private async loadGalleryThumbnails(galleryRoot: string): Promise<void> {
    if (this.galleryThumbnails === undefined) {
      const created: GalleryThumbnailStore = new GalleryThumbnailStore(galleryRoot);
      created.setListener((itemId: string, info: GalleryThumbnailInfo | undefined): void => {
        this.onGalleryThumbnailSettled(itemId, info);
      });
      created.setPaused(!this.pageVisible);
      this.galleryThumbnails = created;
    }
    const store: GalleryThumbnailStore = this.galleryThumbnails;
    try {
      await store.load(this.galleryPhotos.map((tile: GalleryPhotoTile): GalleryThumbnailSource => {
        const source: GalleryThumbnailSource = { id: tile.item.id, path: tile.path };
        return source;
      }));
    } catch (error) {
      store.dispose();
      if (this.galleryThumbnails === store) this.galleryThumbnails = undefined;
      this.galleryThumbnailVersion += 1;
      return;
    }
    // Thumbnail names carry each photo's displayed size, so detail frames
    // have their aspect ratio before any original is decoded.
    let sizesAdded: boolean = false;
    store.forEachKnown((itemId: string, info: GalleryThumbnailInfo): void => {
      if (this.galleryDecodedDimensionsCache.has(itemId)) return;
      this.galleryDecodedDimensionsCache.set(itemId, [info.width, info.height]);
      sizesAdded = true;
    });
    if (sizesAdded) this.galleryDimensionsVersion += 1;
    this.galleryThumbnailVersion += 1;
    // Let the first screen settle, then fill in the rest of the library.
    const ids: Array<string> = this.galleryPhotos.map((tile: GalleryPhotoTile): string => tile.item.id);
    setTimeout((): void => {
      if (this.galleryThumbnails === store) store.startBackground(ids);
    }, 1500);
  }

  private onGalleryThumbnailSettled(itemId: string, info: GalleryThumbnailInfo | undefined): void {
    if (info !== undefined && !this.galleryDecodedDimensionsCache.has(itemId)) {
      this.cacheGalleryDecodedDimensions(itemId, info.width, info.height);
    }
    // Unbuilt tiles read the store when they are built; only live ones need a refresh.
    if (!this.galleryGridLiveIds.has(itemId)) return;
    this.getUIContext().animateTo({ duration: 160, curve: Curve.EaseOut }, () => {
      this.galleryThumbnailVersion += 1;
    });
  }

  /** The tile's thumbnail file, or '' while it is being made or when there is none. */
  private galleryGridThumbnailPath(itemId: string): string {
    // Reading the version ties grid tiles to thumbnail updates.
    if (this.galleryThumbnailVersion < 0) return '';
    return this.galleryThumbnails?.lookup(itemId)?.path ?? '';
  }

  /** No thumbnail can be made for this photo (or thumbnails are off): show the original. */
  private galleryGridShowsOriginal(itemId: string): boolean {
    if (this.galleryThumbnailVersion < 0) return false;
    return this.galleryThumbnails === undefined || this.galleryThumbnails.hasFailed(itemId);
  }

  private onGalleryGridTileAppear(tile: GalleryPhotoTile): void {
    this.galleryGridLiveIds.add(tile.item.id);
    this.galleryThumbnails?.request(tile.item.id, tile.path);
  }

  private onGalleryGridTileDisappear(itemId: string): void {
    this.galleryGridLiveIds.delete(itemId);
    this.galleryThumbnails?.cancel(itemId);
  }

  private onGalleryGridThumbnailError(itemId: string): void {
    this.galleryThumbnails?.invalidate(itemId);
    this.galleryThumbnailVersion += 1;
  }

  private async importGalleryPhotos(): Promise<void> {
    if (this.galleryImporting || this.galleryLoading || this.pageBusy || this.queueRunning) return;
    if (!this.galleryLibraryReady || this.galleryLibrary === undefined) {
      this.galleryLoadError = '本地图库尚未就绪，请先重新加载';
      return;
    }
    this.galleryImporting = true;
    this.pageBusy = true;
    this.galleryLoadError = '';
    this.galleryStatus = '正在打开照片选择器…';
    let imported: number = 0;
    let failed: number = 0;
    try {
      const pickerView: photoAccessHelper.PhotoViewPicker = new photoAccessHelper.PhotoViewPicker();
      // The system picker grants access only to the chosen assets. Request
      // API 26 originals, then persist a physical copy before any Rust call.
      const selection: photoAccessHelper.PhotoSelectResult =
        await pickerView.select(this.galleryPhotoPickerOptions);
      const selected: Array<string> = selection.photoUris;
      if (selected.length === 0) {
        this.galleryStatus = '未选择照片';
        return;
      }
      for (let index: number = 0; index < selected.length; index += 1) {
        try {
          const displayName: string = this.displayNameFromUri(selected[index], index);
          const item: GalleryLibraryItem = await this.galleryLibrary.importPhoto(selected[index], displayName);
          const tile: GalleryPhotoTile = { item: item, path: this.galleryLibrary.pathFor(item) };
          this.galleryPhotos = [tile, ...this.galleryPhotos];
          this.gallerySwiperDataSource.replaceAll(this.galleryPhotos);
          this.galleryMediaCount += 1;
          imported += 1;
        } catch (error) {
          failed += 1;
        }
      }
      this.galleryStatus = '已导入 ' + String(imported) + ' 张照片' +
        (failed > 0 ? '，失败 ' + String(failed) + ' 张' : '') +
        '；原图保存在应用本地';
    } catch (error) {
      this.galleryStatus = '导入失败：' + this.errorMessage(error);
    } finally {
      this.pageBusy = false;
      this.galleryImporting = false;
    }
  }

  @Available({ minApiVersion: '26.0.0' })
  private async enqueueAllGalleryPhotos(): Promise<void> {
    if (!this.canEditQueue() || !this.galleryLibraryReady || this.galleryPhotos.length === 0) {
      this.galleryStatus = this.galleryPhotos.length === 0
        ? '本地图库没有可加入队列的照片'
        : '队列或本地图库尚未就绪，请稍后重试';
      this.queueFilter = 'all';
      this.photoOpen = false;
      this.mainTab = MainTab.Convert;
      return;
    }

    const queue: QueueController = this.getController();
    const tiles: Array<GalleryPhotoTile> = this.galleryPhotos.slice();
    let added: number = 0;
    let skipped: number = 0;
    let failed: number = 0;
    this.galleryQueuePreparing = true;
    this.pageBusy = true;
    this.galleryStatus = '正在检查本地图库并加入可转换照片…';
    try {
      for (const tile of tiles) {
        if (queue.hasPersistenceError || this.queueRecoveryRequired) {
          failed += tiles.length - added - skipped - failed;
          break;
        }
        if (queue.items().some((item: QueueItem): boolean => item.sourceUri === tile.path)) {
          skipped += 1;
          continue;
        }

        let item: QueueItem | undefined = undefined;
        let locked: boolean = false;
        try {
          let inspection: GalleryPhotoInspection | undefined = this.galleryInspectionCache.get(tile.item.id);
          if (inspection === undefined) {
            const details: NativePhotoDetails = await this.inspectNativePhoto(tile.path);
            if (!details.success) throw new Error(this.display(details.errorMessage));
            const classification: NativeClassificationResult =
              await xdremuxNative.classify(tile.path) as NativeClassificationResult;
            inspection = {
              details: details,
              classification: classification,
              displayImageWidth: this.galleryDecodedDimensionsCache.get(tile.item.id)?.[0] ?? 0,
              displayImageHeight: this.galleryDecodedDimensionsCache.get(tile.item.id)?.[1] ?? 0
            };
            this.galleryInspectionCache.set(tile.item.id, inspection);
          }

          const savedSettings: NativeSettings | undefined = this.galleryPhotoSettings.get(tile.item.id);
          const settings: NativeSettings = photoSettings({
            id: tile.item.id,
            displayName: tile.item.displayName,
            inputPath: tile.path,
            details: inspection.details,
            classification: inspection.classification,
            sourcePortrait: inspection.details.applePortrait === true
          }, savedSettings ?? this.committedSettings);
          const plan: NativeOutputPlan = decodeOutputPlan(
            await xdremuxNative.planOutput(tile.path, settingsToPipelineConfigJson(settings))
          );
          const admission: PlanAdmissionDecision = evaluatePlanAdmission(plan, settings);
          if (!admission.admitted) {
            skipped += 1;
            continue;
          }

          const stylesLevel: number = inspection.sourceStyles ??
            await this.detectInputStylesLevel(tile.path, inspection.details);
          item = queue.add({
            displayName: tile.item.displayName,
            sourceUri: tile.path,
            sourceStyles: stylesLevel,
            sourcePortrait: inspection.details.applePortrait === true,
            modeOverride: savedSettings === undefined ? undefined : this.modeSnapshotForSettings(settings)
          });
          queue.beginExternal(item.id);
          locked = true;
          await queue.persist();
          const prepared: QueuePrepared = await this.prepareQueueItem(item);
          queue.setPrepared(item.id, prepared.inputPath, prepared.details, prepared.classification);
          queue.updateSourceTraits(item.id, stylesLevel, prepared.details.applePortrait === true);
          await queue.persist();
          added += 1;
        } catch (error) {
          failed += 1;
          const message: string = this.errorMessage(error);
          if (item !== undefined && locked && !queue.hasPersistenceError &&
            !(error instanceof QueuePersistenceError)) {
            try {
              queue.markPreparationFailed(item.id, message);
              await queue.persist();
            } catch (persistError) {
              this.queueError = '批量加入队列时保存失败：' + this.errorMessage(persistError);
            }
          } else if (queue.hasPersistenceError || error instanceof QueuePersistenceError) {
            this.queueError = '批量加入队列时保存失败：' + message + '；请先重试保存队列';
            break;
          }
        } finally {
          if (item !== undefined && locked) queue.endExternal(item.id);
          this.syncQueue();
        }
      }
    } finally {
      this.galleryQueuePreparing = false;
      this.pageBusy = false;
      this.queueFilter = 'all';
      this.photoOpen = false;
      this.mainTab = MainTab.Convert;
      this.syncQueue();
    }

    this.operationStatus = '本地图库加入队列：新增 ' + String(added) + ' 张，已存在或当前设置不可转换 ' +
      String(skipped) + ' 张' + (failed > 0 ? '，失败 ' + String(failed) + ' 张' : '');
    this.galleryStatus = this.operationStatus;
    if (failed > 0 || skipped > 0) this.importReport = this.operationStatus;
    else this.toast(this.operationStatus);
  }

  private async inspectGallerySelection(
    tile: GalleryPhotoTile,
    openDetail: boolean = false,
    delayHdrReveal: boolean = false
  ): Promise<void> {
    if (tile.path.length === 0) return;
    if (this.gallerySdrPixelMapItemId !== tile.item.id) {
      this.resetGallerySdrCompare();
    } else {
      this.endGallerySdrCompare();
    }
    const selectionSerial: number = this.gallerySelectionSerial + 1;
    this.gallerySelectionSerial = selectionSerial;
    this.clearGalleryDetailImageRevealTimer();
    this.clearGalleryPhotoHeaderRefreshTimer();
    const shouldOpenDetail: boolean = openDetail && !this.galleryDetailVisible;
    this.galleryDetailSelectionUsesDelayedReveal = delayHdrReveal;
    this.galleryDetailSelectionIsSwipe = delayHdrReveal && !shouldOpenDetail && this.galleryDetailVisible;
    const cachedInspection: GalleryPhotoInspection | undefined = this.galleryInspectionCache.get(tile.item.id);
    if (shouldOpenDetail && cachedInspection === undefined) {
      this.galleryPhotoHeaderModel = '';
      this.galleryPhotoHeaderMode = '';
    }
    const cachedSystemHdr: boolean | undefined = this.gallerySystemHdrCache.get(tile.item.id);
    this.gallerySystemImageIsHdr = cachedSystemHdr === true;
    if (this.gallerySystemImageIsHdr) this.scheduleGallerySdrPrepare(tile.item.id);
    if (shouldOpenDetail) {
      // A decoded image from a previous visit does not guarantee the newly
      // mounted HDR Image already has a frame to draw. Keep the SDR preview
      // through the detail entrance until this particular render completes.
      this.galleryDetailLoadedImageId = '';
    } else if (tile.item.id !== this.galleryCurrentItem?.id) {
      // Non-delayed selection paths may reuse a previously decoded HDR frame.
      this.galleryDetailLoadedImageId = this.galleryDetailDecodedImageIds.has(tile.item.id) ? tile.item.id : '';
    }
    if (shouldOpenDetail) {
      this.galleryHeroFallbackItemId = tile.item.id;
    } else if (tile.item.id !== this.galleryCurrentItem?.id) {
      // The low-resolution hero preview must not follow a swipe selection.
      this.galleryHeroFallbackItemId = '';
    }
    this.galleryZoomScale = 1;
    this.galleryPanOffsetX = 0;
    this.galleryPanOffsetY = 0;
    this.galleryDismissOffsetY = 0;
    this.galleryGestureAxis = 'none';
    this.galleryCurrentItem = tile.item;
    const cachedDimensions: Array<number> | undefined = this.galleryDecodedDimensionsCache.get(tile.item.id);
    this.galleryDisplayImageWidth = cachedDimensions?.[0] ?? 0;
    this.galleryDisplayImageHeight = cachedDimensions?.[1] ?? 0;
    const existingQueueItem: QueueItem | undefined = this.queueItems.find(
      (item: QueueItem): boolean => item.sourceUri === tile.path && !hasLivePair(item) && !item.appleLivePairError
    );
    this.galleryQueueItemId = existingQueueItem?.id ?? '';
    const stored: NativeSettings | undefined = this.galleryPhotoSettings.get(tile.item.id);
    this.galleryPhotoSettingsView = cloneSettings(stored ?? this.committedSettingsView);
    this.galleryImporting = cachedInspection === undefined;
    this.galleryDetails = cachedInspection?.details;
    this.galleryClassification = cachedInspection?.classification;
    this.galleryPlan = undefined;
    this.gallerySandboxPath = tile.path;
    if (cachedSystemHdr === undefined) void this.inspectGallerySystemHdr(tile, selectionSerial);
    this.galleryCopiedBytes = 0;
    this.galleryMimeType = tile.item.mimeType.length > 0
      ? tile.item.mimeType
      : galleryMimeTypeForExtension(tile.item.extension);
    this.galleryStatus = cachedInspection === undefined
      ? '正在读取本地原图信息…'
      : '已读取本地原图 ' + this.galleryFormatLabel() + ' · ' +
        String(cachedInspection.details.width ?? 0) + ' × ' + String(cachedInspection.details.height ?? 0);
    if (shouldOpenDetail) {
      // The backdrop darkens together with the shared-element flight (see
      // tryStartGalleryHeroTransition), not at the tap: the preview and
      // metadata take a moment, and the gallery used to turn black before the
      // photo started to move.
      this.galleryHeroBackdropOpacity = 0;
      if (this.galleryStatusBarResetTimer >= 0) {
        clearTimeout(this.galleryStatusBarResetTimer);
        this.galleryStatusBarResetTimer = -1;
      }
      this.galleryPanelHeight = GALLERY_DETAIL_PANEL_COLLAPSED_HEIGHT;
      this.galleryChromeVisible = true;
      this.galleryHeroPreloadItemId = tile.item.id;
      this.galleryHeroPlaceholderReady = false;
      this.galleryHeroMetadataReady = false;
      this.galleryHeroPreloadPending = true;
      this.touchGalleryThumbnail(tile);
      this.galleryHeroPlaceholderReady = this.galleryHeroPreviewItemId === tile.item.id &&
        this.galleryHeroPreviewPixelMap !== undefined;
      if (!this.galleryHeroPlaceholderReady) {
        this.galleryHeroPreviewDecodeFailedIds.delete(tile.item.id);
        void this.decodeGalleryHeroPreview(tile, selectionSerial);
      }
    }
    if (cachedInspection !== undefined) {
      this.galleryPhotoSettingsView = this.galleryEffectiveSettings();
      void this.refreshGalleryPlan();
      this.galleryCopiedBytes = tile.item.size;
      this.scheduleGalleryPhotoHeaderRefresh(tile.item.id, selectionSerial);
      if (shouldOpenDetail) {
        this.galleryHeroMetadataReady = true;
        this.tryStartGalleryHeroTransition(tile.item.id);
      }
      return;
    }
    try {
      const stat: fileIo.Stat = await fileIo.lstat(tile.path);
      if (stat.isSymbolicLink() || !stat.isFile() || stat.size !== tile.item.size || stat.size <= 0) {
        throw new Error('本地图库原图缺失或大小不匹配');
      }
      if (selectionSerial !== this.gallerySelectionSerial) return;
      this.galleryCopiedBytes = stat.size;
      const details: NativePhotoDetails = await this.inspectNativePhoto(tile.path);
      if (!details.success) throw new Error(this.display(details.errorMessage));
      if (selectionSerial !== this.gallerySelectionSerial) return;
      this.galleryDetails = details;
      this.galleryPhotoSettingsView = this.galleryEffectiveSettings();
      if (shouldOpenDetail) {
        this.galleryHeroMetadataReady = true;
        this.tryStartGalleryHeroTransition(tile.item.id);
      }
      const classification: NativeClassificationResult =
        await xdremuxNative.classify(tile.path) as NativeClassificationResult;
      if (selectionSerial !== this.gallerySelectionSerial) return;
      const stylesLevel: number = await this.detectInputStylesLevel(tile.path, details);
      if (selectionSerial !== this.gallerySelectionSerial) return;
      this.galleryClassification = classification;
      await this.refreshGalleryPlan();
      if (selectionSerial !== this.gallerySelectionSerial) return;
      this.galleryInspectionCache.set(tile.item.id, {
        details: details,
        classification: classification,
        displayImageWidth: this.galleryDecodedDimensionsCache.get(tile.item.id)?.[0] ?? 0,
        displayImageHeight: this.galleryDecodedDimensionsCache.get(tile.item.id)?.[1] ?? 0,
        sourceStyles: stylesLevel,
        sourcePortrait: details.applePortrait === true
      });
      this.galleryStatus = '已读取本地原图 ' + this.galleryFormatLabel() + ' · ' +
        String(details.width ?? 0) + ' × ' + String(details.height ?? 0);
      this.scheduleGalleryPhotoHeaderRefresh(tile.item.id, selectionSerial);
    } catch (error) {
      if (selectionSerial === this.gallerySelectionSerial) {
        this.galleryStatus = '读取本地照片失败：' + this.errorMessage(error);
        this.scheduleGalleryPhotoHeaderRefresh(tile.item.id, selectionSerial, true);
        if (shouldOpenDetail) {
          this.galleryHeroMetadataReady = true;
          this.tryStartGalleryHeroTransition(tile.item.id);
        }
      }
    } finally {
      if (selectionSerial === this.gallerySelectionSerial) this.galleryImporting = false;
    }
  }

  private galleryFileSuffixFromUri(uri: string): string {
    const path: string = uri.split('?')[0].split('#')[0].toLowerCase();
    const dot: number = path.lastIndexOf('.');
    if (dot < 0) return '.img';
    const extension: string = path.substring(dot);
    return extension.length > 1 && extension.length <= 13 ? extension : '.img';
  }

  private cancelGalleryInspection(): void {
    // Invalidate stale reads and release their UI lock together. Their finally
    // blocks intentionally cannot clear a newer selection's loading state.
    this.gallerySelectionSerial += 1;
    this.galleryImporting = false;
  }

  private openGalleryTile(tile: GalleryPhotoTile): void {
    if (this.galleryImporting) return;
    this.galleryStatus = '正在读取 ' + tile.item.displayName + '…';
    void this.inspectGallerySelection(tile, true, true);
  }

  private tryStartGalleryHeroTransition(itemId: string): void {
    if (!this.galleryHeroPreloadPending || itemId !== this.galleryHeroPreloadItemId ||
      itemId !== this.galleryCurrentItem?.id || !this.galleryHeroPlaceholderReady ||
      !this.galleryHeroMetadataReady || this.galleryViewportWidth <= 0 || this.galleryViewportHeight <= 0) return;
    if (this.galleryHeroPreviewItemId !== itemId || this.galleryHeroPreviewPixelMap === undefined) {
      if (!this.galleryThumbnailPixelMapCache.has(itemId) &&
        !this.galleryThumbnailDecodeFailedIds.includes(itemId)) return;
    }
    this.galleryHeroPreloadPending = false;
    this.galleryHeroPreloadItemId = '';
    this.galleryHeroPlaceholderReady = false;
    this.galleryHeroMetadataReady = false;
    this.galleryChromeToggleBlockedUntil = Date.now() + 650;
    if (this.galleryHeroBackdropResetTimer >= 0) {
      clearTimeout(this.galleryHeroBackdropResetTimer);
      this.galleryHeroBackdropResetTimer = -1;
    }
    this.galleryHeroTransitionActive = true;
    this.galleryHeroOpening = true;
    this.ensureGalleryStatusBarVisible();
    this.getUIContext().animateTo({ duration: 420, curve: Curve.Friction }, () => {
      this.galleryHeroBackdropOpacity = 1;
      this.galleryDetailMounted = true;
      this.galleryDetailVisible = true;
      this.galleryInfoPanelVisible = true;
    });
    // The detail is visible from here on, so the SDR comparison can be prepared.
    if (this.gallerySystemImageIsHdr) this.scheduleGallerySdrPrepare(itemId);
    this.galleryHeroBackdropResetTimer = setTimeout((): void => {
      this.galleryHeroBackdropResetTimer = -1;
      if (this.galleryDetailVisible) {
        // GeometryTransition drops its sandbox snapshot at about 420ms.
        this.getUIContext().animateTo({ duration: 180, curve: Curve.EaseOut }, () => {
          this.galleryHeroTransitionActive = false;
        });
        this.galleryHeroOpening = false;
        const openedItemId: string | undefined = this.galleryCurrentItem?.id;
        if (openedItemId !== undefined && this.galleryDetailDecodedImageIds.has(openedItemId)) {
          this.scheduleGalleryDetailImageReveal(openedItemId);
        }
        this.ensureGalleryStatusBarVisible();
      }
    }, 460);
  }

  private closeGalleryDetail(): void {
    this.clearGalleryDetailImageRevealTimer();
    this.clearGalleryPhotoHeaderRefreshTimer();
    if (!this.galleryDetailVisible) return;
    this.resetGallerySdrCompare();
    this.cancelGalleryInspection();
    if (this.galleryStatusBarResetTimer >= 0) clearTimeout(this.galleryStatusBarResetTimer);
    if (this.galleryHeroBackdropResetTimer >= 0) {
      clearTimeout(this.galleryHeroBackdropResetTimer);
      this.galleryHeroBackdropResetTimer = -1;
    }
    this.galleryHeroTransitionActive = true;
    this.galleryHeroOpening = false;
    this.getUIContext().animateTo({ duration: 360, curve: Curve.Friction }, () => {
      this.galleryHeroBackdropOpacity = 0;
      this.galleryZoomScale = 1;
      this.galleryPanOffsetX = 0;
      this.galleryPanOffsetY = 0;
      this.galleryDismissOffsetY = 0;
      this.galleryPanelHeight = GALLERY_DETAIL_PANEL_COLLAPSED_HEIGHT;
      this.galleryInfoPanelVisible = false;
      this.galleryChromeVisible = false;
      this.galleryDetailVisible = false;
      // Removing the destination frame starts the reverse shared-element
      // transition; the framework keeps its transition snapshot alive while
      // the source tile follows it back into the grid.
      this.galleryDetailMounted = false;
    });
    this.galleryStatusBarResetTimer = setTimeout((): void => {
      this.galleryStatusBarResetTimer = -1;
      if (!this.galleryDetailVisible) {
        this.galleryHeroTransitionActive = false;
        this.ensureGalleryStatusBarVisible();
      }
    }, 420);
  }

  private galleryTransitionId(itemId: string): string {
    return 'xdremux-gallery-photo-' + itemId;
  }

  private cacheGalleryDecodedDimensions(itemId: string, width: number, height: number): void {
    if (width <= 0 || height <= 0) return;
    const previous: Array<number> | undefined = this.galleryDecodedDimensionsCache.get(itemId);
    this.galleryDecodedDimensionsCache.set(itemId, [width, height]);
    if (previous === undefined || previous[0] !== width || previous[1] !== height) {
      this.galleryDimensionsVersion += 1;
    }
    const inspection: GalleryPhotoInspection | undefined = this.galleryInspectionCache.get(itemId);
    if (inspection !== undefined) {
      inspection.displayImageWidth = width;
      inspection.displayImageHeight = height;
    }
    if (itemId === this.galleryCurrentItem?.id) {
      this.galleryDisplayImageWidth = width;
      this.galleryDisplayImageHeight = height;
    }
  }

  private galleryPreviewIsLoaded(itemId: string): boolean {
    return this.galleryLoadedPreviewIds.includes(itemId);
  }

  private cacheGalleryThumbnail(itemId: string, pixelMap: image.PixelMap): void {
    this.galleryThumbnailPixelMapCache.delete(itemId);
    this.galleryThumbnailPixelMapCache.set(itemId, pixelMap);
    this.galleryCachedThumbnailIds = [...this.galleryCachedThumbnailIds.filter(
      (cachedId: string): boolean => cachedId !== itemId
    ), itemId];

    while (this.galleryThumbnailPixelMapCache.size > GALLERY_THUMBNAIL_CACHE_LIMIT) {
      const cacheIds: Array<string> = Array.from(this.galleryThumbnailPixelMapCache.keys());
      if (cacheIds.length === 0) break;
      let oldestId: string = cacheIds[0];
      if (oldestId === itemId && cacheIds.length > 1) oldestId = cacheIds[1];
      const evictedPixelMap: image.PixelMap | undefined = this.galleryThumbnailPixelMapCache.get(oldestId);
      this.galleryThumbnailPixelMapCache.delete(oldestId);
      this.galleryCachedThumbnailIds = this.galleryCachedThumbnailIds.filter(
        (cachedId: string): boolean => cachedId !== oldestId
      );
      if (evictedPixelMap !== undefined) {
        setTimeout((): void => {
          void evictedPixelMap.release();
        }, 240);
      }
    }
  }

  private galleryDetailPreviewPixelMap(itemId: string): image.PixelMap | undefined {
    if (this.galleryHeroPreviewItemId === itemId && this.galleryHeroPreviewPixelMap !== undefined) {
      return this.galleryHeroPreviewPixelMap;
    }
    return this.galleryThumbnailPixelMapCache.get(itemId);
  }

  private async decodeGalleryHeroPreview(tile: GalleryPhotoTile, selectionSerial: number): Promise<void> {
    let pixelMap: image.PixelMap | undefined = undefined;
    try {
      // Upright by EXIF, like the AUTO-oriented Image that replaces it.
      const decoded: GalleryDecodedImage = await decodeGalleryPixelMap(tile.path,
        (width: number, height: number): GallerySize =>
          galleryLongEdgeDecodeSize(width, height, GALLERY_HERO_PREVIEW_MAX_EDGE));
      pixelMap = decoded.pixelMap;
      if (!this.galleryDecodedDimensionsCache.has(tile.item.id)) {
        this.cacheGalleryDecodedDimensions(tile.item.id, decoded.width, decoded.height);
      }
      if (selectionSerial !== this.gallerySelectionSerial || this.galleryCurrentItem?.id !== tile.item.id) return;
      const previousPixelMap: image.PixelMap | undefined = this.galleryHeroPreviewPixelMap;
      this.galleryHeroPreviewItemId = tile.item.id;
      this.galleryHeroPreviewPixelMap = pixelMap;
      this.galleryHeroPreviewDecodeFailedIds.delete(tile.item.id);
      pixelMap = undefined;
      if (previousPixelMap !== undefined) {
        setTimeout((): void => {
          void previousPixelMap.release();
        }, 240);
      }
      if (this.galleryHeroPreloadPending && this.galleryHeroPreloadItemId === tile.item.id) {
        this.galleryHeroPlaceholderReady = true;
        this.tryStartGalleryHeroTransition(tile.item.id);
      }
    } catch (error) {
      if (selectionSerial === this.gallerySelectionSerial && this.galleryCurrentItem?.id === tile.item.id &&
        this.galleryHeroPreloadPending && this.galleryHeroPreloadItemId === tile.item.id) {
        this.galleryHeroPreviewDecodeFailedIds.add(tile.item.id);
        this.galleryHeroPlaceholderReady = this.galleryThumbnailPixelMapCache.has(tile.item.id) ||
          this.galleryThumbnailDecodeFailedIds.includes(tile.item.id);
        this.tryStartGalleryHeroTransition(tile.item.id);
      }
    } finally {
      if (pixelMap !== undefined) {
        try {
          await pixelMap.release();
        } catch (releaseError) {
          // Release a preview that became stale before reaching the view state.
        }
      }
    }
  }

  private touchGalleryThumbnail(tile: GalleryPhotoTile): void {
    const cachedPixelMap: image.PixelMap | undefined = this.galleryThumbnailPixelMapCache.get(tile.item.id);
    if (cachedPixelMap !== undefined) {
      this.galleryThumbnailPixelMapCache.delete(tile.item.id);
      this.galleryThumbnailPixelMapCache.set(tile.item.id, cachedPixelMap);
      return;
    }
    if (this.galleryThumbnailDecodeFailedIds.includes(tile.item.id) ||
      this.galleryThumbnailDecodeInFlight.has(tile.item.id)) return;
    void this.decodeGalleryThumbnail(tile);
  }

  private async decodeGalleryThumbnail(tile: GalleryPhotoTile): Promise<void> {
    if (this.galleryThumbnailPixelMapCache.has(tile.item.id) ||
      this.galleryThumbnailDecodeInFlight.has(tile.item.id)) return;
    this.galleryThumbnailDecodeInFlight.add(tile.item.id);
    let pixelMap: image.PixelMap | undefined = undefined;
    try {
      // The grid thumbnail (small, already upright) when there is one, else the original.
      const gridThumbnail: GalleryThumbnailInfo | undefined = this.galleryThumbnails?.lookup(tile.item.id);
      const decoded: GalleryDecodedImage = await decodeGalleryPixelMap(gridThumbnail?.path ?? tile.path,
        (width: number, height: number): GallerySize => galleryLongEdgeDecodeSize(width, height,
          Math.max(GALLERY_THUMBNAIL_DECODE_WIDTH, GALLERY_THUMBNAIL_DECODE_HEIGHT)));
      pixelMap = decoded.pixelMap;
      if (!this.galleryPhotos.some((currentTile: GalleryPhotoTile): boolean =>
        currentTile.item.id === tile.item.id)) return;
      this.cacheGalleryThumbnail(tile.item.id, pixelMap);
      pixelMap = undefined;
      if (this.galleryHeroPreloadPending && this.galleryHeroPreloadItemId === tile.item.id &&
        this.galleryCurrentItem?.id === tile.item.id) {
        this.galleryHeroPlaceholderReady = (this.galleryHeroPreviewItemId === tile.item.id &&
          this.galleryHeroPreviewPixelMap !== undefined) || this.galleryHeroPreviewDecodeFailedIds.has(tile.item.id);
      }
      this.tryStartGalleryHeroTransition(tile.item.id);
    } catch (error) {
      if (!this.galleryThumbnailDecodeFailedIds.includes(tile.item.id)) {
        this.galleryThumbnailDecodeFailedIds = [...this.galleryThumbnailDecodeFailedIds, tile.item.id];
      }
      if (this.galleryHeroPreloadPending && this.galleryHeroPreloadItemId === tile.item.id &&
        this.galleryCurrentItem?.id === tile.item.id) {
        this.galleryHeroPlaceholderReady = (this.galleryHeroPreviewItemId === tile.item.id &&
          this.galleryHeroPreviewPixelMap !== undefined) || this.galleryHeroPreviewDecodeFailedIds.has(tile.item.id);
      }
      this.tryStartGalleryHeroTransition(tile.item.id);
    } finally {
      if (pixelMap !== undefined) {
        try {
          await pixelMap.release();
        } catch (releaseError) {
          // Release a thumbnail that was discarded before reaching the cache.
        }
      }
      this.galleryThumbnailDecodeInFlight.delete(tile.item.id);
    }
  }

  private centerGalleryThumbnail(index: number, animated: boolean = true): void {
    if (index < 0 || index >= this.galleryPhotos.length) return;
    try {
      this.galleryThumbnailScroller.scrollToIndex(index, animated, ScrollAlign.CENTER);
    } catch (error) {
      // The strip may not be attached yet during the opening transition.
    }
  }

  private onGalleryPreviewDecoded(itemId: string, width: number, height: number): void {
    if (width <= 0 || height <= 0) return;
    this.cacheGalleryDecodedDimensions(itemId, width, height);
    if (this.galleryPreviewIsLoaded(itemId)) return;
    this.getUIContext().animateTo({ duration: 180, curve: Curve.EaseOut }, () => {
      this.galleryLoadedPreviewIds = [...this.galleryLoadedPreviewIds, itemId];
    });
  }

  private onGalleryDetailImageDecoded(
    itemId: string,
    width: number,
    height: number,
    isHighDynamicRangeImage: boolean = true
  ): void {
    this.onGalleryPreviewDecoded(itemId, width, height);
    if (!isHighDynamicRangeImage) return;
    this.galleryDetailDecodedImageIds.add(itemId);
    if (itemId !== this.galleryCurrentItem?.id || this.galleryDetailLoadedImageId === itemId) return;
    if (this.galleryHeroOpening) return;
    if (this.galleryDetailSelectionIsSwipe) {
      // Swipe pages render their HDR source directly; no SDR-to-HDR fade is
      // needed once the image source itself is already the displayed layer.
      // Avoid invalidating the Swiper with a reveal-state update that its
      // swipe branch does not consume.
      return;
    }
    if (!this.galleryDetailSelectionUsesDelayedReveal) {
      this.getUIContext().animateTo({ duration: 120, curve: Curve.EaseOut }, () => {
        this.galleryDetailLoadedImageId = itemId;
      });
      return;
    }
    this.scheduleGalleryDetailImageReveal(itemId);
  }

  private scheduleGalleryDetailImageReveal(itemId: string,
    settleDelayMs: number = GALLERY_DETAIL_HDR_SETTLE_DELAY_MS,
    revealDurationMs: number = 220): void {
    if (itemId !== this.galleryCurrentItem?.id || this.galleryDetailLoadedImageId === itemId) return;
    // Image.onComplete may fire again when the HDR frame is promoted after its
    // initial decode. Debounce the SDR preview reveal so it stays in place
    // until the current HDR image has stopped reporting completed frames.
    this.clearGalleryDetailImageRevealTimer();
    const selectionSerial: number = this.gallerySelectionSerial;
    this.galleryDetailImageRevealTimer = setTimeout((): void => {
      this.galleryDetailImageRevealTimer = -1;
      if (selectionSerial !== this.gallerySelectionSerial || itemId !== this.galleryCurrentItem?.id ||
        !this.galleryDetailVisible || this.galleryHeroOpening) return;
      this.getUIContext().animateTo({ duration: revealDurationMs, curve: Curve.EaseOut }, () => {
        this.galleryDetailLoadedImageId = itemId;
      });
    }, settleDelayMs);
  }

  private clearGalleryDetailImageRevealTimer(): void {
    if (this.galleryDetailImageRevealTimer < 0) return;
    clearTimeout(this.galleryDetailImageRevealTimer);
    this.galleryDetailImageRevealTimer = -1;
  }

  private galleryImageDimensions(itemId: string): Array<number> {
    // Reading the version ties callers in builders to size updates.
    if (this.galleryDimensionsVersion < 0) return [0, 0];
    const decoded: Array<number> | undefined = this.galleryDecodedDimensionsCache.get(itemId);
    if (decoded !== undefined && decoded[0] > 0 && decoded[1] > 0) return decoded;
    const inspection: GalleryPhotoInspection | undefined = this.galleryInspectionCache.get(itemId);
    if (inspection !== undefined && inspection.displayImageWidth > 0 && inspection.displayImageHeight > 0) {
      return [inspection.displayImageWidth, inspection.displayImageHeight];
    }
    if (itemId === this.galleryCurrentItem?.id && this.galleryDisplayImageWidth > 0 &&
      this.galleryDisplayImageHeight > 0) {
      return [this.galleryDisplayImageWidth, this.galleryDisplayImageHeight];
    }
    return [0, 0];
  }

  private galleryImageFrameWidth(itemId: string): number {
    if (this.galleryViewportWidth <= 0) return 0;
    return this.galleryImageDimensions(itemId)[0] > 0
      ? this.galleryViewportWidth
      : Math.min(this.galleryViewportWidth, this.galleryViewportHeight);
  }

  private galleryImageFrameHeight(itemId: string): number {
    const dimensions: Array<number> = this.galleryImageDimensions(itemId);
    if (dimensions[0] <= 0 || dimensions[1] <= 0 || this.galleryViewportWidth <= 0) {
      return Math.min(this.galleryViewportWidth, this.galleryViewportHeight);
    }
    return this.galleryViewportWidth * dimensions[1] / dimensions[0];
  }

  private galleryBaseImageWidth(): number {
    const dimensions: Array<number> = this.galleryImageDimensions(this.galleryCurrentItem?.id ?? '');
    const imageWidth: number = dimensions[0];
    const imageHeight: number = dimensions[1];
    if (imageWidth <= 0 || imageHeight <= 0 || this.galleryViewportWidth <= 0 || this.galleryViewportHeight <= 0) {
      return Math.min(this.galleryViewportWidth, this.galleryViewportHeight);
    }
    return this.galleryViewportWidth;
  }

  private galleryBaseImageHeight(): number {
    const dimensions: Array<number> = this.galleryImageDimensions(this.galleryCurrentItem?.id ?? '');
    const imageWidth: number = dimensions[0];
    const imageHeight: number = dimensions[1];
    if (imageWidth <= 0 || imageHeight <= 0 || this.galleryViewportWidth <= 0 || this.galleryViewportHeight <= 0) {
      return Math.min(this.galleryViewportWidth, this.galleryViewportHeight);
    }
    return this.galleryViewportWidth * imageHeight / imageWidth;
  }

  private galleryPhotoVerticalOffset(): number {
    return 0;
  }

  private galleryMaxPanX(scale: number): number {
    if (this.galleryViewportWidth <= 0) return 0;
    return Math.max(0, (this.galleryBaseImageWidth() * scale - this.galleryViewportWidth) / 2);
  }

  private galleryMaxPanY(scale: number): number {
    if (this.galleryViewportHeight <= 0) return 0;
    return Math.max(0, (this.galleryBaseImageHeight() * scale - this.galleryViewportHeight) / 2);
  }

  private clampGalleryPanX(value: number, scale: number = this.galleryZoomScale): number {
    const limit: number = this.galleryMaxPanX(scale);
    return Math.max(-limit, Math.min(limit, value));
  }

  private clampGalleryPanY(value: number, scale: number = this.galleryZoomScale): number {
    const limit: number = this.galleryMaxPanY(scale);
    const baseOffset: number = this.galleryDetailVisible ? this.galleryPhotoVerticalOffset() : 0;
    return Math.max(-limit - baseOffset, Math.min(limit - baseOffset, value));
  }

  private galleryTouchStartedInInfoPanel(event: GestureEvent, usePanOrigin: boolean = false): boolean {
    if (!this.galleryChromeVisible || !this.galleryInfoPanelVisible || this.galleryViewportHeight <= 0 ||
      this.galleryInfoPanelContentHeight <= 0) return false;
    const panelTop: number = this.galleryPanelTop();
    if (event.fingerList.length === 0) return false;
    for (const finger of event.fingerList) {
      const touchY: number = usePanOrigin ? finger.localY - event.offsetY : finger.localY;
      if (touchY >= panelTop && touchY <= this.galleryViewportHeight) return true;
    }
    return false;
  }

  private galleryTouchStartedOnPanelHandle(event: GestureEvent, usePanOrigin: boolean = false): boolean {
    if (!this.galleryChromeVisible || !this.galleryInfoPanelVisible || this.galleryViewportHeight <= 0 ||
      event.fingerList.length === 0) return false;
    const panelTop: number = this.galleryPanelTop();
    for (const finger of event.fingerList) {
      const touchY: number = usePanOrigin ? finger.localY - event.offsetY : finger.localY;
      if (touchY >= panelTop && touchY <= panelTop + GALLERY_DETAIL_PANEL_HANDLE_HEIGHT) return true;
    }
    return false;
  }

  private galleryPanelMaximumHeight(): number {
    if (this.galleryViewportHeight <= 0) return 560;
    const safeAvailableHeight: number = Math.max(GALLERY_DETAIL_PANEL_COLLAPSED_HEIGHT,
      this.galleryViewportHeight - GALLERY_DETAIL_PANEL_BOTTOM_INSET - GALLERY_DETAIL_PANEL_TOP_CLEARANCE);
    const contentFitHeight: number = this.galleryInfoPanelContentHeight > 0
      ? GALLERY_DETAIL_PANEL_HANDLE_HEIGHT + this.galleryInfoPanelContentHeight +
        GALLERY_DETAIL_PANEL_CONTENT_CLEARANCE + GALLERY_DETAIL_BAR_HEIGHT
      : Math.max(220, this.galleryViewportHeight * 0.68);
    return Math.max(GALLERY_DETAIL_PANEL_COLLAPSED_HEIGHT, Math.min(safeAvailableHeight, contentFitHeight));
  }

  private clampGalleryPanelHeight(height: number): number {
    return Math.max(GALLERY_DETAIL_PANEL_COLLAPSED_HEIGHT,
      Math.min(this.galleryPanelMaximumHeight(), height));
  }

  private galleryPanelSnapHeights(): Array<number> {
    const maximumHeight: number = this.galleryPanelMaximumHeight();
    const snapHeights: Array<number> = [GALLERY_DETAIL_PANEL_COLLAPSED_HEIGHT];
    if (maximumHeight > snapHeights[snapHeights.length - 1] + 1) {
      snapHeights.push(maximumHeight);
    }
    return snapHeights;
  }

  private galleryPanelSnapTarget(height: number): number {
    const snapHeights: Array<number> = this.galleryPanelSnapHeights();
    let targetHeight: number = snapHeights[0];
    let nearestDistance: number = Math.abs(height - targetHeight);
    for (let index: number = 1; index < snapHeights.length; index += 1) {
      const distance: number = Math.abs(height - snapHeights[index]);
      if (distance < nearestDistance) {
        targetHeight = snapHeights[index];
        nearestDistance = distance;
      }
    }
    return targetHeight;
  }

  private galleryPanelTop(): number {
    return Math.max(0, this.galleryViewportHeight - this.galleryPanelHeight - GALLERY_DETAIL_PANEL_BOTTOM_INSET);
  }

  private galleryPanelDragStart(): void {
    this.galleryPanelDragStartHeight = this.galleryPanelHeight;
  }

  private galleryPanelDragUpdate(event: GestureEvent): void {
    // Gesture offsets are in vp, matching the panel's ArkUI height.
    this.galleryPanelHeight = this.clampGalleryPanelHeight(this.galleryPanelDragStartHeight - event.offsetY);
  }

  private galleryPanelDragEnd(event: GestureEvent): void {
    const height: number = this.clampGalleryPanelHeight(this.galleryPanelDragStartHeight - event.offsetY);
    const dragOffsetY: number = event.offsetY;
    const upwardIntent: boolean = dragOffsetY <= -GALLERY_DETAIL_PANEL_SNAP_DRAG_THRESHOLD ||
      (dragOffsetY <= -GALLERY_DETAIL_PANEL_FLICK_OFFSET_THRESHOLD &&
        event.velocityY <= -GALLERY_DETAIL_PANEL_FLICK_VELOCITY_THRESHOLD);
    const downwardIntent: boolean = dragOffsetY >= GALLERY_DETAIL_PANEL_SNAP_DRAG_THRESHOLD ||
      (dragOffsetY >= GALLERY_DETAIL_PANEL_FLICK_OFFSET_THRESHOLD &&
        event.velocityY >= GALLERY_DETAIL_PANEL_FLICK_VELOCITY_THRESHOLD);
    const targetHeight: number = upwardIntent ? this.galleryPanelMaximumHeight()
      : downwardIntent ? GALLERY_DETAIL_PANEL_COLLAPSED_HEIGHT
        : this.galleryPanelSnapTarget(height);
    this.getUIContext().animateTo({ duration: 240, curve: Curve.Friction }, () => {
      this.galleryPanelHeight = targetHeight;
    });
  }

  private galleryPanelBodyCanCollapse(): boolean {
    return this.galleryPanelHeight > GALLERY_DETAIL_PANEL_COLLAPSED_HEIGHT + 1 &&
      this.galleryInfoPanelScrollViewportHeight > 0 &&
      this.galleryInfoPanelContentHeight <= this.galleryInfoPanelScrollViewportHeight + 1;
  }

  private galleryPanelBodyDragStart(): void {
    this.galleryPanelBodyDragActive = this.galleryPanelBodyCanCollapse();
    this.galleryPanelBodyDragVertical = false;
    this.galleryPanelBodyDragStartHeight = this.galleryPanelHeight;
  }

  private galleryPanelBodyDragUpdate(event: GestureEvent): void {
    if (!this.galleryPanelBodyDragActive) return;
    const horizontalTravel: number = Math.abs(event.offsetX);
    const verticalTravel: number = Math.abs(event.offsetY);
    if (Math.max(horizontalTravel, verticalTravel) < 10) return;
    if (verticalTravel <= horizontalTravel * 1.15) return;
    this.galleryPanelBodyDragVertical = true;
    if (event.offsetY > 0) {
      this.galleryPanelHeight = Math.max(GALLERY_DETAIL_PANEL_COLLAPSED_HEIGHT,
        this.galleryPanelBodyDragStartHeight - event.offsetY);
    }
  }

  private galleryPanelBodyDragEnd(event: GestureEvent): void {
    if (!this.galleryPanelBodyDragActive) return;
    this.galleryPanelBodyDragActive = false;
    if (!this.galleryPanelBodyDragVertical) return;
    const downwardIntent: boolean = event.offsetY >= GALLERY_DETAIL_PANEL_SNAP_DRAG_THRESHOLD ||
      (event.offsetY >= GALLERY_DETAIL_PANEL_FLICK_OFFSET_THRESHOLD &&
        event.velocityY >= GALLERY_DETAIL_PANEL_FLICK_VELOCITY_THRESHOLD);
    const targetHeight: number = downwardIntent
      ? GALLERY_DETAIL_PANEL_COLLAPSED_HEIGHT
      : this.galleryPanelBodyDragStartHeight;
    this.getUIContext().animateTo({ duration: 190, curve: Curve.Friction }, () => {
      this.galleryPanelHeight = targetHeight;
    });
  }

  private galleryPagePanStart(event: GestureEvent): void {
    const startedInPanel: boolean = this.galleryTouchStartedInInfoPanel(event, true);
    const startedOnHandle: boolean = this.galleryTouchStartedOnPanelHandle(event, true);
    this.galleryPagePanBlockedByPanel = startedOnHandle ||
      (startedInPanel && this.galleryPanelHeight > GALLERY_DETAIL_PANEL_COLLAPSED_HEIGHT + 1);
    this.galleryPageGestureAxis = 'none';
  }

  private galleryPagePanUpdate(event: GestureEvent): void {
    if (this.galleryPagePanBlockedByPanel || this.galleryZoomScale > 1.02) return;
    if (this.galleryPageGestureAxis === 'none') {
      const horizontalTravel: number = Math.abs(event.offsetX);
      const verticalTravel: number = Math.abs(event.offsetY);
      if (Math.max(horizontalTravel, verticalTravel) < 10) return;
      if (horizontalTravel > verticalTravel * 1.15) {
        this.galleryPageGestureAxis = 'horizontal';
      } else if (verticalTravel > horizontalTravel * 1.15) {
        this.galleryPageGestureAxis = 'vertical';
      } else {
        return;
      }
    }
    if (this.galleryPageGestureAxis === 'vertical') {
      this.galleryDismissOffsetY = Math.max(0, event.offsetY);
    }
  }

  private galleryPagePanEnd(event: GestureEvent): void {
    if (this.galleryPagePanBlockedByPanel) {
      this.galleryPagePanBlockedByPanel = false;
      this.galleryPageGestureAxis = 'none';
      return;
    }
    if (this.galleryZoomScale > 1.02) {
      this.galleryPageGestureAxis = 'none';
      return;
    }
    if (this.galleryPageGestureAxis !== 'vertical') {
      this.galleryPageGestureAxis = 'none';
      return;
    }
    const dragOffsetY: number = event.offsetY;
    const dismissThreshold: number = Math.max(72, this.galleryViewportHeight * 0.10);
    const downwardIntent: boolean = dragOffsetY >= dismissThreshold ||
      (dragOffsetY >= GALLERY_DETAIL_PANEL_FLICK_OFFSET_THRESHOLD &&
        event.velocityY >= GALLERY_DETAIL_PANEL_FLICK_VELOCITY_THRESHOLD);
    const upwardIntent: boolean = dragOffsetY <= -GALLERY_DETAIL_PANEL_SNAP_DRAG_THRESHOLD ||
      (dragOffsetY <= -GALLERY_DETAIL_PANEL_FLICK_OFFSET_THRESHOLD &&
        event.velocityY <= -GALLERY_DETAIL_PANEL_FLICK_VELOCITY_THRESHOLD);
    this.galleryPageGestureAxis = 'none';
    if (downwardIntent) {
      this.dismissGalleryDetailBySwipe();
    } else if (upwardIntent) {
      this.expandGalleryInfoPanelFromSwipe();
    } else {
      this.getUIContext().animateTo({ duration: 180, curve: Curve.EaseOut }, () => {
        this.galleryDismissOffsetY = 0;
      });
    }
  }

  private galleryPanStart(event: GestureEvent): void {
    this.galleryPanBlockedByInfoPanel = this.galleryTouchStartedInInfoPanel(event, true);
    this.galleryGestureAxis = 'none';
    this.galleryPanStartX = this.galleryPanOffsetX;
    this.galleryPanStartY = this.galleryPanOffsetY;
  }

  private galleryPanUpdate(event: GestureEvent): void {
    if (this.galleryPanBlockedByInfoPanel) return;
    if (this.galleryZoomScale > 1.02) {
      this.galleryPanOffsetX = this.clampGalleryPanX(this.galleryPanStartX + event.offsetX);
      this.galleryPanOffsetY = this.clampGalleryPanY(this.galleryPanStartY + event.offsetY);
      return;
    }
    if (this.galleryGestureAxis === 'none') {
      const horizontalTravel: number = Math.abs(event.offsetX);
      const verticalTravel: number = Math.abs(event.offsetY);
      if (Math.max(horizontalTravel, verticalTravel) < 10) return;
      if (horizontalTravel > verticalTravel * 1.15) {
        this.galleryGestureAxis = 'horizontal';
      } else if (verticalTravel > horizontalTravel * 1.15) {
        this.galleryGestureAxis = 'vertical';
      } else {
        return;
      }
    }
    if (this.galleryGestureAxis === 'vertical') {
      // The page-level gesture owns expand/dismiss actions; this photo gesture
      // only tracks the downward offset so the page follows the finger.
      this.galleryDismissOffsetY = Math.max(0, event.offsetY);
    }
  }

  private galleryPanEnd(event: GestureEvent): void {
    if (this.galleryPanBlockedByInfoPanel) {
      this.galleryPanBlockedByInfoPanel = false;
      this.galleryGestureAxis = 'none';
      return;
    }
    if (this.galleryZoomScale > 1.02) {
      this.galleryPanOffsetX = this.clampGalleryPanX(this.galleryPanOffsetX);
      this.galleryPanOffsetY = this.clampGalleryPanY(this.galleryPanOffsetY);
      return;
    }
    if (this.galleryGestureAxis === 'horizontal') {
      this.galleryGestureAxis = 'none';
      return;
    }
    if (this.galleryGestureAxis === 'vertical') {
      this.galleryGestureAxis = 'none';
      return;
    }
    this.galleryGestureAxis = 'none';
  }

  private expandGalleryInfoPanelFromSwipe(): void {
    if (!this.galleryDetailVisible) return;
    // The photo layer also owns a single-tap chrome toggle. A swipe can finish
    // close enough to a tap for both recognizers to fire in parallel; suppress
    // that trailing tap so the panel stays open after an upward swipe.
    this.galleryChromeToggleBlockedUntil = Date.now() + 700;
    if (!this.galleryChromeVisible) {
      this.galleryChromeVisible = true;
    }
    this.galleryInfoPanelVisible = true;
    const targetHeight: number = this.galleryPanelMaximumHeight();
    this.getUIContext().animateTo({ duration: 240, curve: Curve.Friction }, () => {
      this.galleryDismissOffsetY = 0;
      this.galleryPanelHeight = targetHeight;
    });
  }

  private galleryPinchStart(event: GestureEvent): void {
    this.galleryPinchBlockedByInfoPanel = this.galleryTouchStartedInInfoPanel(event);
    if (this.galleryPinchBlockedByInfoPanel) return;
    this.galleryPinchStartScale = this.galleryZoomScale;
    this.galleryPinchStartPanX = this.galleryPanOffsetX;
    this.galleryPinchStartPanY = this.galleryPanOffsetY;
    const imageWidth: number = this.galleryBaseImageWidth() * this.galleryZoomScale;
    const imageHeight: number = this.galleryBaseImageHeight() * this.galleryZoomScale;
    if (imageWidth > 0 && imageHeight > 0 && this.galleryViewportWidth > 0 && this.galleryViewportHeight > 0) {
      const imageLeft: number = (this.galleryViewportWidth - imageWidth) / 2 + this.galleryPanOffsetX;
      const imageTop: number = (this.galleryViewportHeight - imageHeight) / 2 +
        this.galleryPhotoVerticalOffset() + this.galleryPanOffsetY;
      this.galleryPinchCenterX = Math.max(0, Math.min(1, (event.pinchCenterX - imageLeft) / imageWidth));
      this.galleryPinchCenterY = Math.max(0, Math.min(1, (event.pinchCenterY - imageTop) / imageHeight));
    } else {
      this.galleryPinchCenterX = 0.5;
      this.galleryPinchCenterY = 0.5;
    }
  }

  private galleryPinchUpdate(event: GestureEvent): void {
    if (this.galleryPinchBlockedByInfoPanel) return;
    const nextScale: number = Math.max(1, Math.min(5, this.galleryPinchStartScale * event.scale));
    if (nextScale <= 1.02) {
      this.galleryZoomScale = 1;
      this.galleryPanOffsetX = 0;
      this.galleryPanOffsetY = 0;
      return;
    }
    const scaleRatio: number = nextScale / this.galleryPinchStartScale;
    this.galleryZoomScale = nextScale;
    this.galleryPanOffsetX = this.clampGalleryPanX(this.galleryPinchStartPanX +
      (this.galleryPinchCenterX - 0.5) * this.galleryBaseImageWidth() * this.galleryPinchStartScale *
      (scaleRatio - 1), nextScale);
    this.galleryPanOffsetY = this.clampGalleryPanY(this.galleryPinchStartPanY +
      (this.galleryPinchCenterY - 0.5) * this.galleryBaseImageHeight() * this.galleryPinchStartScale *
      (scaleRatio - 1), nextScale);
  }

  private galleryPinchEnd(): void {
    if (this.galleryPinchBlockedByInfoPanel) {
      this.galleryPinchBlockedByInfoPanel = false;
      return;
    }
    if (this.galleryZoomScale <= 1.02) {
      this.galleryZoomScale = 1;
      this.galleryPanOffsetX = 0;
      this.galleryPanOffsetY = 0;
    }
    this.galleryPinchStartScale = this.galleryZoomScale;
  }

  private toggleGalleryZoom(event: GestureEvent): void {
    if (this.galleryTouchStartedInInfoPanel(event)) return;
    const nextScale: number = this.galleryZoomScale > 1.05 ? 1 : 2;
    this.getUIContext().animateTo({ duration: 220, curve: Curve.EaseInOut }, () => {
      this.galleryZoomScale = nextScale;
      if (nextScale === 1) {
        this.galleryPanOffsetX = 0;
        this.galleryPanOffsetY = 0;
      }
    });
  }

  private toggleGalleryChrome(): void {
    if (!this.galleryDetailVisible || Date.now() < this.galleryChromeToggleBlockedUntil) return;
    const nextChromeVisible: boolean = !this.galleryChromeVisible;
    if (!nextChromeVisible) this.endGallerySdrCompare();
    this.ensureGalleryStatusBarVisible();
    this.getUIContext().animateTo({ duration: 180, curve: Curve.EaseInOut }, () => {
      this.galleryChromeVisible = nextChromeVisible;
    });
  }

  private ensureGalleryStatusBarVisible(): void {
    const context = this.getUIContext().getHostContext();
    if (context === undefined) return;
    this.galleryStatusBarUpdate = this.galleryStatusBarUpdate
      .then(async (): Promise<void> => {
        const mainWindow: window.Window = await window.getLastWindow(context);
        await mainWindow.setWindowSystemBarEnable(['status', 'navigation']);
        await mainWindow.setWindowSystemBarProperties({
          // Keep the system bar clear so the page's single top material can
          // extend continuously behind it.
          statusBarColor: TRANSPARENT_SYSTEM_BAR_COLOR,
          statusBarContentColor: this.galleryDetailForegroundColor()
        });
      })
      .catch((error: Object): void => {
        console.error('Failed to restore gallery status bar: ' + JSON.stringify(error));
      });
  }

  private isSystemDarkMode(): boolean {
    const context = this.getUIContext().getHostContext() as common.UIAbilityContext | undefined;
    return context !== undefined &&
      context.config.colorMode === ConfigurationConstant.ColorMode.COLOR_MODE_DARK;
  }

  private galleryDetailScrimColor(): string {
    return this.isSystemDarkMode() ? '#B3000000' : '#B3FFFFFF';
  }

  private galleryDetailForegroundColor(): string {
    // The chrome-free photo view has a black backing strip under the status
    // indicators; keep those indicators readable until the title chrome returns.
    if (this.viewerOpen || (this.galleryDetailVisible && !this.galleryChromeVisible)) return '#FFFFFFFF';
    return this.isSystemDarkMode() ? '#FFFFFFFF' : '#FF000000';
  }

  private vendorBlockExpanded(brand: string): boolean {
    return this.expandedVendorBrands.indexOf(brand) >= 0;
  }

  private toggleVendorBlock(brand: string): void {
    const next: string[] = [];
    let found: boolean = false;
    for (let i = 0; i < this.expandedVendorBrands.length; i++) {
      if (this.expandedVendorBrands[i] === brand) {
        found = true;
      } else {
        next.push(this.expandedVendorBrands[i]);
      }
    }
    if (!found) {
      next.push(brand);
    }
    this.expandedVendorBrands = next;
  }

  private galleryInfoPanelPrimaryTextColor(): string {
    return this.isSystemDarkMode() ? '#FFF9FAFC' : '#FF17191C';
  }

  private galleryInfoPanelSecondaryTextColor(): string {
    return this.isSystemDarkMode() ? '#D9F9FAFC' : '#CC30343A';
  }

  private async observeWindowInsets(): Promise<void> {
    const context = this.getUIContext().getHostContext();
    if (context === undefined) return;
    try {
      const mainWindow: window.Window = await window.getLastWindow(context);
      this.workspaceWindow = mainWindow;
      this.updateInsets();
      mainWindow.on('avoidAreaChange', this.updateInsets);
    } catch (error) {
      // Keep the phone-sized fallback if the system inset is unavailable.
    }
  }

  private galleryCurrentPhotoIndex(): number {
    const selectedId: string | undefined = this.galleryCurrentItem?.id;
    if (selectedId === undefined) return -1;
    for (let index: number = 0; index < this.galleryPhotos.length; index += 1) {
      if (this.galleryPhotos[index].item.id === selectedId) return index;
    }
    return -1;
  }

  private onGallerySwiperChange(index: number): void {
    if (index < 0 || index >= this.galleryPhotos.length) return;
    this.centerGalleryThumbnail(index);
    const nextTile: GalleryPhotoTile = this.galleryPhotos[index];
    if (nextTile.item.id === this.galleryCurrentItem?.id) return;
    this.galleryStatus = '正在读取 ' + nextTile.item.displayName + '…';
    void this.inspectGallerySelection(nextTile, false, true);
  }

  private dismissGalleryDetailBySwipe(): void {
    if (!this.galleryDetailVisible) return;
    this.closeGalleryDetail();
  }

  private async convertGallerySelection(runImmediately: boolean): Promise<void> {
    const controller: QueueController | undefined = this.queueController;
    if (this.galleryQueuePreparing || this.galleryImporting) {
      return;
    }
    if (!this.queueLoaded || !this.queueReady || this.queueLoading || this.queueRecoveryRequired ||
      !this.settingsLoaded) {
      this.galleryStatus = this.queueRecoveryRequired
        ? '队列需要先恢复，暂不能转换这张照片'
        : '设置或队列仍在加载，暂不能转换这张照片';
      return;
    }
    if (this.pageBusy || this.queueRunning || this.cleanupRunning || this.batchExportRunning ||
      this.settingsSaving || this.livePhotoPairing || this.livePhotoPairExporting ||
      this.motionSplitting || this.motionInspecting) {
      this.galleryStatus = '当前有其他文件操作，暂不能转换这张照片';
      return;
    }
    if (this.gallerySandboxPath.length === 0 || this.galleryDetails === undefined ||
      this.galleryClassification === undefined) {
      this.galleryStatus = '请先从图库选择一张已成功读取的照片';
      return;
    }
    if (!this.galleryCanConvertInSelectedMode()) {
      this.galleryStatus = this.galleryConversionUnavailableMessage();
      return;
    }

    const queue: QueueController = controller === undefined ? this.getController() : controller;
    if (queue.hasPersistenceError || queue.isPersistenceBusy || this.queueHasBlockingOperation(queue)) {
      this.galleryStatus = '队列仍有未完成的保存或文件操作，请完成后再转换';
      return;
    }
    const mode: QueueModeSnapshot | undefined = this.galleryPhotoSettings.has(this.galleryCurrentItem?.id ?? '')
      ? this.galleryPhotoModeSnapshot() : undefined;
    const existing: QueueItem | undefined = this.galleryQueueItemId.length > 0
      ? queue.get(this.galleryQueueItemId)
      : undefined;
    if (existing !== undefined) {
      if (existing.status === 'running' || existing.externalBusy) {
        this.galleryStatus = '这张照片正在处理中，请等待当前操作完成';
        return;
      }
      try {
        if (runImmediately || existing.status === 'pending') {
          queue.setModeOverride(existing.id, mode);
          if (existing.status === 'succeeded') queue.reconvert(existing.id);
          else if (existing.status === 'failed') queue.retry(existing.id);
          await queue.persist();
        }
        this.galleryStatus = runImmediately
          ? '已更新这张照片的设置，准备单张转换…'
          : '已更新队列中这张照片的设置';
        if (runImmediately) {
          await this.startGalleryQueueItemSingle(existing.id, queue);
        } else {
          this.openGalleryQueuePhoto(existing.id);
        }
      } catch (error) {
        this.galleryStatus = '更新队列项目失败：' + this.errorMessage(error);
      }
      return;
    }

    const sourcePath: string = this.gallerySandboxPath;
    const expectedBytes: number = this.galleryCopiedBytes;
    let item: QueueItem | undefined = undefined;
    let locked: boolean = false;
    let prepared: boolean = false;
    this.galleryQueuePreparing = true;
    this.pageBusy = true;
    this.galleryStatus = '正在把照片登记到持久化队列…';
    try {
      const sourceStat: fileIo.Stat = await fileIo.lstat(sourcePath);
      if (!sourceStat.isFile() || sourceStat.size <= 0 || sourceStat.size !== expectedBytes) {
        throw new Error('图库沙箱副本已失效或大小发生变化，请重新选择照片');
      }
      const suffix: string = this.galleryFileSuffixFromUri(sourcePath);
      item = queue.add({
        displayName: this.galleryCurrentItem?.displayName ?? ('本地照片' + suffix),
        sourceUri: sourcePath,
        modeOverride: mode
      });
      this.galleryQueueItemId = item.id;
      queue.beginExternal(item.id);
      locked = true;
      this.selectQueueItem(item.id);
      // The queue record and its source identity are durable before the
      // selected cache copy is opened or the durable input copy is created.
      await queue.persist();
      const preparedInput: QueuePrepared = await this.prepareQueueItem(item);
      const durableStat: fileIo.Stat = await fileIo.lstat(preparedInput.inputPath);
      if (!durableStat.isFile() || durableStat.size !== expectedBytes) {
        throw new Error('持久化队列副本与已检查的图库照片大小不一致');
      }
      queue.setPrepared(item.id, preparedInput.inputPath, preparedInput.details, preparedInput.classification);
      const styles: number = this.galleryInspectionCache.get(this.galleryCurrentItem?.id ?? '')?.sourceStyles ??
        await this.detectInputStylesLevel(preparedInput.inputPath, preparedInput.details);
      queue.updateSourceTraits(item.id, styles, preparedInput.details.applePortrait === true);
      await queue.persist();
      prepared = true;
      this.galleryStatus = '照片已复制到持久化队列；原图保持不变';
    } catch (error) {
      const message: string = this.errorMessage(error);
      if (item !== undefined && locked && !queue.hasPersistenceError && !(error instanceof QueuePersistenceError)) {
        try {
          queue.markPreparationFailed(item.id, message);
          await queue.persist();
        } catch (persistError) {
          this.queueError = '图库照片已登记，但队列状态保存失败：' + this.errorMessage(persistError);
        }
      } else if (queue.hasPersistenceError || error instanceof QueuePersistenceError) {
        this.queueError = '队列记录保存失败：' + message + '；请先重试保存队列';
      }
      this.galleryStatus = '加入转换队列失败：' + message;
    } finally {
      if (item !== undefined && locked) {
        queue.endExternal(item.id);
      }
      this.galleryQueuePreparing = false;
      this.pageBusy = false;
      this.syncQueue();
    }

    if (!prepared || item === undefined) {
      return;
    }
    if (runImmediately) {
      this.galleryStatus = '正在单独转换这张照片…';
      await this.startGalleryQueueItemSingle(item.id, queue);
      return;
    }
    this.galleryStatus = '照片已加入转换队列；此设置只应用于这张照片';
    this.operationStatus = '照片已加入队列；可继续浏览，或在队列页开始处理';
    this.openGalleryQueuePhoto(item.id);
  }

  private openGalleryQueuePhoto(id: string): void {
    this.queueFilter = 'all';
    this.closeGalleryDetail();
    this.mainTab = MainTab.Convert;
    this.openPhoto(id);
    this.revealSelection();
  }

  private showGallerySuccessToast(message: string): void {
    try {
      this.showImmersiveGallerySuccessToast(message);
    } catch (error) {
      // Queue persistence already succeeded; a toast failure must not change that result.
    }
  }

  @Available({ minApiVersion: '26.0.0' })
  private showImmersiveGallerySuccessToast(message: string): void {
    this.getUIContext().getPromptAction().showToast({
      message: message,
      duration: 2000,
      systemMaterial: new uiMaterial.ImmersiveMaterial({
        style: uiMaterial.ImmersiveStyle.THIN
      })
    });
  }

  private galleryConvertedPhotoName(item: GalleryLibraryItem, modeKey: string, extension: string = '.heic'): string {
    const dot: number = item.displayName.lastIndexOf('.');
    const stem: string = dot > 0 ? item.displayName.substring(0, dot) : item.displayName;
    return stem + '-' + modeKey + extension;
  }

  private async convertGalleryPhotoDirectly(): Promise<void> {
    if (!this.canConvertGalleryPhotoDirectly()) {
      this.galleryStatus = '照片尚未准备好，或当前有其他文件操作';
      return;
    }
    const sourceItem: GalleryLibraryItem | undefined = this.galleryCurrentItem;
    const library: HarmonyGalleryLibrary | undefined = this.galleryLibrary;
    if (sourceItem === undefined || library === undefined) return;

    const sourcePath: string = this.gallerySandboxPath;
    const expectedBytes: number = this.galleryCopiedBytes;
    const selectionSerial: number = this.gallerySelectionSerial;
    let effectiveSettings: NativeSettings | undefined = undefined;
    let mode: QueueModeSnapshot | undefined = undefined;
    let temporaryPath: string = '';
    let finalPath: string = '';
    let handle: number = 0;
    let timer: number = -1;
    try {
      effectiveSettings = this.galleryEffectiveSettings();
      mode = this.galleryPhotoModeSnapshot();
      const extension: string = effectiveSettings.outputContainer === 'jpeg' ? '.jpg' : '.heic';
      const paths: Array<string> = this.nextGalleryOutputPaths(extension);
      temporaryPath = paths[0];
      finalPath = paths[1];
    } catch (error) {
      this.galleryStatus = '无法准备图库输出路径：' + this.errorMessage(error);
      return;
    }
    if (mode === undefined || effectiveSettings === undefined) return;

    this.pageBusy = true;
    this.galleryStatus = '正在评估输出计划…';
    try {
      const sourceStat: fileIo.Stat = await fileIo.lstat(sourcePath);
      if (sourceStat.isSymbolicLink() || !sourceStat.isFile() || sourceStat.size <= 0 ||
        sourceStat.size !== expectedBytes) {
        throw new Error('图库沙箱原图已失效或大小发生变化');
      }
      const plan: NativeOutputPlan = decodeOutputPlan(
        await xdremuxNative.planOutput(sourcePath, settingsToPipelineConfigJson(effectiveSettings))
      );
      const admission: PlanAdmissionDecision = evaluatePlanAdmission(plan, effectiveSettings);
      if (!admission.admitted) {
        throw new Error(admission.reason);
      }

      this.galleryStatus = '正在直接转换并保存新图…';
      await this.ensureDirectory(this.parentDirectory(finalPath));
      if (temporaryPath === sourcePath || finalPath === sourcePath) {
        throw new Error('输出路径不能覆盖当前原图');
      }

      handle = xdremuxNative.progressBegin();
      if (handle === 0) throw new Error('无法创建转换进度句柄');
      timer = setInterval(() => {
        try {
          const progress: NativeProgress = xdremuxNative.progressRead(handle) as NativeProgress;
          const progressText: string = progress.total > 0
            ? String(progress.current) + ' / ' + String(progress.total)
            : '处理中';
          if (selectionSerial === this.gallerySelectionSerial) {
            this.galleryStatus = this.progressStageLabel(progress.stage) + '：' + progressText;
          }
        } catch (error) {}
      }, 250);

      const conversion: NativeConversionResult = await this.convertPhotoWithCapabilities(
        sourcePath, temporaryPath, effectiveSettings, handle, await this.inspectNativePhoto(sourcePath));
      if (!conversion.success) {
        const message: string = this.display(conversion.errorMessage);
        throw new Error(message === '—' ? 'Rust 转换失败' : message);
      }

      const temporaryStat: fileIo.Stat = await fileIo.lstat(temporaryPath);
      if (temporaryStat.isSymbolicLink() || !temporaryStat.isFile() || temporaryStat.size <= 0) {
        throw new Error('转换输出为空或格式无效');
      }
      await fileIo.rename(temporaryPath, finalPath);
      const finalStat: fileIo.Stat = await fileIo.lstat(finalPath);
      if (finalStat.isSymbolicLink() || !finalStat.isFile() || finalStat.size <= 0) {
        throw new Error('转换结果校验失败');
      }

      const outputExt: string = effectiveSettings.outputContainer === 'jpeg' ? '.jpg' : '.heic';
      const savedItem: GalleryLibraryItem = await library.importPhoto(
        finalPath,
        this.galleryConvertedPhotoName(sourceItem, mode.modeKey, outputExt)
      );
      const savedTile: GalleryPhotoTile = { item: savedItem, path: library.pathFor(savedItem) };
      this.galleryPhotos = [savedTile, ...this.galleryPhotos.filter(
        (tile: GalleryPhotoTile): boolean => tile.item.id !== savedItem.id
      )];
      this.gallerySwiperDataSource.replaceAll(this.galleryPhotos);
      this.galleryMediaCount = this.galleryPhotos.length;
      if (selectionSerial === this.gallerySelectionSerial) {
        this.galleryStatus = '转换完成，新图已保存到 XDRemux 本地图库';
      }
      this.operationStatus = '照片已直接转换并保存为本地图库新图';
      this.showGallerySuccessToast('已转换并保存为新照片');
    } catch (error) {
      const message: string = '直接转换失败：' + this.errorMessage(error);
      if (selectionSerial === this.gallerySelectionSerial) this.galleryStatus = message;
      this.getUIContext().getPromptAction().showToast({ message: message });
    } finally {
      if (timer >= 0) clearInterval(timer);
      if (handle !== 0) {
        try {
          xdremuxNative.progressEnd(handle);
        } catch (error) {
          // Preserve the settled conversion result.
        }
      }
      for (const outputPath of [temporaryPath, finalPath]) {
        if (outputPath.length === 0) continue;
        try {
          await fileIo.unlink(outputPath);
        } catch (error) {
          // A missing scratch/output file is already cleaned up.
        }
      }
      this.pageBusy = false;
    }
  }

  private async startGalleryQueueItemSingle(itemId: string, queue: QueueController): Promise<void> {
    if (queue.isRunning || this.queueRunning) {
      this.galleryStatus = '队列正在运行，请等待当前项目完成后再单独转换';
      return;
    }
    this.openGalleryQueuePhoto(itemId);
    this.runIds = [itemId];
    this.operationStatus = '正在转换所选照片；队列中的其他项目保持待处理';
    try {
      await queue.startSingle(itemId);
      const finished: QueueItem | undefined = queue.get(itemId);
      this.operationStatus = finished?.status === 'succeeded'
        ? '单张转换完成；其他队列项目仍保持待处理'
        : '单张转换结束；请检查所选项目状态';
    } catch (error) {
      this.operationStatus = '单张转换失败：' + this.errorMessage(error);
    } finally {
      this.runIds = [];
      this.syncQueue();
    }
  }

  private galleryCameraModelLabel(): string {
    const make: string = (this.galleryDetails?.make ?? '').trim();
    const model: string = (this.galleryDetails?.model ?? '').trim();
    if (model.length > 0) {
      return make.length > 0 && model.toLowerCase().indexOf(make.toLowerCase()) < 0
        ? make + ' ' + model
        : model;
    }
    return make.length > 0 ? make : '未知机型';
  }

  private galleryCameraBrandLabel(): string {
    const make: string = (this.galleryDetails?.make ?? '').trim().toLowerCase();
    const model: string = (this.galleryDetails?.model ?? '').trim().toLowerCase();
    const identity: string = make + ' ' + model;
    if (identity.indexOf('oneplus') >= 0 || identity.indexOf('one plus') >= 0 ||
      identity.indexOf('一加') >= 0) {
      return '一加';
    }
    if (identity.indexOf('realme') >= 0 || model.indexOf('rmx') === 0) {
      return 'realme';
    }
    if (identity.indexOf('oppo') >= 0 || identity.indexOf('find x') >= 0 ||
      identity.indexOf('reno') >= 0) {
      return 'OPPO';
    }
    return '';
  }

  private galleryPhotoModeLabel(): string {
    const displayName: string = (this.galleryCurrentItem?.displayName ?? '').toLowerCase();
    if (displayName.endsWith('-oppo.heic')) return '已转换为 OPPO 兼容';
    if (displayName.endsWith('-jpeg.jpg')) return '已转换为 ISO HDR JPEG';
    if (displayName.endsWith('-apple.heic')) {
      const details: NativePhotoDetails | undefined = this.galleryDetails;
      const features: Array<string> = ['已转换为 Apple 标准'];
      if (details?.applePhotographicStyles === true) features.push('摄影风格');
      if (details?.applePortrait === true) features.push('人像');
      return features.join(' · ');
    }

    if (this.galleryDetails?.huaweiPortrait === true) return '华为 · 人像' +
      (this.galleryDetails?.motionPhoto === true ? ' · Live Photo' : '');
    if (this.galleryDetails?.motionPhoto === true) return '动态照片 · Live Photo';
    const classification: NativeClassificationResult | undefined = this.galleryClassification;
    const folderName: string = (classification?.folderName ?? '').trim();
    if (folderName.length > 0) {
      const brand: string = this.galleryCameraBrandLabel();
      return brand.length > 0 ? brand + ' ' + folderName : folderName;
    }
    if (this.galleryImporting) return '正在识别模式…';
    return '未识别模式';
  }

  private clearGalleryPhotoHeaderRefreshTimer(): void {
    if (this.galleryPhotoHeaderRefreshTimer < 0) return;
    clearTimeout(this.galleryPhotoHeaderRefreshTimer);
    this.galleryPhotoHeaderRefreshTimer = -1;
  }

  private scheduleGalleryPhotoHeaderRefresh(
    itemId: string,
    selectionSerial: number,
    allowIncompleteInspection: boolean = false
  ): void {
    this.clearGalleryPhotoHeaderRefreshTimer();
    if (!allowIncompleteInspection &&
      (this.galleryDetails === undefined || this.galleryClassification === undefined)) return;
    this.galleryPhotoHeaderRefreshTimer = setTimeout((): void => {
      this.galleryPhotoHeaderRefreshTimer = -1;
      if (selectionSerial !== this.gallerySelectionSerial || itemId !== this.galleryCurrentItem?.id) return;
      if (!allowIncompleteInspection &&
        (this.galleryDetails === undefined || this.galleryClassification === undefined)) return;
      this.galleryPhotoHeaderModel = this.galleryCameraModelLabel();
      this.galleryPhotoHeaderMode = this.galleryPhotoModeLabel();
    }, GALLERY_PHOTO_HEADER_REFRESH_DELAY_MS);
  }

  @Builder
  private galleryPhotoTitleOverlay() {
    if (this.galleryDetailMounted && this.galleryChromeVisible) {
      Column() {
        Text(this.galleryPhotoHeaderModel)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .width('100%')
          .height(26)
          .fontColor(this.galleryDetailForegroundColor())
          .fontSize(20)
          .fontWeight(FontWeight.Bold);
        Marquee({
          start: true,
          step: 1.2,
          loop: -1,
          fromStart: true,
          src: this.galleryPhotoHeaderMode,
          delay: 1000
        })
          .width('100%')
          .height(20)
          .fontColor(this.galleryInfoPanelSecondaryTextColor())
          .fontSize(14)
          .fontWeight(FontWeight.Regular);
      }
      .width('100%')
      .height(46)
      .alignItems(HorizontalAlign.Start)
      // Keep the model static and scroll the mode only within the space left
      // between the back control and the delete/share actions.
      .padding({ left: 68, right: 128 })
      .position({ x: 0, y: this.topInset + 5 })
      .hitTestBehavior(HitTestMode.None)
      .zIndex(25);
    }
  }

  private galleryFormatLabel(): string {
    if (this.galleryMimeType.length > 0) {
      const mimeType: string = this.galleryMimeType.toLowerCase();
      if (mimeType === 'image/heic' || mimeType === 'image/heif') {
        return 'HEIC';
      }
      if (mimeType === 'image/jpeg' || mimeType === 'image/jpg') {
        return 'JPEG';
      }
      const slash: number = mimeType.lastIndexOf('/');
      return (slash >= 0 ? mimeType.substring(slash + 1) : mimeType).toUpperCase();
    }
    const path: string = this.gallerySandboxPath;
    const dot: number = path.lastIndexOf('.');
    return dot >= 0 ? path.substring(dot + 1).toUpperCase() : '未知';
  }

  private async shareCurrentGalleryPhoto(): Promise<void> {
    const item: GalleryLibraryItem | undefined = this.galleryCurrentItem;
    const path: string = this.gallerySandboxPath;
    if (item === undefined || path.length === 0) {
      this.getUIContext().getPromptAction().showToast({ message: '当前没有可分享的照片' });
      return;
    }

    try {
      const stat: fileIo.Stat = await fileIo.stat(path);
      if (!Number.isSafeInteger(stat.size) || stat.size <= 0) {
        throw new Error('本地照片为空或不可读');
      }
      const uiContext: UIContext = this.getUIContext();
      const context: common.UIAbilityContext = uiContext.getHostContext() as common.UIAbilityContext;
      // Share the sandbox file as a file URI instead of an IMAGE record. This
      // keeps the original HEIC/Live Photo bytes intact and prevents the
      // Huawei share panel from treating the payload as an editable image and
      // silently converting it before delivery.
      const data: systemShare.SharedData = new systemShare.SharedData({
        utd: utd.UniformDataType.FILE_URI,
        uri: fileUri.getUriFromPath(path),
        title: item.displayName
      });
      const controller: systemShare.ShareController = new systemShare.ShareController(data);
      await controller.show(context, {
        selectionMode: systemShare.SelectionMode.SINGLE,
        previewMode: systemShare.SharePreviewMode.DEFAULT
      });
    } catch (error) {
      const message: string = '分享照片失败：' + this.errorMessage(error);
      this.galleryStatus = message;
      this.getUIContext().getPromptAction().showToast({ message: message });
    }
  }

  private galleryPhotoHasQueueReference(path: string): boolean {
    return this.queueItems.some((item: QueueItem): boolean =>
      item.sourceUri === path || item.inputPath === path
    );
  }

  private confirmDeleteCurrentGalleryPhoto(): void {
    const item: GalleryLibraryItem | undefined = this.galleryCurrentItem;
    const tile: GalleryPhotoTile | undefined = item === undefined
      ? undefined
      : this.galleryPhotos.find((photo: GalleryPhotoTile): boolean => photo.item.id === item.id);
    if (item === undefined || tile === undefined || this.galleryLibrary === undefined) return;
    if (this.galleryImporting || this.pageBusy || this.queueRunning || this.galleryQueuePreparing) {
      this.showGallerySuccessToast('当前有文件操作，暂不能删除照片');
      return;
    }
    if (this.galleryPhotoHasQueueReference(tile.path)) {
      this.showGallerySuccessToast('该照片仍被队列记录引用，请先移除队列项目再删除');
      return;
    }

    try {
      this.getUIContext().showAlertDialog({
        title: '删除本地照片？',
        message: '将从 XDRemux 本地图库和应用沙箱中删除“' + item.displayName + '”。手机系统图库中的原图不会受影响。',
        autoCancel: true,
        buttons: [
          {
            value: '取消',
            action: (): void => {}
          },
          {
            value: '删除',
            style: DialogButtonStyle.HIGHLIGHT,
            action: (): void => {
              void this.deleteGalleryPhoto(item.id);
            }
          }
        ]
      });
    } catch (error) {
      this.showGallerySuccessToast('无法打开删除确认窗口');
    }
  }

  private async deleteGalleryPhoto(itemId: string): Promise<void> {
    const index: number = this.galleryPhotos.findIndex((photo: GalleryPhotoTile): boolean =>
      photo.item.id === itemId
    );
    const tile: GalleryPhotoTile | undefined = index >= 0 ? this.galleryPhotos[index] : undefined;
    const library: HarmonyGalleryLibrary | undefined = this.galleryLibrary;
    if (tile === undefined || library === undefined) return;
    if (this.galleryPhotoHasQueueReference(tile.path)) {
      this.showGallerySuccessToast('该照片仍被队列记录引用，请先移除队列项目再删除');
      return;
    }

    try {
      await library.removePhoto(itemId);
      const remainingPhotos: Array<GalleryPhotoTile> = this.galleryPhotos.filter(
        (photo: GalleryPhotoTile): boolean => photo.item.id !== itemId
      );
      void this.galleryThumbnails?.remove(itemId);
      const oldThumbnail: image.PixelMap | undefined = this.galleryThumbnailPixelMapCache.get(itemId);
      this.galleryThumbnailPixelMapCache.delete(itemId);
      this.galleryCachedThumbnailIds = this.galleryCachedThumbnailIds.filter(
        (cachedId: string): boolean => cachedId !== itemId
      );
      this.galleryThumbnailDecodeFailedIds = this.galleryThumbnailDecodeFailedIds.filter(
        (failedId: string): boolean => failedId !== itemId
      );
      this.galleryLoadedPreviewIds = this.galleryLoadedPreviewIds.filter(
        (loadedId: string): boolean => loadedId !== itemId
      );
      if (this.galleryDetailLoadedImageId === itemId) this.galleryDetailLoadedImageId = '';
      this.galleryDetailDecodedImageIds.delete(itemId);
      this.galleryInspectionCache.delete(itemId);
      this.gallerySystemHdrCache.delete(itemId);
      this.galleryDecodedDimensionsCache.delete(itemId);
      this.galleryPhotoSettings.delete(itemId);
      if (oldThumbnail !== undefined) {
        setTimeout((): void => {
          void oldThumbnail.release();
        }, 240);
      }

      this.galleryPhotos = remainingPhotos;
      this.galleryMediaCount = remainingPhotos.length;
      this.gallerySwiperDataSource.replaceAll(remainingPhotos);
      if (remainingPhotos.length > 0) {
        const nextIndex: number = Math.min(index, remainingPhotos.length - 1);
        const nextTile: GalleryPhotoTile = remainingPhotos[nextIndex];
        this.galleryCurrentItem = nextTile.item;
        void this.inspectGallerySelection(nextTile, false, true);
      } else {
        // The detail goes away without closeGalleryDetail(): release its SDR
        // decode and clear the open-time black backdrop here too.
        this.resetGallerySdrCompare();
        this.galleryHeroBackdropOpacity = 0;
        this.cancelGalleryInspection();
        this.galleryCurrentItem = undefined;
        this.galleryDetails = undefined;
        this.galleryClassification = undefined;
        this.clearGalleryPhotoHeaderRefreshTimer();
        this.galleryPhotoHeaderModel = '';
        this.galleryPhotoHeaderMode = '';
        this.gallerySystemImageIsHdr = false;
        this.gallerySandboxPath = '';
        this.galleryMimeType = '';
        this.galleryDetailVisible = false;
        this.galleryDetailMounted = false;
        this.galleryHeroTransitionActive = false;
        this.galleryStatus = '导入照片后会保存在 XDRemux 本地图库中';
      }
      this.operationStatus = '已从 XDRemux 本地图库删除照片';
      this.showGallerySuccessToast('已删除本地照片副本');
    } catch (error) {
      const message: string = '删除照片失败：' + this.errorMessage(error);
      this.galleryStatus = message;
      this.showGallerySuccessToast(message);
    }
  }

  @Available({ minApiVersion: '26.0.0' })
  private updateHdsImmersiveMaterialSupport(): void {
    const supportedTypes: Array<hdsMaterial.MaterialType> = hdsMaterial.getSystemMaterialTypes();
    this.supportsHdsImmersiveMaterial =
      supportedTypes.indexOf(hdsMaterial.MaterialType.IMMERSIVE) >= 0;
  }

  @Available({ minApiVersion: '26.0.0' })
  private hdsSystemMaterialType(): hdsMaterial.MaterialType {
    return hdsMaterial.MaterialType.ADAPTIVE;
  }

  @Available({ minApiVersion: '26.0.0' })
  private hdsSystemMaterialLevel(): hdsMaterial.MaterialLevel {
    return this.supportsHdsImmersiveMaterial
      ? hdsMaterial.MaterialLevel.EXQUISITE
      : hdsMaterial.MaterialLevel.SMOOTH;
  }

  @Available({ minApiVersion: '26.0.0' })
  private hdsTabBarMaterialType(): hdsMaterial.MaterialType {
    return hdsMaterial.MaterialType.IMMERSIVE;
  }

  @Available({ minApiVersion: '26.0.0' })
  private hdsTabBarMaterialLevel(): hdsMaterial.MaterialLevel {
    return hdsMaterial.MaterialLevel.EXQUISITE;
  }

  private systemAccentColorWithAlpha(alpha: number): string {
    try {
      const accent: ColorMetrics = ColorMetrics.resourceColor($r('sys.color.ohos_id_color_activated'));
      return ColorMetrics.rgba(accent.red, accent.green, accent.blue, Math.max(0, Math.min(1, alpha))).color;
    } catch (_error) {
      return '#00000000';
    }
  }

  @Builder
  private ownGalleryPage() {
    Column() {
      Text(String(this.galleryMediaCount) + ' 张 · XDRemux 保存在本机的副本')
        .fontSize(13)
        .fontColor($r('sys.color.font_secondary'))
        .width('100%')
        .padding({ left: 20, right: 16, top: 10, bottom: 12 });

      if (this.galleryLoading && this.galleryPhotos.length === 0) {
        Column() {
          LoadingProgress().width(38).height(38);
          Text('正在打开本地图库…')
            .fontSize(14)
            .fontColor($r('sys.color.font_secondary'))
            .margin({ top: 12 });
        }
        .layoutWeight(1)
        .width('100%')
        .justifyContent(FlexAlign.Center)
        .alignItems(HorizontalAlign.Center);
      } else if (this.galleryPhotos.length === 0) {
        Column() {
          Text(this.galleryLoadError.length > 0 ? '本地图库暂时无法打开' : '还没有导入照片')
            .fontSize(19)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('sys.color.font_primary'))
            .textAlign(TextAlign.Center);
          Text(this.galleryLoadError.length > 0
            ? this.galleryLoadError
            : '从系统图库导入照片，可随时查看原片、另存或加入转换。')
            .fontSize(14)
            .fontColor(this.galleryLoadError.length > 0
              ? $r('sys.color.ohos_id_color_alert')
              : $r('sys.color.font_secondary'))
            .textAlign(TextAlign.Center)
            .lineHeight(22)
            .margin({ top: 9 });
          if (this.galleryLoadError.length > 0) {
            Button('重试')
              .height(42)
              .margin({ top: 14 })
              .enabled(!this.galleryLoading)
              .onClick((): void => {
                void this.loadGalleryLibrary();
              });
          }
        }
        .layoutWeight(1)
        .width('100%')
        .justifyContent(FlexAlign.Center)
        .alignItems(HorizontalAlign.Center)
        .padding({ left: 32, right: 32, bottom: 40 });
      } else {
        Grid(this.galleryScrollController) {
            LazyForEach(this.gallerySwiperDataSource, (tile: GalleryPhotoTile) => {
              GridItem() {
                Stack() {
                  if (this.galleryGridThumbnailPath(tile.item.id).length > 0) {
                    // A small upright JPEG, decoded synchronously: a tile rebuilt
                    // while scrolling shows its photo in the same frame instead
                    // of an empty cell. SDR, like the frame the detail opens
                    // from, so the shared-element transition matches.
                    Image('file://' + this.galleryGridThumbnailPath(tile.item.id))
                      .width('100%')
                      .height('100%')
                      .objectFit(ImageFit.Cover)
                      .autoResize(true)
                      .syncLoad(true)
                      .dynamicRangeMode(DynamicRangeMode.STANDARD)
                      // Fades in only when it arrives for a built tile (in animateTo).
                      .transition(TransitionEffect.OPACITY)
                      .onError((): void => {
                        this.onGalleryGridThumbnailError(tile.item.id);
                      });
                  } else {
                    if (!this.galleryGridShowsOriginal(tile.item.id) || !this.galleryPreviewIsLoaded(tile.item.id)) {
                      Stack({ alignContent: Alignment.Center }) {
                        SymbolGlyph($r('sys.symbol.picture'))
                          .fontSize(20)
                          .fontColor(['#55FFFFFF']);
                      }
                      .width('100%')
                      .height('100%')
                      .backgroundColor('#181B20');
                    }
                    if (this.galleryGridShowsOriginal(tile.item.id)) {
                      // No thumbnail could be made: decode the original as before.
                      Image('file://' + tile.path)
                        .width('100%')
                        .height('100%')
                        .orientation(ImageRotateOrientation.AUTO)
                        .objectFit(ImageFit.Cover)
                        .autoResize(true)
                        .dynamicRangeMode(DynamicRangeMode.STANDARD)
                        .opacity(this.galleryPreviewIsLoaded(tile.item.id) ? 1 : 0)
                        .onComplete((event): void => {
                          this.onGalleryPreviewDecoded(tile.item.id, Number(event?.width ?? 0),
                            Number(event?.height ?? 0));
                        });
                    }
                  }
                  if (tile.item.stillOnly) {
                    Text('静帧').fontSize(11).fontColor(Color.White)
                      .padding({ left: 7, right: 7, top: 3, bottom: 3 })
                      .backgroundColor('#99000000').borderRadius(10).position({ left: 6, bottom: 6 });
                  }
                }
                .width('100%')
                .aspectRatio(1)
                .clip(true)
                .borderRadius(10)
                .backgroundColor($r('sys.color.background_tertiary'))
                .geometryTransition(tile.item.id === this.galleryCurrentItem?.id && this.galleryHeroTransitionActive
                  ? this.galleryTransitionId(tile.item.id) : '', { follow: true })
                .zIndex(tile.item.id === this.galleryCurrentItem?.id && this.galleryHeroTransitionActive ? 30 : 0)
                .transition(TransitionEffect.IDENTITY)
                .onAppear((): void => {
                  this.onGalleryGridTileAppear(tile);
                })
                .onDisAppear((): void => {
                  this.onGalleryGridTileDisappear(tile.item.id);
                })
                .onClick((): void => {
                  this.openGalleryTile(tile);
                });
              }
              .zIndex(tile.item.id === this.galleryCurrentItem?.id && this.galleryHeroTransitionActive ? 30 : 0)
            }, (tile: GalleryPhotoTile) => tile.item.id);
        }
        .columnsTemplate(this.splitLayout() ? '1fr 1fr 1fr 1fr 1fr' : '1fr 1fr 1fr')
        .columnsGap(4)
        .rowsGap(4)
        // Rows built ahead of the viewport (above and below). Thumbnail
        // tiles are cheap, so build enough that a normal fling lands on
        // tiles that are already decoded.
        .cachedCount(4)
        .padding({ left: 12, right: 12, bottom: 6 })
        .layoutWeight(1)
        .width('100%')
        .clipContent(ContentClipMode.BOUNDARY);

        if (this.galleryLoadError.length > 0) {
          Text(this.galleryLoadError)
            .fontSize(12)
            .fontColor($r('sys.color.ohos_id_color_alert'))
            .width('100%')
            .padding({ left: 18, right: 18, top: 5, bottom: 5 });
        }
      }
      Row({ space: 10 }) {
        if (this.galleryPhotos.length > 0) {
          Button('全部加入转换').layoutWeight(1).height(48)
            .backgroundColor($r('sys.color.background_primary'))
            .fontColor($r('sys.color.font_emphasize'))
            .enabled(this.canEditQueue() && !this.galleryImporting && !this.galleryQueuePreparing)
            .onClick((): void => { void this.enqueueAllGalleryPhotos(); });
        }
        Button(this.galleryImporting ? '正在导入…' : '从系统图库导入').layoutWeight(1).height(48)
          .enabled(!this.galleryImporting && !this.galleryLoading && this.galleryLibraryReady && !this.galleryQueuePreparing)
          .onClick((): void => { void this.importGalleryPhotos(); });
      }.width('100%').padding({ left: 16, right: 16, top: 8, bottom: 12 });
    }
    .width('100%')
    .height('100%')
    .backgroundColor(ColorMetrics.rgba(0, 0, 0, this.galleryHeroBackdropOpacity).color);
  }

  @Builder
  private galleryActionTabContent() {
    Row() {}
      .width('100%')
      .height('100%')
      .hitTestBehavior(HitTestMode.None);
  }

  @Builder
  private galleryConvertActionTab() {
    Column({ space: 3 }) {
      SymbolGlyph($r('sys.symbol.play_arrow_triangle_2_circlepath'))
        .fontSize(20)
        .fontColor([this.canConvertGalleryPhotoDirectly()
          ? $r('sys.color.font_primary')
          : $r('sys.color.font_secondary')]);
      Text(this.gallerySingleConvertNeedsQueue() ? '加入并转换' : '另存到应用图库')
        .minFontSize(8).maxFontSize(10).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
        .fontColor(this.canConvertGalleryPhotoDirectly()
          ? $r('sys.color.font_primary')
          : $r('sys.color.font_secondary'));
    }
    .width('100%')
    .height('100%')
    .justifyContent(FlexAlign.Center)
    .alignItems(HorizontalAlign.Center)
    .hitTestBehavior(HitTestMode.Default)
    .accessibilityText(this.gallerySingleConvertNeedsQueue() ? '在队列中单独转换这张 Live Photo' : '转换并保存为本地图库新图')
    .onClick((): void => {
      if (!this.canConvertGalleryPhotoDirectly()) {
        this.showGallerySuccessToast(this.galleryConversionUnavailableMessage());
        return;
      }
      if (this.gallerySingleConvertNeedsQueue()) {
        // Live Photo pairing and .pvt export live on the queue item; convert
        // only this item there so the motion part is not dropped.
        void this.convertGallerySelection(true);
        return;
      }
      void this.convertGalleryPhotoDirectly();
    });
  }

  @Builder
  private galleryQueueActionTab() {
    Stack({ alignContent: Alignment.Center }) {
      Column() {
        Button({ type: ButtonType.Circle, stateEffect: false }) {
          Column() {
            SymbolGlyph($r('sys.symbol.plus'))
              .fontSize(22)
              .fontColor([$r('sys.color.ohos_id_color_primary_contrary')])
              .hitTestBehavior(HitTestMode.None);
            Text(this.galleryQueueItemId ? '查看转换' : '加入转换')
              .fontSize(8)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('sys.color.ohos_id_color_primary_contrary'))
              .maxLines(1)
              .height(12)
              .hitTestBehavior(HitTestMode.None);
          }
          .width('100%')
          .height('100%')
          .justifyContent(FlexAlign.Center)
          .alignItems(HorizontalAlign.Center);
        }
        .width(52)
        .height(52)
        .backgroundColor(Color.Transparent)
        .systemMaterial(new uiMaterial.ImmersiveMaterial({
          style: uiMaterial.ImmersiveStyle.THIN,
          materialColor: this.systemAccentColorWithAlpha(0.72),
          interactive: true,
          lightEffect: { color: this.systemAccentColorWithAlpha(0.58) }
        }))
        .hitTestBehavior(HitTestMode.Default)
        .accessibilityText(this.galleryQueueItemId ? '查看转换详情' : '加入转换')
        .onClick((): void => {
          if (this.galleryQueueItemId && this.queueController?.get(this.galleryQueueItemId)) {
            this.openGalleryQueuePhoto(this.galleryQueueItemId);
            return;
          }
          if (!this.galleryCanConvertInSelectedMode()) {
            const message: string = this.galleryConversionUnavailableMessage();
            this.galleryStatus = message;
            this.getUIContext().getPromptAction().showToast({ message: message });
            return;
          }
          if (this.galleryQueuePreparing || this.galleryImporting || this.pageBusy ||
            this.galleryDetails === undefined || this.galleryClassification === undefined ||
            !this.settingsLoaded || !this.queueLoaded || !this.queueReady || this.queueRecoveryRequired) return;
          void this.convertGallerySelection(false);
        });
      }
      .width('100%')
      .height(60)
      .justifyContent(FlexAlign.Start)
      .alignItems(HorizontalAlign.Center)
      .offset({ x: 0, y: -4 });
    }
    .width('100%')
    .height(60)
    .zIndex(2)
    .hitTestBehavior(HitTestMode.Transparent);
  }

  @Builder
  private gallerySettingsActionTab() {
    Column({ space: 3 }) {
      SymbolGlyph($r('sys.symbol.gearshape'))
        .fontSize(20)
        .fontColor([$r('sys.color.font_primary')]);
      Text('转换设置')
        .fontSize(10)
        .fontColor($r('sys.color.font_primary'));
    }
    .width('100%')
    .height('100%')
    .justifyContent(FlexAlign.Center)
    .alignItems(HorizontalAlign.Center)
    .hitTestBehavior(HitTestMode.Default)
    .accessibilityText('此照片的转换设置')
    .onClick((): void => {
      if (!this.settingsLoaded || this.settingsSaving || this.galleryImporting) return;
      this.openGalleryPhotoSettings();
    });
  }

  private openGalleryPhotoSettings(): void {
    if (!this.galleryCurrentItem || this.galleryImporting) return;
    const input: PhotoPlanInput = this.galleryPlanInput();
    const saved: NativeSettings | undefined = this.galleryPhotoSettings.get(input.id);
    if (saved) input.modeOverride = this.modeSnapshotForSettings(saved);
    this.editorItem = input;
    this.editLiveFirst = false;
    this.openPanel('galleryOptions');
  }

  private galleryThumbnailStripVisible(): boolean {
    return this.galleryChromeVisible && this.galleryInfoPanelVisible &&
      this.galleryPanelHeight <= GALLERY_DETAIL_PANEL_COLLAPSED_HEIGHT + 4 && !this.galleryHeroOpening;
  }

  private galleryThumbnailStripTop(): number {
    return Math.max(0, this.galleryViewportHeight - GALLERY_DETAIL_PANEL_BOTTOM_INSET -
      GALLERY_DETAIL_PANEL_COLLAPSED_HEIGHT - GALLERY_DETAIL_THUMBNAIL_GAP -
      GALLERY_DETAIL_THUMBNAIL_STRIP_HEIGHT);
  }

  @Builder
  private galleryThumbnailStrip() {
    // A horizontal List: LazyForEach inside a Row built every cell, and each
    // cell's onAppear started a thumbnail decode for every photo at once.
    List({ space: 8, scroller: this.galleryThumbnailScroller }) {
      LazyForEach(this.gallerySwiperDataSource, (tile: GalleryPhotoTile) => {
        ListItem() {
          Stack() {
            if (this.galleryCachedThumbnailIds.includes(tile.item.id) &&
              this.galleryThumbnailPixelMapCache.get(tile.item.id) !== undefined) {
              Image(this.galleryThumbnailPixelMapCache.get(tile.item.id) as image.PixelMap)
                .width(58)
                .height(70)
                .orientation(ImageRotateOrientation.AUTO)
                .objectFit(ImageFit.Cover)
                .autoResize(true)
                .backgroundColor('#17191D');
            } else if (this.galleryThumbnailDecodeFailedIds.includes(tile.item.id)) {
              Image('file://' + tile.path)
                .width(58)
                .height(70)
                .orientation(ImageRotateOrientation.AUTO)
                .objectFit(ImageFit.Cover)
                .autoResize(true)
                .dynamicRangeMode(DynamicRangeMode.STANDARD)
                .backgroundColor('#17191D');
            } else {
              Stack({ alignContent: Alignment.Center }) {
                SymbolGlyph($r('sys.symbol.picture'))
                  .fontSize(16)
                  .fontColor(['#55FFFFFF']);
              }
              .width(58)
              .height(70)
              .backgroundColor('#17191D');
            }
            if (tile.item.id === this.galleryCurrentItem?.id) {
              Blank()
                .width(58)
                .height(70)
                .border({ width: 2, color: $r('sys.color.ohos_id_color_activated') })
                .borderRadius(9);
            }
          }
          .width(58)
          .height(70)
          .clip(true)
          .borderRadius(9)
          .backgroundColor('#17191D')
          .onAppear((): void => {
            this.touchGalleryThumbnail(tile);
          })
          .onClick((): void => {
              const targetIndex: number = this.galleryPhotos.findIndex(
                (photo: GalleryPhotoTile): boolean => photo.item.id === tile.item.id
              );
              if (targetIndex < 0) return;
              this.centerGalleryThumbnail(targetIndex);
              if (targetIndex !== this.galleryCurrentPhotoIndex()) {
                try {
                  this.galleryDetailSwiperController.changeIndex(targetIndex, false);
                } catch (error) {
                  void this.inspectGallerySelection(tile, false, true);
                }
              }
          });
        }
      }, (tile: GalleryPhotoTile): string => tile.item.id);
    }
    .listDirection(Axis.Horizontal)
    .cachedCount(4)
    .contentStartOffset(18)
    .contentEndOffset(18)
    .width('100%')
    .height(74)
    .scrollBar(BarState.Off)
    .onAppear((): void => {
      this.centerGalleryThumbnail(this.galleryCurrentPhotoIndex(), false);
    })
    .position({ x: 0, y: this.galleryThumbnailStripTop() })
    .opacity(this.galleryThumbnailStripVisible() ? 1 : 0)
    // HitTestMode.None only exempts the Scroll itself: its clickable
    // thumbnails sit above the expanded info/settings panel (zIndex 9) and
    // would still take taps meant for the panel, switching photos. Hidden
    // keeps the layout (and scroller position) but drops the whole subtree
    // from hit testing.
    .visibility(this.galleryThumbnailStripVisible() ? Visibility.Visible : Visibility.Hidden)
    .hitTestBehavior(this.galleryThumbnailStripVisible() ? HitTestMode.Default : HitTestMode.None)
    .zIndex(9);
  }

  /**
   * HDR/SDR toggle and hold-to-compare button: tapping switches between HDR
   * and SDR; holding compares SDR immediately and restores HDR on release.
   */
  @Builder
  private gallerySdrCompareButton() {
    if (this.canCompareGallerySdr() && this.galleryThumbnailStripVisible()) {
      Button({ type: ButtonType.Circle, stateEffect: false }) {
        Text(this.gallerySdrCompareLoading ? '…' : this.gallerySdrCompareActive ? 'SDR' : 'HDR')
          .fontSize(10)
          .fontWeight(FontWeight.Bold)
          .fontColor(this.gallerySdrCompareActive ? $r('sys.color.font_emphasize') : $r('sys.color.font_primary'));
      }
      .width(40)
      .height(40)
      .backgroundEffect({ radius: 24, saturation: 1.12, brightness: 1.0 })
      .backgroundColor(this.isSystemDarkMode() ? '#66000000' : '#66FFFFFF')
      .hitTestBehavior(HitTestMode.Block)
      .accessibilityText(this.gallerySdrCompareActive ? '正在显示 SDR，点击切回 HDR' : '点击或按住显示 SDR')
      .onTouch((event: TouchEvent): void => {
        if (event.type === TouchType.Down) {
          this.gallerySdrButtonTouchHadLocked = this.gallerySdrCompareLocked;
          this.gallerySdrButtonDownAt = Date.now();
          if (!this.gallerySdrCompareLocked) {
            this.beginGallerySdrCompare();
          }
        } else if (event.type === TouchType.Up) {
          if (this.gallerySdrButtonTouchHadLocked) {
            this.gallerySdrCompareLocked = false;
            this.endGallerySdrCompare();
          } else {
            const touch: TouchObject | undefined = event.touches.length > 0 ? event.touches[0] : undefined;
            const insideButton: boolean = touch === undefined ||
              (touch.x >= -12 && touch.x <= 52 && touch.y >= -12 && touch.y <= 52);
            if (insideButton && Date.now() - this.gallerySdrButtonDownAt < GALLERY_SDR_HOLD_MS) {
              this.gallerySdrCompareLocked = true;
              this.gallerySdrCompareHolding = false;
            } else {
              this.gallerySdrCompareLocked = false;
              this.endGallerySdrCompare();
            }
          }
        } else if (event.type === TouchType.Cancel) {
          if (!this.gallerySdrButtonTouchHadLocked) {
            this.endGallerySdrCompare();
          }
        }
      })
      .position({
        x: Math.max(0, this.galleryViewportWidth - 18 - 40),
        y: Math.max(0, this.galleryThumbnailStripTop() - GALLERY_DETAIL_THUMBNAIL_GAP - 40)
      })
      .zIndex(22);
    }
  }

  private galleryTopActionMaterial(): uiMaterial.ImmersiveMaterial {
    return new uiMaterial.ImmersiveMaterial({
      style: uiMaterial.ImmersiveStyle.ULTRA_THIN,
      colorInvert: false,
      interactive: true,
      // Keep the system's neutral white light response; the accent-color tint
      // made the glass look blue at rest.
      lightEffect: {}
    });
  }

  @Builder
  private galleryDeleteButton() {
    Button({ type: ButtonType.Circle, stateEffect: false }) {
      SymbolGlyph($r('sys.symbol.trash'))
        .fontSize(18)
        .fontColor([$r('sys.color.font_primary')]);
    }
    .width(40)
    .height(40)
    .systemMaterial(this.galleryTopActionMaterial())
    .backgroundColor(Color.Transparent)
    .accessibilityText('删除本地照片')
    .onClick((): void => {
      this.confirmDeleteCurrentGalleryPhoto();
    });
  }

  @Builder
  private galleryShareButton() {
    Button({ type: ButtonType.Circle, stateEffect: false }) {
      SymbolGlyph($r('sys.symbol.share'))
        .fontSize(18)
        .fontColor([$r('sys.color.font_primary')]);
    }
    .width(40)
    .height(40)
    .systemMaterial(this.galleryTopActionMaterial())
    .backgroundColor(Color.Transparent)
    .accessibilityText('分享照片')
    .onClick((): void => {
      void this.shareCurrentGalleryPhoto();
    });
  }

  @Builder
  private galleryDetailTopActionBar() {
    if (this.galleryChromeVisible && this.galleryCurrentItem !== undefined) {
      Stack() {
        Button({ type: ButtonType.Circle, stateEffect: false }) {
          SymbolGlyph($r('sys.symbol.chevron_left'))
            .fontSize(18)
            .fontColor([$r('sys.color.font_primary')]);
        }
        .width(40)
        .height(40)
        .systemMaterial(this.galleryTopActionMaterial())
        .backgroundColor(Color.Transparent)
        .accessibilityText('返回图库')
        .onClick((): void => {
          this.closeGalleryDetail();
        })
        .position({ x: 20, y: 0 })
        .zIndex(24);

        Row({ space: 8 }) {
          this.galleryDeleteButton();
          this.galleryShareButton();
        }
        .width('100%')
        .height(40)
        .padding({ right: 12 })
        .justifyContent(FlexAlign.End)
        .alignItems(VerticalAlign.Center)
        .position({ x: 0, y: 0 })
        .zIndex(23);
      }
      .width('100%')
      .height(40)
      .position({ x: 0, y: 0 });
    }
  }

  @Builder
  private galleryDetailInfoPanel() {
    Stack() {
      if (this.galleryPanelHeight > GALLERY_DETAIL_PANEL_COLLAPSED_HEIGHT + 1) {
        Column()
          .width('100%')
          .height('100%')
          .backgroundEffect({
            radius: 32,
            saturation: 1.12,
            brightness: 1.0
          })
          .backgroundColor(this.galleryDetailScrimColor())
          .borderRadius(26)
          // Without clipping, the blur layer kept square corners that
          // rendered black outside the 26vp radius.
          .clip(true)
          .hitTestBehavior(HitTestMode.None);
      }
      Column() {
      Row() {
        Blank();
        Column()
          .width(38)
          .height(5)
          .backgroundColor(this.galleryPanelHeight <= GALLERY_DETAIL_PANEL_COLLAPSED_HEIGHT + 1
            ? '#80FFFFFF' : '#AFFFFFFF')
          .borderRadius(3)
          .shadow({ radius: 5, color: '#99000000', offsetY: 1 });
        Blank();
      }
      .width('100%')
      .height(GALLERY_DETAIL_PANEL_HANDLE_HEIGHT)
      .justifyContent(FlexAlign.Center)
      .hitTestBehavior(HitTestMode.BLOCK_HIERARCHY)
      .priorityGesture(
        PanGesture({ fingers: 1, distance: 2 })
          .onActionStart((): void => {
            this.galleryPanelDragStart();
          })
          .onActionUpdate((event: GestureEvent): void => {
            this.galleryPanelDragUpdate(event);
          })
          .onActionEnd((event: GestureEvent): void => {
            this.galleryPanelDragEnd(event);
          }),
        GestureMask.IgnoreInternal
      );
      Scroll() {
      Column() {
        Row() {
          Column() {
            Text(this.galleryFormatLabel())
              .fontSize(30)
              .fontWeight(FontWeight.Bold)
              .fontColor(this.galleryInfoPanelPrimaryTextColor());
            Text(String(this.galleryDetails?.width ?? 0) + ' × ' +
              String(this.galleryDetails?.height ?? 0) + ' · ' +
              formatHdrKindLabel(this.galleryDetails?.hdrKind, this.galleryDetails?.hdrParseError))
              .fontSize(14)
              .fontColor(this.galleryInfoPanelSecondaryTextColor())
              .margin({ top: 4 });
            if (this.galleryDetails?.edrScale !== undefined || this.galleryDetails?.gainMapMax !== undefined) {
              Text('EDR 增益：' + formatEdrScale(this.galleryDetails?.edrScale) +
                ' · 增益上限：' + formatGainMapMax(this.galleryDetails?.gainMapMax))
                .fontSize(12)
                .fontColor(this.galleryInfoPanelSecondaryTextColor())
                .margin({ top: 3 });
            }
          }
          .alignItems(HorizontalAlign.Start)
          .layoutWeight(1);
          Text(this.galleryClassification?.family ?? '照片')
            .fontSize(13)
            .fontColor($r('sys.color.ohos_id_color_activated'))
            .padding({ left: 12, right: 12, top: 7, bottom: 7 })
            .backgroundColor($r('sys.color.background_tertiary'))
            .borderRadius(18);
        }
        .width('100%');

        Text(this.galleryCurrentItem?.displayName ?? '本地照片')
          .fontSize(13)
          .fontColor(this.galleryInfoPanelSecondaryTextColor())
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .width('100%')
          .margin({ top: 8 });
        if (this.gallerySandboxPath.length > 0) {
          Text('本地图库原图已校验 · ' + String(this.galleryCopiedBytes) + ' B')
            .fontSize(12)
            .fontColor(this.galleryInfoPanelSecondaryTextColor())
            .width('100%')
            .margin({ top: 6 });
        }

        Divider().color($r('sys.color.ohos_id_color_list_separator')).margin({ top: 14, bottom: 12 });
        if (this.galleryDetails?.motionPhoto === true) {
          Text(this.gallerySingleConvertNeedsQueue() ? 'Live Photo · 转换单张会在队列中单独转换这张照片，完成后可导出 HEIC + MOV 或 .pvt 包' : 'Live Photo · 转换后可在队列详情中导出 HEIC + MOV 或 .pvt 包')
            .fontSize(13)
            .fontColor(this.galleryInfoPanelPrimaryTextColor())
            .width('100%')
            .margin({ bottom: 10 });
        }
        if (this.galleryDetails?.huaweiPortrait === true && this.galleryDetails?.huaweiPortraitReady !== true) {
          Text('已识别华为人像，但当前结构暂不支持转换为 Apple 人像。')
            .fontSize(12)
            .fontColor(this.galleryInfoPanelSecondaryTextColor())
            .width('100%')
            .margin({ bottom: 10 });
        }
        Text('转换方式')
          .fontSize(16)
          .fontWeight(FontWeight.Medium)
          .fontColor(this.galleryInfoPanelPrimaryTextColor())
          .width('100%');
        if (this.galleryCurrentItem?.stillOnly) {
          Text('应用图库仅保留这组实况的静帧').fontSize(13).fontColor(this.galleryInfoPanelSecondaryTextColor())
            .width('100%').margin({ top: 6 });
        }
        Text('此照片设置：' + (this.settingsLoaded ? this.galleryPhotoSettingsSummary() : '设置加载中…'))
          .fontSize(14)
          .fontColor(this.galleryInfoPanelPrimaryTextColor())
          .width('100%')
          .margin({ top: 6 });
        Text('转换会生成新图片并保留原图；导出时可选择保存位置。')
          .fontSize(12)
          .fontColor(this.galleryInfoPanelSecondaryTextColor())
          .width('100%')
          .margin({ top: 4, bottom: 10 });
        Text(this.galleryStatus)
          .fontSize(12)
          .fontColor(this.galleryStatus.indexOf('失败') >= 0
            ? $r('sys.color.ohos_id_color_alert')
            : this.galleryInfoPanelSecondaryTextColor())
          .width('100%')
          .margin({ top: 8 });

        Divider().color($r('sys.color.ohos_id_color_list_separator')).margin({ top: 14, bottom: 6 });
        Text('照片信息')
          .fontSize(15)
          .fontWeight(FontWeight.Medium)
          .fontColor(this.galleryInfoPanelPrimaryTextColor())
          .width('100%')
          .margin({ top: 8, bottom: 4 });
        if (this.galleryDetails !== undefined) {
          Text('相机  ' + this.display(this.galleryDetails.make) + ' ' + this.display(this.galleryDetails.model))
            .fontSize(14)
            .fontColor(this.galleryInfoPanelPrimaryTextColor())
            .width('100%');
          Text('拍摄时间  ' + this.display(this.galleryDetails.dateTime))
            .fontSize(13)
            .fontColor(this.galleryInfoPanelSecondaryTextColor())
            .width('100%')
            .margin({ top: 8 });
          Text('曝光  ' + this.display(this.galleryDetails.exposureTime) + ' · 光圈  ' +
            this.display(this.galleryDetails.fNumber) + ' · ISO  ' + this.display(this.galleryDetails.iso))
            .fontSize(13)
            .fontColor(this.galleryInfoPanelSecondaryTextColor())
            .width('100%')
            .margin({ top: 8 });
          Text('焦距  ' + this.display(this.galleryDetails.focalLength) + ' · 35mm  ' +
            this.display(this.galleryDetails.focalLength35mm) + ' · 曝光补偿  ' +
            this.display(this.galleryDetails.exposureBias))
            .fontSize(13)
            .fontColor(this.galleryInfoPanelSecondaryTextColor())
            .width('100%')
            .margin({ top: 8 });
          Text('拍摄分类  ' + (this.galleryClassification?.family ?? '未知') +
            (this.galleryClassification?.modeKey !== null && this.galleryClassification?.modeKey !== undefined
              ? ' · ' + this.galleryClassification.modeKey
              : ''))
            .fontSize(13)
            .fontColor(this.galleryInfoPanelSecondaryTextColor())
            .width('100%')
            .margin({ top: 8 });
          if (appleMetadataRows(this.galleryDetails).length > 0) {
            Column() {
              Row() {
                Text('Apple 元数据')
                  .fontSize(15)
                  .fontWeight(FontWeight.Medium)
                  .fontColor(this.galleryInfoPanelPrimaryTextColor())
                  .layoutWeight(1)
                Text(this.vendorBlockExpanded('apple') ? '收起' : '展开')
                  .fontSize(13)
                  .fontColor(this.galleryInfoPanelSecondaryTextColor())
              }
              .width('100%')
              .margin({ top: 14 })
              .onClick((): void => {
                this.toggleVendorBlock('apple');
              })
              if (this.vendorBlockExpanded('apple')) {
                ForEach(appleMetadataRows(this.galleryDetails), (row: VendorPrivateRow) => {
                  Text(row.label + '  ' + row.text)
                    .fontSize(13)
                    .fontColor(this.galleryInfoPanelSecondaryTextColor())
                    .width('100%')
                    .margin({ top: 8 });
                }, (row: VendorPrivateRow) => 'gallery-apple:' + row.label);
              }
            }
            .width('100%')
            .alignItems(HorizontalAlign.Start);
          }
          ForEach(vendorPrivateBlocks(this.galleryDetails), (block: VendorPrivateBlock) => {
            Column() {
              Row() {
                Text(block.title)
                  .fontSize(15)
                  .fontWeight(FontWeight.Medium)
                  .fontColor(this.galleryInfoPanelPrimaryTextColor())
                  .layoutWeight(1)
                Text(this.vendorBlockExpanded(block.brand) ? '收起' : '展开')
                  .fontSize(13)
                  .fontColor(this.galleryInfoPanelSecondaryTextColor())
              }
              .width('100%')
              .margin({ top: 14 })
              .onClick((): void => {
                this.toggleVendorBlock(block.brand);
              })
              if (this.vendorBlockExpanded(block.brand)) {
                ForEach(block.rows, (row: VendorPrivateRow) => {
                  Text(row.label + '  ' + row.text)
                    .fontSize(13)
                    .fontColor(this.galleryInfoPanelSecondaryTextColor())
                    .width('100%')
                    .margin({ top: 8 });
                }, (row: VendorPrivateRow) => block.brand + ':' + row.label);
              }
            }
            .width('100%')
            .alignItems(HorizontalAlign.Start)
          }, (block: VendorPrivateBlock) => block.brand);
        }
      }
      .alignItems(HorizontalAlign.Start)
      .width('100%')
      .padding({ top: 12, bottom: 12 })
      .onAreaChange((_oldArea: Area, newArea: Area): void => {
        const contentHeight: number = Number(newArea.height);
        if (Math.abs(contentHeight - this.galleryInfoPanelContentHeight) < 1) return;
        this.galleryInfoPanelContentHeight = contentHeight;
        if (this.galleryPanelHeight > GALLERY_DETAIL_PANEL_COLLAPSED_HEIGHT + 1) {
          const targetHeight: number = this.galleryPanelMaximumHeight();
          if (Math.abs(targetHeight - this.galleryPanelHeight) > 2) {
            this.galleryPanelHeight = targetHeight;
          }
        }
      });
    }
      .layoutWeight(1)
      .width('100%')
      .padding({ bottom: 24 })
      .opacity(Math.max(0, Math.min(1,
        (this.galleryPanelHeight - GALLERY_DETAIL_PANEL_COLLAPSED_HEIGHT) / 76)))
      .parallelGesture(
        PanGesture({ fingers: 1, distance: 2 })
          .onActionStart((): void => {
            this.galleryPanelBodyDragStart();
          })
          .onActionUpdate((event: GestureEvent): void => {
            this.galleryPanelBodyDragUpdate(event);
          })
          .onActionEnd((event: GestureEvent): void => {
            this.galleryPanelBodyDragEnd(event);
          }),
        GestureMask.Normal
      )
      .nestedScroll({
        scrollForward: NestedScrollMode.PARENT_FIRST,
        scrollBackward: NestedScrollMode.SELF_FIRST
      })
      .onAreaChange((_oldArea: Area, newArea: Area): void => {
        this.galleryInfoPanelScrollViewportHeight = Number(newArea.height);
      });
      Blank()
        .height(GALLERY_DETAIL_BAR_HEIGHT)
        .hitTestBehavior(HitTestMode.None);
    }
    .width('100%')
    .height(this.galleryPanelHeight)
    .padding({ left: 18, right: 18, bottom: 0 })
  }
  .width(Math.max(0, this.galleryViewportWidth - 32))
  .height(this.galleryPanelHeight)
    .position({ x: 16, y: this.galleryPanelTop() })
    .zIndex(8);
  }

  @Builder
  private galleryDetailPage() {
    Stack() {
      Stack() {
        Stack() {
        if (this.galleryPhotos.length > 0) {
          Swiper(this.galleryDetailSwiperController) {
            LazyForEach(this.gallerySwiperDataSource, (tile: GalleryPhotoTile) => {
                Stack({ alignContent: Alignment.Center }) {
                  Stack() {
                    if (tile.item.id === this.galleryCurrentItem?.id &&
                      tile.item.id === this.galleryHeroFallbackItemId) {
                      // Keep SDR only for the source used by the entrance
                      // shared-element handoff; the HDR frame is prepared below.
                      Image('file://' + tile.path)
                        .width('100%')
                        .height('100%')
                        .orientation(ImageRotateOrientation.AUTO)
                        .objectFit(ImageFit.Contain)
                        .autoResize(true)
                        .draggable(false)
                        .dynamicRangeMode(DynamicRangeMode.HIGH)
                        .visibility(this.galleryShowsSdrCompare(tile.item.id) ? Visibility.Hidden : Visibility.Visible)
                        .onComplete((event): void => {
                          this.onGalleryDetailImageDecoded(tile.item.id, Number(event?.width ?? 0),
                            Number(event?.height ?? 0));
                        });
                      Image('file://' + tile.path)
                        .width('100%')
                        .height('100%')
                        .orientation(ImageRotateOrientation.AUTO)
                        .objectFit(ImageFit.Contain)
                        .autoResize(true)
                        .draggable(false)
                        .dynamicRangeMode(DynamicRangeMode.STANDARD)
                        .opacity(tile.item.id === this.galleryCurrentItem?.id && !this.galleryHeroOpening &&
                          this.galleryDetailLoadedImageId === tile.item.id ? 0 : 1)
                        .onComplete((event): void => {
                          this.onGalleryDetailImageDecoded(tile.item.id, Number(event?.width ?? 0),
                            Number(event?.height ?? 0), false);
                        });
                    } else {
                      // Pre-decode adjacent Swiper pages in HDR as well, so a
                      // swipe never promotes a previously visible SDR page.
                      Image('file://' + tile.path)
                        .width('100%')
                        .height('100%')
                        .orientation(ImageRotateOrientation.AUTO)
                        .objectFit(ImageFit.Contain)
                        .autoResize(true)
                        .draggable(false)
                        .dynamicRangeMode(DynamicRangeMode.HIGH)
                        .visibility(this.galleryShowsSdrCompare(tile.item.id) ? Visibility.Hidden : Visibility.Visible)
                        .onComplete((event): void => {
                          this.onGalleryDetailImageDecoded(tile.item.id, Number(event?.width ?? 0),
                            Number(event?.height ?? 0));
                        });
                    }
                    if (tile.item.id === this.galleryCurrentItem?.id &&
                      tile.item.id === this.galleryHeroFallbackItemId &&
                      this.galleryDetailPreviewPixelMap(tile.item.id) !== undefined) {
                      // Keep the entry preview until the HDR frame completes
                      // its reveal; never reuse the low-resolution layer for swipes.
                      Image(this.galleryDetailPreviewPixelMap(tile.item.id) as image.PixelMap)
                        .width('100%')
                        .height('100%')
                        .orientation(ImageRotateOrientation.AUTO)
                        .objectFit(ImageFit.Contain)
                        .autoResize(true)
                        .draggable(false)
                        .dynamicRangeMode(DynamicRangeMode.STANDARD)
                        .opacity(!this.galleryHeroOpening &&
                          this.galleryDetailLoadedImageId === tile.item.id ? 0 : 1)
                        .hitTestBehavior(HitTestMode.None);
                    }
                    if (this.gallerySdrPixelMap !== undefined && this.gallerySdrPixelMapItemId === tile.item.id) {
                      // The screen-size SDR decode, mounted transparent as soon as
                      // it is ready, so holding the photo only changes opacity.
                      // Created at the press instead, it loaded a frame or two after
                      // the HDR layer above was hidden, and the photo flashed black.
                      // The HDR Image stays mounted (hidden while this shows), so
                      // releasing needs no new decode either.
                      Image(this.gallerySdrPixelMap as image.PixelMap)
                        .width('100%')
                        .height('100%')
                        .objectFit(ImageFit.Contain)
                        .autoResize(true)
                        .draggable(false)
                        .syncLoad(true)
                        .dynamicRangeMode(DynamicRangeMode.STANDARD)
                        .opacity(this.galleryShowsSdrCompare(tile.item.id) ? 1 : 0)
                        .hitTestBehavior(HitTestMode.None);
                    }
                  }
                  .width(this.galleryImageFrameWidth(tile.item.id))
                  .height(this.galleryImageFrameHeight(tile.item.id))
                  .clip(true)
                  .scale({
                    x: tile.item.id === this.galleryCurrentItem?.id ? this.galleryZoomScale : 1,
                    y: tile.item.id === this.galleryCurrentItem?.id ? this.galleryZoomScale : 1
                  })
                  .translate({
                    x: tile.item.id === this.galleryCurrentItem?.id ? this.galleryPanOffsetX : 0,
                    y: (tile.item.id === this.galleryCurrentItem?.id ? this.galleryPanOffsetY : 0) +
                      this.galleryPhotoVerticalOffset()
                  })
                  .geometryTransition(tile.item.id === this.galleryCurrentItem?.id && this.galleryHeroTransitionActive
                    ? this.galleryTransitionId(tile.item.id) : '')
                  .transition(TransitionEffect.IDENTITY);
                }
                .width('100%')
                .height('100%')
                .clip(true)
                .gesture(
                  GestureGroup(GestureMode.Parallel,
                    PanGesture({ fingers: 1, distance: this.galleryZoomScale > 1.02 ? 3 : 50 })
                      .onActionStart((event: GestureEvent): void => {
                        this.galleryPanStart(event);
                      })
                      .onActionUpdate((event: GestureEvent): void => {
                        this.galleryPanUpdate(event);
                      })
                      .onActionEnd((event: GestureEvent): void => {
                        this.galleryPanEnd(event);
                      }),
                    PinchGesture({ fingers: 2, distance: 1 })
                      .onActionStart((event: GestureEvent): void => {
                        this.galleryPinchStart(event);
                      })
                      .onActionUpdate((event: GestureEvent): void => {
                        this.galleryPinchUpdate(event);
                      })
                      .onActionEnd((): void => {
                        this.galleryPinchEnd();
                      }),
                    // In one exclusive group with the taps, so a hold is never
                    // also a tap that toggles the chrome.
                    GestureGroup(GestureMode.Exclusive,
                      LongPressGesture({
                        fingers: 1,
                        repeat: false,
                        duration: GALLERY_SDR_HOLD_MS,
                        allowableMovement: 36
                      })
                        .onAction((): void => {
                          if (tile.item.id === this.galleryCurrentItem?.id) void this.beginGallerySdrCompare();
                        })
                        .onActionEnd((): void => {
                          this.endGallerySdrCompare();
                        })
                        .onActionCancel((): void => {
                          this.endGallerySdrCompare();
                        }),
                      TapGesture({ count: 2 })
                        .onAction((event: GestureEvent): void => {
                          this.toggleGalleryZoom(event);
                        }),
                      TapGesture({ count: 1 })
                        .onAction((): void => {
                          this.toggleGalleryChrome();
                        })
                    )
                  )
                );
            }, (tile: GalleryPhotoTile): string => tile.item.id);
          }
          .width('100%')
          .height('100%')
          .index(Math.max(0, this.galleryCurrentPhotoIndex()))
          .loop(true)
          .duration(260)
          .cachedCount(1)
          .indicator(false)
          .disableSwipe(this.galleryZoomScale > 1.02)
          .onChange((index: number): void => {
            this.onGallerySwiperChange(index);
          });
        } else {
          Column() {
            if (this.galleryImporting) {
              LoadingProgress().width(34).height(34);
            }
            Text(this.galleryImporting ? '正在读取所选照片…' : this.galleryStatus)
              .fontSize(14)
              .fontColor($r('sys.color.font_secondary'))
              .margin({ top: 12 });
          }
          .width('100%')
          .height('100%')
          .justifyContent(FlexAlign.Center)
          .alignItems(HorizontalAlign.Center)
          .backgroundColor($r('sys.color.background_tertiary'));
        }

      if (this.galleryDetailVisible && this.gallerySandboxPath.length > 0 && this.galleryPhotos.length > 1) {
        this.galleryThumbnailStrip();
      }
      if (this.galleryChromeVisible && this.galleryInfoPanelVisible) {
        this.galleryDetailInfoPanel();
      }
      }

      .width('100%')
      .height('100%')
      .backgroundColor(ColorMetrics.rgba(0, 0, 0, this.galleryHeroBackdropOpacity).color)
      .onAreaChange((_oldArea: Area, newArea: Area): void => {
        this.galleryViewportWidth = Number(newArea.width);
        this.galleryViewportHeight = Number(newArea.height);
      });
      if (this.galleryChromeVisible) {
        Column()
          .width('100%')
          .height(104)
          .backgroundEffect({ radius: 32, saturation: 1.12, brightness: 1.0 })
          .backgroundColor(this.galleryDetailScrimColor())
          .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP])
          .hitTestBehavior(HitTestMode.None)
          .position({ x: 0, y: 0 })
          .zIndex(19);
      }
      HdsNavigation() {
        Row() {}
          .width('100%')
          .height('100%')
          .hitTestBehavior(HitTestMode.None);
      }
      .width('100%')
      .height(104)
      .titleBar({
        padding: {
          start: LengthMetrics.vp(68),
          end: LengthMetrics.vp(128)
        },
        content: {
          title: {
            mainTitle: this.galleryPhotoHeaderModel,
            subTitle: ''
          },
          stackBuilder: (): void => this.galleryDetailTopActionBar()
        },
        style: {
          blurStrategy: BlurStrategy.DISABLE,
          systemMaterialEffect: {
            materialType: this.hdsSystemMaterialType(),
            materialLevel: this.hdsSystemMaterialLevel()
          },
          originalStyle: {
            backgroundStyle: { backgroundColor: '#00000000' },
            contentStyle: { titleStyle: { mainTitleColor: '#00000000' } }
          },
          scrollEffectStyle: {
            backgroundStyle: { backgroundColor: '#00000000' },
            contentStyle: { titleStyle: { mainTitleColor: '#00000000' } }
          }
        },
        avoidLayoutSafeArea: true,
        enableComponentSafeArea: true
      })
      .titleMode(HdsNavigationTitleMode.MINI)
      .hideTitleBar(!this.galleryChromeVisible, true)
      .hideBackButton(true)
      .hideToolBar(true)
      .ignoreLayoutSafeArea([LayoutSafeAreaType.SYSTEM], [LayoutSafeAreaEdge.TOP])
      .backgroundColor(Color.Transparent)
      .hitTestBehavior(HitTestMode.None)
      .position({ x: 0, y: 0 })
      .zIndex(20);
    }
    .width('100%')
    .height('100%')
    .ignoreLayoutSafeArea([LayoutSafeAreaType.SYSTEM], [LayoutSafeAreaEdge.TOP])
    .zIndex(10);

      if (this.galleryChromeVisible && this.galleryInfoPanelVisible) {
        HdsTabs() {
          TabContent() {
            this.galleryActionTabContent();
          }
          .tabBar(this.galleryConvertActionTab())

          TabContent() {
            this.galleryActionTabContent();
          }
          .tabBar(bleedIconStyle(() => {
            this.galleryQueueActionTab();
          }))

          TabContent() {
            this.galleryActionTabContent();
          }
          .tabBar(this.gallerySettingsActionTab())
        }
        .barOverlap(true)
        .barPosition(BarPosition.End)
        .vertical(false)
        .barMode(BarMode.Fixed)
        .barHeight(GALLERY_DETAIL_BAR_HEIGHT)
        .scrollable(false)
        .barFloatingStyle({
          barWidth: { smallWidth: 280, mediumWidth: 280, largeWidth: 280 },
          barBottomMargin: 28,
          adaptToHandedness: false,
          barOpacity: 1,
          gradientMask: { maskColor: Color.Transparent, maskHeight: 1 },
          systemMaterialEffect: {
            materialType: this.hdsTabBarMaterialType(),
            materialLevel: this.hdsTabBarMaterialLevel()
          }
        })
        .ignoreLayoutSafeArea([LayoutSafeAreaType.SYSTEM], [LayoutSafeAreaEdge.TOP])
        .width('100%')
        .height('100%')
        .backgroundColor(Color.Transparent)
        .hitTestBehavior(HitTestMode.Transparent)
        .zIndex(15);
      }
      this.gallerySdrCompareButton();
      this.galleryPhotoTitleOverlay();
    }
    .width('100%')
    .height('100%')
    .ignoreLayoutSafeArea([LayoutSafeAreaType.SYSTEM], [LayoutSafeAreaEdge.TOP])
    .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP])
    .translate({ x: 0, y: this.galleryDismissOffsetY })
    .opacity(Math.max(0.7, 1 - Math.abs(this.galleryDismissOffsetY) /
      Math.max(this.galleryViewportHeight, 1) * 0.3))
    .backgroundColor(ColorMetrics.rgba(0, 0, 0, this.galleryHeroBackdropOpacity).color)
    .zIndex(10)
    .transition(TransitionEffect.IDENTITY)
    .parallelGesture(
      PanGesture({ fingers: 1, distance: 10 })
        .onActionStart((event: GestureEvent): void => {
          this.galleryPagePanStart(event);
        })
        .onActionUpdate((event: GestureEvent): void => {
          this.galleryPagePanUpdate(event);
        })
        .onActionEnd((event: GestureEvent): void => {
          this.galleryPagePanEnd(event);
        }),
      GestureMask.Normal
    );
  }

  private async ensureDirectory(path: string): Promise<void> {
    try {
      await fileIo.mkdir(path, true);
      return;
    } catch (mkdirError) {
      try {
        const exists: boolean = await fileIo.access(path);
        if (exists) {
          return;
        }
      } catch (accessError) {
        // Fall through with the original mkdir error.
      }
      throw new Error(this.errorMessage(mkdirError));
    }
  }

  private nextGalleryOutputPaths(extension: string = '.heic'): Array<string> {
    const context = this.getUIContext().getHostContext();
    if (context === undefined) {
      throw new Error('应用上下文不可用');
    }
    this.outputSerial += 1;
    const stem: string = 'xdremux-gallery-' + String(Date.now()) + '-' + String(this.outputSerial);
    const outputDirectory: string = context.filesDir + '/outputs';
    const temporaryPath: string = outputDirectory + '/' + stem + extension + '.tmp';
    const finalPath: string = outputDirectory + '/' + stem + extension;
    if (this.queueSandbox !== undefined) {
      this.queueSandbox.pathPolicy.validate(temporaryPath);
      this.queueSandbox.pathPolicy.validate(finalPath);
    }
    return [temporaryPath, finalPath];
  }

  private nextOutputPaths(
    itemId: string, extension: string = '.heic', liveMode?: AppleLivePhotoMode
  ): Array<string> {
    const context = this.getUIContext().getHostContext();
    if (context === undefined) {
      throw new Error('应用上下文不可用');
    }
    this.outputSerial += 1;
    const stem: string = 'xdremux-' + itemId + '-' + String(Date.now()) + '-' + String(this.outputSerial);
    const outputDirectory: string = context.filesDir + '/outputs';
    const names: Array<string> = queueOutputNames(stem, extension, liveMode);
    const temporaryPath: string = outputDirectory + '/' + names[0];
    const finalPath: string = outputDirectory + '/' + names[1];
    if (this.queueSandbox === undefined) {
      throw new Error('沙盒尚未加载');
    }
    this.queueSandbox.pathPolicy.validate(temporaryPath);
    this.queueSandbox.pathPolicy.validate(finalPath);
    return [temporaryPath, finalPath];
  }

  private parentDirectory(path: string): string {
    const slash: number = path.lastIndexOf('/');
    return slash < 0 ? path : path.substring(0, slash);
  }

  private displayNameFromUri(uri: string, index: number): string {
    const path: string = uri.split('?')[0].split('#')[0];
    const name: string = path.substring(path.lastIndexOf('/') + 1);
    if (name.length === 0) return '照片 ' + String(index + 1);
    try {
      return decodeURIComponent(name);
    } catch (_error) {
      return name;
    }
  }

  private progressStageLabel(stage: number): string {
    if (stage === 1) {
      return '解析元数据';
    }
    if (stage === 2) {
      return '解码 JPEG';
    }
    if (stage === 3) {
      return '编码 HEVC';
    }
    if (stage === 4) {
      return '组装输出';
    }
    return '准备中';
  }

  private errorMessage(error: Object): string {
    try {
      if (error instanceof Error && error.message.length > 0) {
        return error.message;
      }
      const nativeError = error as NativeError;
      if (nativeError.message !== undefined && nativeError.message.length > 0) {
        return nativeError.message;
      }
      if (nativeError.code !== undefined) {
        return '错误码 ' + String(nativeError.code);
      }
      const serialized: string | undefined = JSON.stringify(error);
      if (serialized !== undefined && serialized !== '{}') {
        return serialized;
      }
      return String(error);
    } catch (formatError) {
      return '未知错误';
    }
  }

  private display(value: string | null | undefined): string {
    return value === null || value === undefined || value.length === 0 ? '—' : value;
  }

  private displayNumber(value: number | undefined): string {
    return value === undefined ? '—' : String(value);
  }

  private motionAudioLabel(value: boolean | undefined): string {
    if (value === undefined) {
      return '未知/未提供';
    }
    return value ? '有音频' : '无音频';
  }

  private motionStateColor(): string {
    if (this.motionInspection.state === 'error') {
      return '#B3261E';
    }
    if (this.motionInspection.state === 'motion') {
      return '#16845B';
    }
    return '#52606D';
  }

  private canInspectMotionPhoto(): boolean {
    const item: QueueItem | undefined = this.selectedItem();
    return item !== undefined && item.inputPath.length > 0;
  }

  @Builder
  private motionPhotoPanel(): void {
    Column() {
      Text('Apple 实况配对')
        .fontSize(16)
        .fontWeight(FontWeight.Medium)
        .fontColor($r('sys.color.font_primary'))
        .width('100%')
        .margin({ bottom: 6 });
      if (this.selectedItem()?.appleLiveMoviePath !== undefined &&
        (this.selectedItem()?.appleLiveMoviePath?.length ?? 0) > 0) {
        Text('已配对视频 · ' + outputPhotoName(this.selectedItemRequired().displayName,
          this.selectedItemRequired().appleLiveMoviePath?.toLowerCase().endsWith('.mp4') ? '.mp4' : '.mov'))
          .fontSize(12)
          .fontColor(this.successColor())
          .width('100%');
        if (this.selectedItem()?.appleLiveTimestampUs !== undefined) {
          Text('封面时间戳：' + String(this.selectedItem()?.appleLiveTimestampUs) + ' us (' +
            this.display(this.selectedItem()?.appleLiveTimestampSource) + ')')
            .fontSize(12)
            .fontColor($r('sys.color.font_secondary'))
            .width('100%')
            .margin({ top: 3 });
        }
        Row({ space: 8 }) {
          Button('更换配对视频')
            .layoutWeight(1)
            .height(40)
            .enabled(!this.pageBusy && !this.queueRunning && !this.cleanupRunning)
            .onClick((): void => {
              const sel: QueueItem | undefined = this.selectedItem();
              if (sel !== undefined) void this.pickAndAttachLiveMovieForItem(sel);
            });
          Button('清除配对')
            .layoutWeight(1)
            .height(40)
            .enabled(!this.pageBusy && !this.queueRunning && !this.cleanupRunning)
            .onClick((): void => {
              const sel: QueueItem | undefined = this.selectedItem();
              if (sel !== undefined) void this.clearAppleLivePairForItem(sel);
            });
        }
        .width('100%')
        .margin({ top: 8, bottom: 10 });
      } else {
        if ((this.selectedItem()?.appleLivePairError?.length ?? 0) > 0) {
          Text('上次配对失败：' + (this.selectedItem()?.appleLivePairError ?? ''))
            .fontSize(12)
            .fontColor($r('sys.color.ohos_id_color_alert'))
            .width('100%')
            .margin({ bottom: 6 });
        }
        Button('配对实况视频 (.mov / .mp4)')
          .width('100%')
          .height(42)
          .enabled(!this.pageBusy && !this.queueRunning && !this.cleanupRunning &&
            (this.selectedItem()?.inputPath.length ?? 0) > 0)
          .onClick((): void => {
            const sel: QueueItem | undefined = this.selectedItem();
            if (sel !== undefined) void this.pickAndAttachLiveMovieForItem(sel);
          });
        Text('可从文件或互传导入同名 HEIC 与 MOV，或选择 .pvt.zip。配对后可选择实况输出格式。')
          .fontSize(12)
          .fontColor($r('sys.color.font_secondary'))
          .width('100%')
          .margin({ top: 6, bottom: 10 });
      }

      if (this.selectedItem()?.details?.motionPhoto === true &&
        this.selectedItem()?.result?.modeKey === 'apple') {
        Button('导出 Live Photo')
          .width('100%')
          .height(44)
          .enabled(!this.pageBusy && !this.queueRunning && !this.livePhotoPairExporting)
          .onClick((): void => { void this.prepareAndExportLivePhoto('pair'); });
        Text('自动生成并校验 HEIC + MOV 配对文件；配对失败时保留已转换的照片。')
          .fontSize(12)
          .fontColor($r('sys.color.font_secondary'))
          .width('100%')
          .margin({ top: 6 });
        Row({ space: 8 }) {
          Button(this.livePhotoBundleBusy ? '正在处理 .pvt…' : '导出 .pvt 包')
            .layoutWeight(1)
            .height(44)
            .enabled(!this.pageBusy && !this.queueRunning && !this.livePhotoPairExporting && !this.livePhotoBundleBusy)
            .onClick((): void => { void this.prepareAndExportLivePhoto('pvt-save'); });
          Button('分享 .pvt 包')
            .layoutWeight(1)
            .height(44)
            .enabled(!this.pageBusy && !this.queueRunning && !this.livePhotoPairExporting && !this.livePhotoBundleBusy)
            .onClick((): void => { void this.prepareAndExportLivePhoto('pvt-share'); });
        }
        .width('100%')
        .margin({ top: 8 });
        Text(this.livePhotoBundleStatus.length > 0 ? this.livePhotoBundleStatus
          : '.pvt 包：HEIC + MOV + metadata.plist 打成一个 <名称>.pvt.zip；Mac 解压后「照片」可直接导入为一张 Live Photo。')
          .fontSize(12)
          .fontColor(this.livePhotoBundleStatus.includes('失败') ? '#B3261E' : $r('sys.color.font_secondary'))
          .width('100%')
          .margin({ top: 4, bottom: 8 });
      }
      Text('Motion Photo（按需识别）')
        .fontSize(16)
        .fontWeight(FontWeight.Medium)
        .fontColor($r('sys.color.font_primary'))
        .width('100%')
        .margin({ top: 14, bottom: 6 });
      Text('识别和拆分只使用当前项目的沙盒输入；结果绑定当前项目并保留在本次运行，重启后可重新识别和拆分。')
        .fontSize(12)
        .fontColor($r('sys.color.font_secondary'))
        .width('100%');
      Text('原片 · ' + this.selectedItemRequired().displayName)
        .fontSize(12)
        .fontColor($r('sys.color.font_secondary'))
        .width('100%')
        .margin({ top: 4 });
      Text(motionPhotoStateLabel(this.motionInspection.state) + '：' + this.motionInspection.message)
        .fontSize(14)
        .fontColor(this.motionStateColor())
        .width('100%')
        .margin({ top: 6 });
      if (this.motionInspection.state === 'motion' && this.motionInspection.report !== undefined) {
        Text('来源：' + this.motionInspection.report.sourceKind + ' · 双流：' +
          (this.motionInspection.report.isDualStream ? '是' : '否') + ' · 条目：' +
          String(this.motionInspection.report.items.length))
          .fontSize(13)
          .fontColor($r('sys.color.font_primary'))
          .width('100%')
          .margin({ top: 6 });
        Text('静态范围：' + String(this.motionInspection.report.stillStart) + '–' +
          String(this.motionInspection.report.stillEnd) + ' · 视频范围：' +
          String(this.motionInspection.report.videoStart) + '–' +
          String(this.motionInspection.report.videoEnd))
          .fontSize(13)
          .fontColor($r('sys.color.font_primary'))
          .width('100%');
        if (this.motionInspection.report.primaryBytes !== undefined ||
          this.motionInspection.report.secondaryBytes !== undefined) {
          Text('视频字节：主 ' + this.displayNumber(this.motionInspection.report.primaryBytes) +
            ' · 副 ' + this.displayNumber(this.motionInspection.report.secondaryBytes))
            .fontSize(13)
            .fontColor($r('sys.color.font_primary'))
            .width('100%');
        }
        Text('视频：' + this.displayNumber(this.motionInspection.report.videoWidth) + ' × ' +
          this.displayNumber(this.motionInspection.report.videoHeight) + ' · 时长(ms)：' +
          this.displayNumber(this.motionInspection.report.durationMs) + ' · FPS：' +
          this.displayNumber(this.motionInspection.report.fps))
          .fontSize(13)
          .fontColor($r('sys.color.font_primary'))
          .width('100%');
        Text('编码：' + this.display(this.motionInspection.report.videoCodec) + ' · ' +
          '音频：' + this.motionAudioLabel(this.motionInspection.report.hasAudio) +
          (this.motionInspection.report.audioCodec !== undefined
            ? ' · ' + this.motionInspection.report.audioCodec : ''))
          .fontSize(13)
          .fontColor($r('sys.color.font_primary'))
          .width('100%');
        if (this.motionInspection.report.secondaryWidth !== undefined ||
          this.motionInspection.report.secondaryHeight !== undefined ||
          this.motionInspection.report.secondaryFps !== undefined) {
          Text('副视频：' + this.displayNumber(this.motionInspection.report.secondaryWidth) + ' × ' +
            this.displayNumber(this.motionInspection.report.secondaryHeight) + ' · FPS：' +
            this.displayNumber(this.motionInspection.report.secondaryFps))
            .fontSize(13)
            .fontColor($r('sys.color.font_primary'))
            .width('100%');
        }
        Button(this.motionSplitButtonLabel())
          .fontSize(14)
          .width('100%')
          .height(44)
          .margin({ top: 8 })
          .enabled(!this.motionSplitting && !this.motionInspecting && !this.pageBusy &&
            !this.queueRunning && !this.batchExportRunning && !this.cleanupRunning &&
            !this.settingsSaving && this.queueLoaded && this.queueReady &&
            !this.queueLoading && !this.queueRecoveryRequired && !this.queuePersistenceFailed())
          .onClick(() => {
            this.splitSelectedMotionPhoto();
          });
        if (this.motionSplitResult !== undefined) {
          Text('已拆分资源：')
            .fontSize(13)
            .fontColor($r('sys.color.font_primary'))
            .width('100%')
            .margin({ top: 8 });
          if (this.motionSplitAsset('still') !== undefined) {
            Row() {
              Text(this.motionSplitAssetDescription('still'))
                .fontSize(12)
                .fontColor($r('sys.color.font_primary'))
                .layoutWeight(1);
              Button('导出')
                .fontSize(12)
                .onClick(() => {
                  this.exportMotionSplitAsset('still');
                });
            }
            .width('100%')
            .margin({ top: 4 });
          }
          if (this.motionSplitAsset('video') !== undefined) {
            Row() {
              Text(this.motionSplitAssetDescription('video'))
                .fontSize(12)
                .fontColor($r('sys.color.font_primary'))
                .layoutWeight(1);
              Button('导出')
                .fontSize(12)
                .onClick(() => {
                  this.exportMotionSplitAsset('video');
                });
            }
            .width('100%')
            .margin({ top: 4 });
          }
          if (this.motionSplitAsset('primary') !== undefined) {
            Row() {
              Text(this.motionSplitAssetDescription('primary'))
                .fontSize(12)
                .fontColor($r('sys.color.font_primary'))
                .layoutWeight(1);
              Button('导出')
                .fontSize(12)
                .onClick(() => {
                  this.exportMotionSplitAsset('primary');
                });
            }
            .width('100%')
            .margin({ top: 4 });
          }
          if (this.motionSplitResult.cleanupWarning.length > 0) {
            Text('临时输入清理提示：' + this.motionSplitResult.cleanupWarning)
              .fontSize(12)
              .fontColor($r('sys.color.ohos_id_color_alert'))
              .width('100%')
              .margin({ top: 4 });
          }
        }
        Text('Live Photo 配对')
          .fontSize(15)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('sys.color.font_primary'))
          .width('100%')
          .margin({ top: 12, bottom: 4 });
        Text(this.canMakeLivePhotoPair()
          ? '来源已绑定：当前 Motion Photo 原图 + 同一原图对应的 Apple HEIC 转换结果。'
          : '请先将当前 Motion Photo 原图转换为 Apple HEIC；旧转换记录缺少来源绑定时需重新转换。')
          .fontSize(12)
          .fontColor($r('sys.color.font_secondary'))
          .width('100%');
        Button(this.livePhotoPairButtonLabel())
          .fontSize(14)
          .width('100%')
          .height(44)
          .margin({ top: 8 })
          .enabled(this.canMakeLivePhotoPair() && !this.livePhotoPairing && !this.livePhotoPairExporting &&
            !this.motionSplitting && !this.motionInspecting && !this.pageBusy && !this.queueRunning &&
            !this.batchExportRunning && !this.cleanupRunning && !this.settingsSaving && this.queueReady &&
            !this.queueRecoveryRequired && !this.queuePersistenceFailed())
          .onClick(() => {
            this.makeSelectedLivePhotoPair();
          });
        if (this.livePhotoPairResult !== undefined) {
          Text('配对文件：' + this.livePhotoPairResult.stillPath.substring(
            this.livePhotoPairResult.stillPath.lastIndexOf('/') + 1) + ' (' +
            String(this.livePhotoPairResult.stillSize) + ' 字节) + ' +
            this.livePhotoPairResult.movPath.substring(this.livePhotoPairResult.movPath.lastIndexOf('/') + 1) +
            ' (' + String(this.livePhotoPairResult.movSize) + ' 字节)')
            .fontSize(12)
            .fontColor($r('sys.color.font_primary'))
            .width('100%')
            .margin({ top: 6 });
          Text('标识：' + this.livePhotoPairResult.contentIdentifier +
            ' · Rust 已确认 HEIC/MOV 标识匹配；尚未验证系统图库导入或 Apple Photos 播放。')
            .fontSize(12)
            .fontColor($r('sys.color.font_secondary'))
            .width('100%')
            .margin({ top: 4 });
          if (this.livePhotoPairResult.cleanupWarning.length > 0) {
            Text('临时输入清理提示：' + this.livePhotoPairResult.cleanupWarning + '；文件仍归当前队列项目管理。')
              .fontSize(12)
              .fontColor($r('sys.color.ohos_id_color_alert'))
              .width('100%')
              .margin({ top: 4 });
          }
          Button(this.livePhotoPairExporting ? '正在导出 HEIC + MOV…' : '成对导出 HEIC + MOV')
            .fontSize(14)
            .width('100%')
            .height(44)
            .margin({ top: 8 })
            .enabled(!this.livePhotoPairExporting && !this.livePhotoPairing && !this.motionSplitting &&
              !this.motionInspecting && !this.pageBusy && !this.queueRunning && !this.batchExportRunning &&
              !this.cleanupRunning && !this.settingsSaving && !this.queuePersistenceFailed())
            .onClick(() => {
              this.exportSelectedLivePhotoPair();
            });
          if (this.livePhotoPairExportEntries.length > 0) {
            Text(this.livePhotoExportSummaryText())
              .fontSize(13)
              .fontColor($r('sys.color.font_primary'))
              .width('100%')
              .margin({ top: 6 });
            ForEach(this.livePhotoPairExportEntries, (entry: LivePhotoExportEntry) => {
              Text(this.livePhotoExportStatusLabel(entry))
                .fontSize(12)
                .fontColor(entry.status === 'failed' ? '#B3261E' :
                  (entry.status === 'succeeded' ? '#16845B' : '#52606D'))
                .width('100%')
                .margin({ top: 3 });
            }, (entry: LivePhotoExportEntry) => entry.kind);
          }
        }
      }
      Button(this.motionInspectButtonLabel())
        .fontSize(14)
        .width('100%')
        .height(44)
        .margin({ top: 8 })
        .enabled(this.canInspectMotionPhoto() && !this.motionInspecting && !this.pageBusy &&
          !this.queueRunning && !this.batchExportRunning && !this.cleanupRunning &&
          !this.settingsSaving && this.queueLoaded && this.queueReady &&
          !this.queueLoading && !this.queueRecoveryRequired && !this.queuePersistenceFailed())
        .onClick(() => {
          this.inspectSelectedMotionPhoto();
        });
    }
    .alignItems(HorizontalAlign.Start)
    .width('100%')
    .padding(12)
    .backgroundColor($r('sys.color.background_secondary'))
    .borderRadius(10)
    .margin({ top: 10 });
  }

  private canEditQueue(): boolean {
    const controller: QueueController | undefined = this.queueController;
    return this.queueLoaded && this.queueReady && !this.queueLoading && !this.queueRecoveryRequired &&
      this.settingsLoaded && !this.pageBusy && !this.queueRunning && !this.cleanupRunning &&
      !this.queueWriting && !this.queuePersistenceFailed() && controller !== undefined &&
      !this.queueItems.some((item: QueueItem): boolean => item.externalBusy);
  }

  private successColor(): string {
    return this.isSystemDarkMode() ? '#78D9AD' : '#147054';
  }

  private fontScale(): number {
    return Math.max(1, (this.getUIContext().getHostContext() as common.UIAbilityContext)?.config.fontSizeScale ?? 1);
  }

  private splitLayout(): boolean {
    return this.workspaceWidth - this.leftInset - this.rightInset >= 664 * this.fontScale();
  }

  private listWidth(): number {
    const available: number = this.workspaceWidth - this.leftInset - this.rightInset;
    if (!this.splitLayout() || this.queueItems.length === 0) return available;
    return Math.max(288, Math.min(402, available * 0.41));
  }

  private defaultTitle(): string {
    const target: SettingsOutputTarget = outputTargetOf(this.committedSettingsView);
    if (this.listWidth() / this.fontScale() >= 345) return '默认 · ' + targetTitle(target);
    const title: string = target === 'appleHeic' ? 'Apple HEIC' : target === 'hdrJpeg' ? 'HDR JPEG' : 'OPPO HEIC';
    return this.listWidth() / this.fontScale() < 275 ? title : '默认 · ' + title;
  }

  private compactDetail(): boolean {
    return this.mainTab === MainTab.Convert && !this.splitLayout() && this.photoOpen && this.selectedItem() !== undefined;
  }

  private openPhoto(id: string): void {
    this.selectQueueItem(id);
    this.photoOpen = true;
    this.refreshVideoDetails();
  }

  private leavePhoto(): void {
    this.photoOpen = false;
    this.previewOriginal = false;
    if (!matchesFilter(this.selectedItemRequired(), this.queueFilter)) this.queueFilter = 'all';
    this.revealSelection();
  }

  private revealSelection(): void {
    this.getUIContext().postFrameCallback(new AfterFrames(this.getUIContext(), 2, (): void => {
      const index: number = this.visibleQueue.findIndex((item: QueueItem): boolean => item.id === this.selectedItemId);
      if (index >= 0 && !this.compactDetail() && this.mainTab === MainTab.Convert) {
        this.queueScrollController.scrollToIndex(index, false, ScrollAlign.AUTO);
      }
    }));
  }

  private chooseVisiblePhoto(): void {
    const items: Array<QueueItem> = this.visibleQueue;
    if (!items.some((item: QueueItem): boolean => item.id === this.selectedItemId)) {
      this.selectQueueItem(items[0]?.id ?? '');
      this.photoOpen = false;
    }
    this.refreshVideoDetails();
  }

  private setFilter(filter: PhotoFilter): void {
    this.queueFilter = filter;
    this.chooseVisiblePhoto();
    this.revealSelection();
  }

  private openViewer(): void {
    if (!previewPath(this.selectedItemRequired(), this.previewOriginal)) return;
    this.viewerItems = this.visibleQueue;
    if (!this.viewerItems.some((item: QueueItem): boolean => item.id === this.selectedItemId)) {
      this.viewerItems = [this.selectedItemRequired()];
    }
    this.viewerOpen = true;
    this.ensureGalleryStatusBarVisible();
  }

  private closeViewer(): void {
    this.viewerOpen = false;
    this.ensureGalleryStatusBarVisible();
    this.viewerItems = [];
    this.detailScroll.scrollEdge(Edge.Top);
    if (this.splitLayout()) this.revealSelection();
  }

  private refreshVideoDetails(): void {
    const path: string = this.selectedItem()?.appleLiveMoviePath ?? '';
    if (path === this.inspectedMovie) return;
    this.inspectedMovie = path;
    this.videoDuration = 0;
    this.videoAudio = undefined;
    if (path) void this.inspectVideo(path);
  }

  private async inspectVideo(path: string): Promise<void> {
    let extractor: media.AVMetadataExtractor | undefined = undefined;
    let fd: number = -1;
    try {
      fd = (await fileIo.open(path, fileIo.OpenMode.READ_ONLY)).fd;
      extractor = await media.createAVMetadataExtractor();
      extractor.fdSrc = { fd: fd };
      const details: media.AVMetadata = await extractor.fetchMetadata();
      if (this.inspectedMovie !== path) return;
      this.videoDuration = Number(details.duration ?? 0);
      if (details.hasAudio) this.videoAudio = ['yes', 'true', '1'].includes(details.hasAudio.toLowerCase());
    } catch (error) {
      console.warn('无法读取实况时长 ' + this.errorMessage(error));
    } finally {
      if (extractor) {
        try { await extractor.release(); } catch (_error) {}
      }
      if (fd >= 0) await fileIo.close(fd);
    }
  }

  private photoCaption(item: QueueItem): string {
    if (this.productPreview()) return previewEmbedded(item) ? '照片和视频已合为一个文件' : resultTitle(item);
    if (hasLivePair(item)) {
      const ext: string = item.displayName.substring(item.displayName.lastIndexOf('.') + 1).toUpperCase();
      return ext + (item.appleLiveMoviePath?.toLowerCase().endsWith('.mp4') ? ' + MP4' : ' + MOV') +
        (this.videoDuration > 0 ? ' · ' + (this.videoDuration / 1000).toFixed(2) + ' 秒' : '') +
        (this.videoAudio === undefined ? '' : this.videoAudio ? ' · 含音轨' : ' · 无音轨');
    }
    const width: number = item.details?.width ?? 0;
    const height: number = item.details?.height ?? 0;
    return photoSource(item) + (width > 0 && height > 0 ? ' · ' + String(width) + ' × ' + String(height) : '') +
      (item.details?.model ? ' · ' + item.details.model : '');
  }

  private outputFor(item: QueueItem): PhotoOutput {
    return photoOutput(item, itemSettings(item, this.committedSettingsView), item.appleLivePhotoMode);
  }

  private runLabel(): string {
    const index: number = Math.max(1, this.runIds.indexOf(this.activeItemId) + 1);
    return this.stopRequested ? '正在停止…' : '正在转换 ' + String(index) + ' / ' + String(this.runIds.length);
  }

  private filterTitle(filter: PhotoFilter): string {
    if (filter === 'pending') return '待转换';
    if (filter === 'succeeded') return '已生成';
    if (filter === 'failed') return '需处理';
    return '全部';
  }

  private filterMenu(): Array<MenuElement> {
    const values: Array<PhotoFilter> = ['all', 'pending', 'succeeded', 'failed'];
    return values.map((value: PhotoFilter): MenuElement => {
      const count: number = this.queueItems.filter((item: QueueItem): boolean => matchesFilter(item, value)).length;
      return {
        value: this.filterTitle(value) + ' · ' + String(count),
        action: (): void => this.setFilter(value)
      };
    });
  }

  private openMovingSheet(jobs: Array<MovingPhotoJob>): void {
    if (jobs.length === 0) return;
    this.movingJobs = jobs;
    this.openPanel('moving');
  }

  private queueMovingPhotos(items: Array<QueueItem>, original: boolean): void {
    if (!this.canEditQueue()) return;
    const jobs: Array<MovingPhotoJob> = items.map((item: QueueItem): MovingPhotoJob => {
      const name: string = original ? item.displayName : resultName(item);
      const path: string = original ? item.inputPath : item.result?.outputPath ?? '';
      const movie: string = original ? item.appleLiveMoviePath ?? '' : '';
      return {
        id: item.id, name: name, origin: original ? '原片' : '成品',
        files: async (_directory: string): Promise<MovingFiles> => {
          if (movie) return { kind: 'apple', path: path, video: movie };
          if (isLivePhotoZipName(name)) return { kind: 'bundle', path: path };
          return { kind: 'embedded', path: path };
        },
        onSaved: (): void => this.getController().markMovingPhotoSaved(item.id, original)
      };
    });
    this.openMovingSheet(jobs);
  }

  private addMovingChoices(menu: Array<MenuElement>, original: boolean): void {
    const items: Array<QueueItem> = unsavedMovingPhotos(this.visibleQueue, original);
    if (items.length === 0) return;
    menu.push({
      value: (original ? '原片' : '成品') + '存为动态照片 · ' + String(items.length) + ' 张',
      action: (): void => this.queueMovingPhotos(items, original)
    });
  }

  private moreMenu(): Array<MenuElement> {
    const options: Array<MenuElement> = [];
    if (this.mainTab === MainTab.Convert && this.canEditQueue()) {
      this.addMovingChoices(options, true);
      this.addMovingChoices(options, false);
    }
    options.push(
      { value: '设置', action: (): void => this.openPanel('settings') },
      { value: '任务与存储', action: (): void => {
        this.openPanel('storage');
        void this.refreshCacheUsage();
      } },
      { value: '使用帮助与关于', action: (): void => this.openPanel('about') }
    );
    return options;
  }

  private importMenu(): Array<MenuElement> {
    return [
      { value: '从系统图库选择', action: (): void => { void this.chooseAndImport(true); } },
      { value: '从文件选择 · 照片、视频或 .pvt.zip', action: (): void => { void this.chooseAndImport(false); } },
      { value: '从应用图库加入', action: (): void => { this.mainTab = MainTab.Gallery; } }
    ];
  }

  private sendOriginal(item: QueueItem): void {
    const files: Array<TransferSendSource> = [{ source: item.inputPath, name: item.displayName }];
    if (item.appleLiveMoviePath) {
      const suffix: string = item.appleLiveMoviePath.toLowerCase().endsWith('.mp4') ? '.mp4' : '.mov';
      files.push({ source: item.appleLiveMoviePath, name: outputPhotoName(item.displayName, suffix) });
    }
    this.openTransfer(files, hasLivePair(item) ? '原片 · 照片 + 视频' : '原片 · ' + item.displayName);
  }

  private detailMenu(): Array<MenuElement> {
    const item: QueueItem = this.selectedItemRequired();
    const menu: Array<MenuElement> = [
      { value: '照片与文件信息', action: (): void => this.openPanel('info') }
    ];
    if (item.inputPath) {
      if (this.canEditQueue() && hasMovingSource(item, true)) {
        menu.push({ value: '原片存为系统动态照片', action: (): void => this.queueMovingPhotos([item], true) });
      }
      if (this.canEditQueue() && hasMovingSource(item, false)) {
        menu.push({ value: '成品存为系统动态照片', action: (): void => this.queueMovingPhotos([item], false) });
      }
      menu.push({
        value: hasLivePair(item) ? '发送原片 · 照片 + 视频' : '发送原片',
        action: (): void => this.sendOriginal(item)
      });
      if (item.result) {
        menu.push({ value: item.status === 'succeeded' ? '发送成品' : '发送上次成品',
          action: (): void => this.openTransferForSelected() });
      }
      menu.push({ value: '实况配对与拆分工具', action: (): void => this.openPanel('motion') });
    }
    if (this.canEditQueue()) {
      menu.push({ value: '从转换列表移除', action: (): void => this.confirmRemove(item) });
    }
    return menu;
  }

  @Builder
  private moreDots() {
    Row({ space: 3 }) {
      ForEach([0, 1, 2], (_dot: number) => {
        Circle().width(3).height(3).fill($r('sys.color.font_primary'));
      });
    }
  }

  @Builder
  private navTab(index: MainTab, title: string) {
    Column({ space: 5 }) {
      Text(index === MainTab.Transfer ? this.transferTabLabel() : title).fontSize(this.mainTab === index ? 18 : 16)
        .fontWeight(this.mainTab === index ? FontWeight.Bold : FontWeight.Medium)
        .fontColor(this.mainTab === index ? $r('sys.color.font_primary') : $r('sys.color.font_secondary'));
      Row().width(22).height(3).borderRadius(2).backgroundColor($r('sys.color.font_emphasize'))
        .opacity(this.mainTab === index ? 1 : 0);
    }
    .justifyContent(FlexAlign.Center).constraintSize({ minHeight: 46 }).padding({ left: 6, right: 6, top: 6 })
    .accessibilityGroup(true).accessibilitySelected(this.mainTab === index)
    .onClick((): void => this.mainPager.changeIndex(index, true));
  }

  @Builder
  private navTabs() {
    Row({ space: this.workspaceWidth < 355 ? 10 : 16 }) {
      this.navTab(MainTab.Convert, '转换');
      this.navTab(MainTab.Gallery, '应用图库');
      this.navTab(MainTab.Transfer, '互传');
    }
  }

  @Builder
  private header() {
    Column() {
      Row() {
        Text('XDRemux').fontSize(24).fontWeight(FontWeight.Bold).fontColor($r('sys.color.font_primary'))
          .letterSpacing(-0.6).layoutWeight(1).maxLines(1);
        if (this.splitLayout()) {
          this.navTabs();
          Blank().layoutWeight(1);
        }
        Button({ type: ButtonType.Circle }) {
          this.moreDots();
        }.width(40).height(40).backgroundColor($r('sys.color.ohos_id_color_list_card_bg'))
        .accessibilityText('更多').bindMenu(this.moreMenu());
      }.width('100%').constraintSize({ minHeight: 50 }).padding({ left: 6, right: 4 });
      if (!this.splitLayout()) {
        this.navTabs();
      }
    }
    .width('100%').alignItems(HorizontalAlign.Start).padding({ left: 14, right: 14, top: 4 })
    .gesture(PanGesture({ direction: PanDirection.Horizontal, distance: 10 })
      .onActionStart((): void => {
        this.headerDragX = 0;
        this.mainPager.startFakeDrag();
      })
      .onActionUpdate((event: GestureEvent): void => {
        this.mainPager.fakeDragBy(event.offsetX - this.headerDragX);
        this.headerDragX = event.offsetX;
      })
      .onActionEnd((): void => { this.mainPager.stopFakeDrag(); })
      .onActionCancel((): void => { this.mainPager.stopFakeDrag(); })
    );
  }

  @Builder
  private sectionTitle() {
    Row({ space: 6 }) {
      Row({ space: 3 }) {
        Text((this.queueFilter === 'all' ? '' : this.filterTitle(this.queueFilter) + ' ') +
          String(this.visibleQueue.length) + ' 张' + (this.queueFilter === 'all' ? '照片' : ''))
          .fontSize(14).fontColor($r('sys.color.font_secondary')).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis });
        if (this.queueItems.length > 0) {
          SymbolGlyph($r('sys.symbol.chevron_down')).fontSize(10).fontColor([$r('sys.color.font_secondary')]);
        }
      }.height(42).bindMenu(this.filterMenu()).enabled(this.queueItems.length > 0)
        .accessibilityText('筛选照片').accessibilityGroup(true);
      Blank();
      Button() {
        Row({ space: 5 }) {
          SymbolGlyph($r('sys.symbol.gearshape')).fontSize(15).fontColor([$r('sys.color.font_emphasize')]);
          Text(this.defaultTitle())
            .fontSize(13).fontWeight(FontWeight.Medium).fontColor($r('sys.color.font_primary'))
            .maxLines(1).minFontSize(10).maxFontSize(13).flexShrink(1);
        }.padding({ left: 10, right: 10 });
      }
      .height(36).backgroundColor($r('sys.color.ohos_id_color_list_card_bg')).constraintSize({ maxWidth: '68%' })
      .accessibilityText('默认输出 · ' + targetTitle(outputTargetOf(this.committedSettingsView)))
      .enabled(this.settingsLoaded && !this.settingsSaving && !this.queueRunning)
      .onClick((): void => this.showOptions());
    }.width('100%').padding({ left: 6, right: 2, top: 6, bottom: 8 });
  }

  @Builder
  private notice(params: QueueNotice) {
    Row({ space: 8 }) {
      Text(params.text).fontSize(13).fontColor($r('sys.color.font_primary')).layoutWeight(1);
      Button(params.action).height(38).fontSize(14).buttonStyle(ButtonStyleMode.TEXTUAL).onClick(params.callback);
    }.width('100%').backgroundColor($r('sys.color.ohos_id_color_list_card_bg')).borderRadius(15)
    .padding({ left: 12, right: 4, top: 4, bottom: 4 }).margin({ bottom: 8 });
  }

  @Builder
  private recovery() {
    if (this.queueRecoveryRequired) {
      this.notice({
        text: this.queueWarning || '记录损坏，需先备份并恢复队列',
        action: '备份并恢复',
        callback: (): void => { void this.recoverQueueRecord(); }
      });
    } else if (this.queuePersistenceFailed()) {
      this.notice({
        text: this.batchExportEntries.some((entry: BatchExportEntry): boolean => entry.status === 'journal-failed') ?
          '文件已写入，导出记录尚未保存。重试只保存记录。' : this.queueError || '队列记录保存失败，请先重试保存',
        action: '重试保存',
        callback: (): void => { void this.retryQueuePersistence(); }
      });
    } else if (this.queueError && !this.queueReady) {
      this.notice({
        text: this.queueError,
        action: '重试',
        callback: (): void => { void this.restoreQueueSession(); }
      });
    } else if (!this.settingsLoaded && this.settingsError) {
      this.notice({
        text: this.settingsError,
        action: '重试',
        callback: (): void => { void this.loadSettings(); }
      });
    } else if (this.importReport) {
      this.notice({
        text: this.importReport,
        action: '知道了',
        callback: (): void => { this.importReport = ''; }
      });
    } else if (this.exportReport) {
      this.notice({
        text: this.exportReport,
        action: '查看',
        callback: (): void => {
          this.exportReport = '';
          this.openPanel('storage');
        }
      });
    } else if (this.queueWarning) {
      this.notice({
        text: this.queueWarning,
        action: '知道了',
        callback: (): void => { this.queueWarning = ''; }
      });
    }
  }


  @Builder
  private photoRow(item: QueueItem, index: number) {
    Column() {
      Row({ space: 11 }) {
        Stack({ alignContent: Alignment.BottomStart }) {
          if (item.inputPath) {
            Image(fileUri.getUriFromPath(item.inputPath)).width('100%').height('100%')
              .autoResize(true).orientation(ImageRotateOrientation.AUTO)
              .dynamicRangeMode(DynamicRangeMode.STANDARD).objectFit(ImageFit.Cover);
          } else if (item.externalBusy) {
            LoadingProgress().width(22).height(22).align(Alignment.Center);
          } else {
            SymbolGlyph($r('sys.symbol.picture')).fontSize(22).align(Alignment.Center);
          }
          if (hasLivePair(item) || item.details?.motionPhoto) {
            SymbolGlyph($r('sys.symbol.livephoto')).fontSize(13).fontColor([Color.White])
              .padding(3).backgroundColor('#8A000000').borderRadius(12).margin(4);
          }
        }.width(this.splitLayout() ? 56 : 64).height(this.splitLayout() ? 56 : 64)
          .backgroundColor($r('sys.color.background_tertiary')).borderRadius(13).clip(true);
        Column({ space: 4 }) {
          Text(item.displayName).fontSize(15).fontWeight(FontWeight.Medium).maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis }).ellipsisMode(EllipsisMode.CENTER)
            .fontColor($r('sys.color.font_primary'));
          Text() {
            Span(itemStatus(item)).fontColor(matchesFilter(item, 'failed') ? $r('sys.color.ohos_id_color_alert') :
              item.status === 'succeeded' ? this.successColor() :
              item.status === 'running' ? $r('sys.color.font_emphasize') : $r('sys.color.font_secondary'));
            Span(' · ' + photoSource(item)).fontColor($r('sys.color.font_secondary'));
          }.fontSize(12).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis });
          Text(item.status === 'succeeded' && item.result ? '✓  ' + resultTitle(item) :
            item.status === 'running' ? this.progressStageLabel(this.activeStage) :
            needsSource(item) ? '重新选择来源' : item.appleLivePairError ? '选择视频或仅用静帧' :
            '→  ' + this.outputFor(item).label)
            .fontSize(13).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
            .fontColor($r('sys.color.font_primary'));
        }.alignItems(HorizontalAlign.Start).layoutWeight(1);
        if (this.splitLayout() && item.id === this.selectedItemId) {
          SymbolGlyph($r('sys.symbol.checkmark')).fontSize(16).fontColor([$r('sys.color.font_emphasize')]);
        } else {
          SymbolGlyph($r('sys.symbol.chevron_right')).fontSize(12).fontColor([$r('sys.color.font_secondary')]);
        }
      }.padding({ left: 12, right: 12, top: 13, bottom: 13 }).width('100%');
      if (index < this.visibleQueue.length - 1) {
        Divider().margin({ left: this.splitLayout() ? 79 : 87, right: 12 }).color($r('sys.color.ohos_id_color_list_separator'));
      }
    }
    .width('100%').backgroundColor(this.splitLayout() && item.id === this.selectedItemId ?
      this.systemAccentColorWithAlpha(0.11) : Color.Transparent)
    .accessibilityGroup(true).onClick((): void => this.openPhoto(item.id));
  }

  @Builder
  private emptyQueue() {
    Column({ space: 12 }) {
      if (this.queueLoading || this.settingsLoading) {
        LoadingProgress().width(38).height(38);
        Text('正在打开照片…').fontSize(15).fontColor($r('sys.color.font_secondary'));
      } else if (this.queueItems.length > 0) {
        Text(this.queueFilter === 'failed' ? '没有需要处理的照片' :
          '没有' + this.filterTitle(this.queueFilter) + '的照片').fontSize(18).fontWeight(FontWeight.Medium);
      } else {
        SymbolGlyph($r('sys.symbol.picture')).fontSize(44).fontColor([$r('sys.color.font_emphasize')])
          .padding(20).backgroundColor(this.systemAccentColorWithAlpha(0.09)).borderRadius(26);
        Text('选择要转换的照片').fontSize(21).fontWeight(FontWeight.Bold)
          .fontColor($r('sys.color.font_primary'));
        Text('从文件添加实况时，请同时选择同名照片和视频，或选择 .pvt.zip 压缩包。')
          .textAlign(TextAlign.Center).fontSize(14).lineHeight(22).fontColor($r('sys.color.font_secondary'))
          .constraintSize({ maxWidth: 300 });
      }
    }.justifyContent(FlexAlign.Center).alignItems(HorizontalAlign.Center)
      .width('100%').layoutWeight(1).padding({ left: 16, right: 16 });
  }

  @Builder
  private addButton() {
    Button({ type: ButtonType.Circle }) {
      SymbolGlyph($r('sys.symbol.plus')).fontSize(19).fontColor([$r('sys.color.font_emphasize')]);
    }.width(48).height(48).backgroundColor($r('sys.color.ohos_id_color_list_card_bg'))
      .accessibilityText('添加照片').enabled(this.canEditQueue()).bindMenu(this.importMenu());
  }

  @Builder
  private batchButton(params: QueueAction) {
    Button(params.title).fontSize(16).fontWeight(FontWeight.Medium).labelStyle({ minFontSize: 12, maxFontSize: 16, maxLines: 1 })
      .height(48).layoutWeight(1).padding({ left: 6, right: 6 }).enabled(this.canEditQueue())
      .backgroundColor(params.primary ? $r('sys.color.ohos_id_color_activated') : $r('sys.color.ohos_id_color_list_card_bg'))
      .fontColor(params.primary ? Color.White : $r('sys.color.font_emphasize')).onClick(params.action);
  }

  @Builder
  private progressBar() {
    Row({ space: 12 }) {
      LoadingProgress().width(23).height(23);
      Text(this.batchExportRunning ?
        '正在导出 ' + String(summarizeBatchExport(this.batchExportEntries).exported) + ' / ' +
          String(this.batchExportEntries.length) : this.queueRunning ? this.runLabel() :
          (this.importProgress || '正在处理…'))
        .fontSize(15).fontWeight(FontWeight.Medium).layoutWeight(1);
      if (this.queueRunning || this.batchExportRunning) {
        Button('停止').buttonStyle(ButtonStyleMode.TEXTUAL).fontColor($r('sys.color.ohos_id_color_alert'))
          .enabled(!this.stopRequested && !this.batchExportStopRequested)
          .onClick((): void => {
            if (this.batchExportRunning) {
              this.stopBatchExport();
              return;
            }
            this.getUIContext().showAlertDialog({
              title: '停止转换？', message: '将取消当前照片的转换。已生成的成品会保留，其余照片暂不开始。',
              primaryButton: { value: '继续转换', action: (): void => {} },
              secondaryButton: { value: '停止', action: (): void => this.stopQueue() }
            });
          });
      }
    }.height(48).layoutWeight(1).padding({ left: 8 });
  }

  @Builder
  private queueActions() {
    Row({ space: 10 }) {
      if (this.queueRunning || this.batchExportRunning || this.pageBusy) {
        this.progressBar();
        if (this.queueItems.length > 0) {
          this.addButton();
        }
      } else if (this.queueItems.length === 0) {
        this.batchButton({
          title: '从文件选择',
          primary: false,
          action: (): void => { void this.chooseAndImport(false); }
        });
        this.batchButton({
          title: '从系统图库选择',
          primary: true,
          action: (): void => { void this.chooseAndImport(true); }
        });
      } else {
        if (this.exportCount() > 0) {
          this.batchButton({
            title: '导出 ' + String(this.exportCount()) + ' 张',
            primary: this.actionPhotos(false).length === 0 && !this.splitLayout(),
            action: (): void => { void this.startBatchExport(); }
          });
        }
        if (this.actionPhotos(false).length > 0) {
          this.batchButton({
            title: '转换 ' + String(this.actionPhotos(false).length) + ' 张',
            primary: !this.splitLayout(),
            action: (): void => { void this.startBatch(false); }
          });
        } else if (this.queueFilter === 'failed' && this.actionPhotos(true).length > 0) {
          this.batchButton({
            title: '重试 ' + String(this.actionPhotos(true).length) + ' 张',
            primary: !this.splitLayout(),
            action: (): void => { void this.startBatch(true); }
          });
        } else if (this.queueFilter === 'failed' && this.visibleQueue.length > 0) {
          this.batchButton({
            title: needsSource(this.visibleQueue[0]) ? '重新选择来源' : '查看原因',
            primary: false,
            action: (): void => {
              const first: QueueItem = this.visibleQueue[0];
              this.openPhoto(first.id);
              if (needsSource(first)) void this.chooseAndImport(false, true);
            }
          });
        } else if (this.queueFilter === 'all' && this.queueItems.some((item: QueueItem): boolean => matchesFilter(item, 'failed'))) {
          this.batchButton({
            title: '查看失败原因',
            primary: this.exportCount() === 0 && !this.splitLayout(),
            action: (): void => this.setFilter('failed')
          });
        } else if (this.exportCount() === 0) {
          if (this.queueFilter !== 'all') {
            this.batchButton({
              title: '查看全部',
              primary: false,
              action: (): void => this.setFilter('all')
            });
          } else {
            Button('添加照片').height(48).layoutWeight(1).bindMenu(this.importMenu()).enabled(this.canEditQueue());
          }
        }
        this.addButton();
      }
    }.width('100%').padding({ left: 4, right: 4, top: 10, bottom: 12 });
  }

  @Builder
  private queueList() {
    Column() {
      this.sectionTitle();
      this.recovery();
      if (this.queueItems.length === 0 || this.visibleQueue.length === 0) {
        this.emptyQueue();
      } else {
        List({ scroller: this.queueScrollController }) {
          ForEach(this.visibleQueue, (item: QueueItem, index: number) => {
            ListItem() {
              this.photoRow(item, index);
            }
            .backgroundColor($r('sys.color.ohos_id_color_list_card_bg'))
            .borderRadius({ topLeft: index === 0 ? 23 : 0, topRight: index === 0 ? 23 : 0,
              bottomLeft: index === this.visibleQueue.length - 1 ? 23 : 0,
              bottomRight: index === this.visibleQueue.length - 1 ? 23 : 0 });
          }, (item: QueueItem, index: number): string => item.id + '-' +
            (item.status === 'running' ? 'running' : String(item.revision)) + '-' + String(index));
        }.width('100%').layoutWeight(1).cachedCount(2).scrollBar(BarState.Auto);
      }
      this.queueActions();
    }
    .width(this.splitLayout() && this.queueItems.length > 0 ? this.listWidth() : '100%')
    .constraintSize({ maxWidth: this.queueItems.length === 0 ? 530 : '100%' })
    .height('100%').padding({ left: 14, right: 14 })
    .visibility(this.compactDetail() ? Visibility.None : Visibility.Visible);
  }


  @Builder
  private detailHeader() {
    Row({ space: 8 }) {
      if (!this.splitLayout()) {
        Button({ type: ButtonType.Circle }) {
          SymbolGlyph($r('sys.symbol.arrow_left')).fontSize(19).fontColor([$r('sys.color.font_primary')]);
        }.width(40).height(40).backgroundColor($r('sys.color.ohos_id_color_list_card_bg'))
          .accessibilityText('返回转换列表').onClick((): void => this.leavePhoto());
      }
      Text(this.selectedItemRequired().displayName).fontSize(17).fontWeight(FontWeight.Medium)
        .layoutWeight(1).maxLines(1).ellipsisMode(EllipsisMode.CENTER).textOverflow({ overflow: TextOverflow.Ellipsis })
        .textAlign(this.splitLayout() ? TextAlign.Start : TextAlign.Center).fontColor($r('sys.color.font_primary'));
      Button({ type: ButtonType.Circle }) {
        this.moreDots();
      }.width(40).height(40).backgroundColor($r('sys.color.ohos_id_color_list_card_bg')).accessibilityText('照片操作')
        .bindMenu(this.detailMenu());
    }.width('100%').padding({ top: 8, bottom: 10 });
  }

  private productPreview(): boolean {
    const item: QueueItem = this.selectedItemRequired();
    return previewPath(item, this.previewOriginal) !== item.inputPath;
  }

  private previewHeight(): number {
    const item: QueueItem = this.selectedItemRequired();
    const w: number = this.workspaceWidth - this.leftInset - this.rightInset - (this.splitLayout() ? this.listWidth() + 29 : 28);
    const available: number = this.workspaceHeight - this.topInset - this.bottomInset - (this.splitLayout() ? 182 : 128);
    const h: number = Math.min(Math.max(available - 198, 212), available - 42);
    const ratio: number = item.details?.height && item.details?.width ? item.details.height / item.details.width : 0.75;
    return Math.max(105, Math.min(h, Math.max(172, w * ratio)));
  }

  @Builder
  private detailPhoto() {
    Stack() {
      if (this.mainTab === MainTab.Convert && !this.viewerOpen) {
        PhotoPreview({
          path: previewPath(this.selectedItemRequired(), this.previewOriginal),
          label: previewBadge(this.selectedItemRequired(), this.previewOriginal),
          embedded: previewEmbedded(this.selectedItemRequired(), this.previewOriginal),
          movie: this.productPreview() ? '' : this.selectedItemRequired().appleLiveMoviePath ?? '',
          active: this.transferAppVisible && !this.panelVisible,
          onTap: (): void => this.openViewer()
        });
      }
    }.width('100%').height(this.previewHeight()).clip(true).borderRadius(22)
      .backgroundColor($r('sys.color.background_tertiary'));
    Row({ space: 8 }) {
      if (!this.productPreview() && hasLivePair(this.selectedItemRequired())) {
        SymbolGlyph($r('sys.symbol.livephoto')).fontSize(15).fontColor([$r('sys.color.font_secondary')]);
      }
      Text(this.photoCaption(this.selectedItemRequired())).fontSize(13).fontColor($r('sys.color.font_secondary'))
        .maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis }).layoutWeight(1);
      if (previewPath(this.selectedItemRequired()) !== this.selectedItemRequired().inputPath) {
        Text(this.productPreview() ? '看原片' : '看成品').fontSize(14).fontColor($r('sys.color.font_emphasize'))
          .padding(6).onClick((): void => { this.previewOriginal = !this.previewOriginal; });
      }
    }.width('100%').padding({ left: 5, right: 4 }).constraintSize({ minHeight: 40 });
  }

  @Builder
  private resultCard() {
    Column({ space: 7 }) {
      Row({ space: 8 }) {
        Text(this.selectedItemRequired().status === 'succeeded' ? itemStatus(this.selectedItemRequired()) : '上次成品')
          .fontSize(14).fontColor(this.successColor());
        Text(resultTitle(this.selectedItemRequired())).fontSize(14).fontColor($r('sys.color.font_secondary'))
          .layoutWeight(1).textAlign(TextAlign.End);
      }.width('100%');
      Text(resultName(this.selectedItemRequired())).fontSize(17).fontWeight(FontWeight.Medium)
        .maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis }).fontColor($r('sys.color.font_primary'));
      if (this.selectedItemRequired().result?.savedAsMovingPhoto) {
        Text('成品已存入系统图库 · 动态照片').fontSize(13).fontColor(this.successColor());
      }
      if (this.selectedItemRequired().exportedUri) {
        Text(deliveryLocation(this.selectedItemRequired().exportedUri)).fontSize(12).fontColor($r('sys.color.font_secondary'))
          .copyOption(CopyOptions.LocalDevice).maxLines(3).textOverflow({ overflow: TextOverflow.Ellipsis });
      }
      Row({ space: 12 }) {
        if (this.selectedItemRequired().status === 'succeeded' && !this.selectedItemRequired().appleLivePairError) {
          Button('重新设置').buttonStyle(ButtonStyleMode.TEXTUAL).fontSize(14)
            .enabled(this.canEditQueue()).onClick((): void => this.showOptions(this.selectedItemRequired()));
        } else {
          Button('导出上次成品').buttonStyle(ButtonStyleMode.TEXTUAL).fontSize(14)
            .enabled(this.canEditQueue() && this.selectedItemRequired().cleanupStatus === 'none')
            .onClick((): void => { void this.exportSelected(); });
        }
        Button('互传').buttonStyle(ButtonStyleMode.TEXTUAL).fontSize(14)
          .enabled(!this.pageBusy).onClick((): void => this.openTransferForSelected());
      }.width('100%').justifyContent(FlexAlign.End);
    }.width('100%').alignItems(HorizontalAlign.Start).padding({ left: 16, right: 16, top: 14, bottom: 8 })
      .backgroundColor($r('sys.color.ohos_id_color_list_card_bg')).borderRadius(20).margin({ bottom: 10 });
  }

  @Builder
  private planCard() {
    Column({ space: 10 }) {
      Row({ space: 6 }) {
        Text(hasLivePair(this.selectedItemRequired()) ? '实况输出' : '照片输出')
          .fontSize(16).fontWeight(FontWeight.Medium).fontColor($r('sys.color.font_primary'));
        Text(this.outputFor(this.selectedItemRequired()).label).fontSize(15).layoutWeight(1)
          .textAlign(TextAlign.End).fontColor($r('sys.color.font_emphasize'));
        SymbolGlyph($r('sys.symbol.chevron_right')).fontSize(13).fontColor([$r('sys.color.font_emphasize')]);
      }.width('100%').constraintSize({ minHeight: 30 });
      Divider().color($r('sys.color.ohos_id_color_list_separator'));
      Text(this.selectedItemRequired().modeOverride || this.selectedItemRequired().appleLivePhotoMode ?
        '本次输出 · 仅此照片' : '本次输出 · 跟随默认').fontSize(13).fontColor($r('sys.color.font_secondary'));
      Text(this.outputFor(this.selectedItemRequired()).name).fontSize(17).fontWeight(FontWeight.Medium)
        .fontColor($r('sys.color.font_primary')).maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis });
      Text(this.outputFor(this.selectedItemRequired()).description).fontSize(13).fontColor($r('sys.color.font_secondary'));
    }.width('100%').alignItems(HorizontalAlign.Start).padding(16)
      .backgroundColor($r('sys.color.ohos_id_color_list_card_bg')).borderRadius(20).margin({ bottom: 10 })
      .accessibilityGroup(true).onClick((): void => {
        if (this.canEditQueue()) this.showOptions(this.selectedItemRequired());
      });
  }

  @Builder
  private detailProblems() {
    if (this.selectedItemRequired().cleanupStatus === 'failed') {
      this.notice({
        text: this.selectedItemRequired().cleanupErrorMessage || '清理未完成',
        action: '重试移除',
        callback: (): void => this.confirmRemove(this.selectedItemRequired())
      });
    } else if (this.selectedItemRequired().appleLivePairError) {
      this.notice({
        text: this.selectedItemRequired().appleLivePairError ?? '实况视频未配对',
        action: '仅用静帧',
        callback: (): void => { void this.clearAppleLivePairForItem(this.selectedItemRequired()); }
      });
    } else if (this.selectedItemRequired().status === 'failed') {
      Text(needsSource(this.selectedItemRequired()) ? '原分享授权已失效，请重新选择这张照片。' :
        this.selectedItemRequired().errorMessage || '转换未完成')
        .width('100%').fontSize(14).fontColor($r('sys.color.ohos_id_color_alert')).padding(12)
        .backgroundColor($r('sys.color.ohos_id_color_list_card_bg')).borderRadius(14).margin({ bottom: 10 });
    }
  }

  @Builder
  private detailActions() {
    Row({ space: 10 }) {
      if (this.queueRunning || this.batchExportRunning || this.pageBusy) {
        this.progressBar();
      } else if (this.selectedItemRequired().cleanupStatus === 'failed') {
        this.batchButton({
          title: '重试移除',
          primary: false,
          action: (): void => this.confirmRemove(this.selectedItemRequired())
        });
      } else if (needsSource(this.selectedItemRequired())) {
        this.batchButton({
          title: '重新选择来源',
          primary: true,
          action: (): void => { void this.chooseAndImport(false, true); }
        });
      } else if (this.selectedItemRequired().appleLivePairError) {
        this.batchButton({
          title: '重新配对视频',
          primary: true,
          action: (): void => { void this.pickAndAttachLiveMovieForItem(this.selectedItemRequired()); }
        });
      } else if (this.selectedItemRequired().status === 'succeeded') {
        this.batchButton({
          title: this.selectedItemRequired().exportedUri ? '再次导出文件' : '导出文件',
          primary: true,
          action: (): void => { void this.exportSelected(); }
        });
      } else {
        this.batchButton({
          title: this.selectedItemRequired().status === 'failed' ? '重试这张' :
          this.selectedItemRequired().result ? '重新转换这张' : '转换这张',
          primary: true,
          action: (): void => {
            this.previewOriginal = false;
            void this.runPhotos([this.selectedItemId], true);
          }
        });
      }
    }.width('100%').padding({ left: 4, right: 4, top: 10, bottom: 12 });
  }

  @Builder
  private detailPane() {
    Column() {
      this.detailHeader();
      Scroll(this.detailScroll) {
        Column() {
          this.detailPhoto();
          this.detailProblems();
          if (this.selectedItemRequired().originalSavedAsMovingPhoto) {
            Text('原片已存入系统图库 · 动态照片').fontColor(this.successColor()).fontSize(13)
              .width('100%').padding({ left: 6, bottom: 10 });
          }
          if (this.selectedItemRequired().result) {
            this.resultCard();
          }
          if (this.selectedItemRequired().status !== 'succeeded' && !needsSource(this.selectedItemRequired()) &&
            !this.selectedItemRequired().appleLivePairError && this.selectedItemRequired().cleanupStatus === 'none') {
            this.planCard();
          }
        }.width('100%');
      }.width('100%').layoutWeight(1).align(Alignment.Top).scrollBar(BarState.Auto);
      if (!this.splitLayout() && this.queuePersistenceFailed()) {
        this.recovery();
      }
      this.detailActions();
    }.layoutWeight(1).height('100%').padding({ left: 14, right: 14 });
  }

  @Builder
  private queuePage() {
    Row() {
      this.queueList();
      if (this.queueItems.length > 0 && (this.compactDetail() || this.splitLayout())) {
        if (this.splitLayout()) {
          Divider().vertical(true).color($r('sys.color.ohos_id_color_list_separator')).height('97%');
        }
        if (this.selectedItem()) {
          this.detailPane();
        } else {
          Text('选择左侧照片查看详情').layoutWeight(1).textAlign(TextAlign.Center)
            .fontColor($r('sys.color.font_secondary')).fontSize(15);
        }
      }
    }.width('100%').height('100%').justifyContent(FlexAlign.Center);
  }


  @Builder
  private settingLine(params: SettingLine) {
    Row({ space: 12 }) {
      Column({ space: 4 }) {
        Text(params.title).fontColor($r('sys.color.font_primary')).fontSize(17).fontWeight(FontWeight.Medium);
        Text(params.detail).fontColor($r('sys.color.font_secondary')).fontSize(14);
      }.layoutWeight(1).alignItems(HorizontalAlign.Start);
      SymbolGlyph($r('sys.symbol.chevron_right')).fontSize(14).fontColor([$r('sys.color.font_secondary')]);
    }.width('100%').padding({ left: 16, right: 16, top: 16, bottom: 16 })
      .backgroundColor($r('sys.color.background_secondary')).borderRadius(18)
      .accessibilityGroup(true).onClick(params.action);
  }

  @Builder
  private storagePanel() {
    Text(this.cacheUsage).fontSize(16).fontWeight(FontWeight.Medium);
    Row({ space: 8 }) {
      Button('刷新').buttonStyle(ButtonStyleMode.TEXTUAL).onClick((): void => { void this.refreshCacheUsage(); });
      Button('清理无引用缓存').enabled(this.canEditQueue() && !this.settingsSaving)
        .onClick((): void => { void this.cleanupOrphanFiles(); });
    }
    Text('仅清理转换列表已不再使用的临时文件。应用图库、原片和导出的文件保留。')
      .fontSize(13).fontColor($r('sys.color.font_secondary'));
    Divider();
    Text('最近操作').fontSize(16).fontWeight(FontWeight.Medium);
    Text(this.operationStatus).fontSize(14).copyOption(CopyOptions.LocalDevice);
    if (this.queueWarning || this.queueError || this.settingsWarning || this.settingsError) {
      Text(this.queueError || this.queueWarning || this.settingsError || this.settingsWarning)
        .fontSize(13).fontColor($r('sys.color.ohos_id_color_alert'));
    }
    if (this.batchExportEntries.length > 0) {
      Text(this.batchExportSummaryText()).fontSize(14);
      ForEach(this.batchExportEntries, (entry: BatchExportEntry) => {
        Column({ space: 4 }) {
          Text(entry.fileName).fontWeight(FontWeight.Medium).fontSize(14);
          Text(this.batchExportStatusLabel(entry) + (entry.errorMessage ? ' · ' + entry.errorMessage : ''))
            .fontSize(13).fontColor($r('sys.color.font_secondary'));
          if (entry.targetUri) {
            Text(deliveryLocation(entry.targetUri)).fontSize(12).fontColor($r('sys.color.font_secondary')).copyOption(CopyOptions.LocalDevice);
          }
        }.alignItems(HorizontalAlign.Start).width('100%');
      }, (entry: BatchExportEntry): string => entry.id + entry.status + entry.targetUri);
    }
  }

  @Builder
  private aboutPanel() {
    Text('XDRemux · ArkUI').fontSize(20).fontWeight(FontWeight.Bold);
    Text('版本 ' + VERSION_NAME + ' (' + String(VERSION_CODE) + ') · 转换核心 ' + this.coreVersion)
      .fontSize(13).fontColor($r('sys.color.font_secondary')).copyOption(CopyOptions.LocalDevice);
    Text('选择照片').fontSize(17).fontWeight(FontWeight.Medium);
    Text('系统图库可选择照片。要保留实况，请从文件同时选择同名的 HEIC 与 MOV，或选择 .pvt.zip。')
      .fontSize(15).lineHeight(23);
    Text('查看与转换').fontSize(17).fontWeight(FontWeight.Medium);
    Text('点照片调整单张输出，点预览放大。按住看 SDR，双击缩放，向上滑动查看信息。点击列表上方的照片数可以筛选，底部批量操作只处理当前列表。')
      .fontSize(15).lineHeight(23);
    Text('文件去向').fontSize(17).fontWeight(FontWeight.Medium);
    Text('转换后点「导出文件」选择保存位置。应用图库只存放 XDRemux 的照片副本。互传发送文件后，本地导出状态保持不变。')
      .fontSize(15).lineHeight(23);
    Text('动态照片').fontSize(17).fontWeight(FontWeight.Medium);
    Text('在详情右上角选择将原片或成品存为系统动态照片，核对画面、时长和音轨后点「保存至图库」。视频最长 10 秒。')
      .fontSize(15).lineHeight(23);
    Button('开源许可').buttonStyle(ButtonStyleMode.TEXTUAL).onClick((): void => { this.licensesVisible = true; })
      .bindSheet($$this.licensesVisible, this.licensesSheet(), { height: SheetSize.LARGE, showClose: true });
  }

  private panelHeight(): number | SheetSize {
    if (this.panel === 'settings') return 402;
    if ((this.panel === 'options' || this.panel === 'galleryOptions') && this.editorItem) return hasLivePair(this.editorItem) ? 635 : 565;
    if (this.panel === 'moving' && this.movingJobs.length === 1) return 484 + 180 * (this.fontScale() - 1);
    return SheetSize.LARGE;
  }

  @Builder
  private workspacePanel() {
    if (this.panel === 'moving') {
      MovingPhotoSheet({
        jobs: this.movingJobs,
        onWriting: (value: boolean): void => { this.writingMovingPhotos = value; },
        onClose: (): void => { this.panelVisible = false; }
      });
    } else if (this.panel === 'options' || this.panel === 'galleryOptions') {
      PhotoOptions({
        defaults: this.committedSettingsView,
        item: this.editorItem,
        liveFirst: this.editLiveFirst,
        onApply: (values: NativeSettings, live: AppleLivePhotoMode | undefined, follow: boolean): Promise<void> =>
          this.applyOptions(values, live, follow)
      });
    } else {
      Column({ space: 14 }) {
        Text(this.panel === 'info' ? '照片与文件信息' : this.panel === 'motion' ? '实况工具' :
          this.panel === 'storage' ? '任务与存储' : this.panel === 'settings' ? '设置' : '使用帮助与关于')
          .fontSize(21).fontWeight(FontWeight.Bold).width('100%').padding({ right: 36, top: 15 });
        Scroll() {
          Column({ space: 12 }) {
            if (this.panel === 'info') {
              PhotoInfo({ item: this.selectedItemRequired() });
            } else if (this.panel === 'motion') {
              Text(this.operationStatus).fontSize(13).fontColor($r('sys.color.font_secondary'));
              this.motionPhotoPanel();
            } else if (this.panel === 'storage') {
              this.storagePanel();
            } else if (this.panel === 'settings') {
              this.settingLine({
                title: '默认输出',
                detail: targetTitle(outputTargetOf(this.committedSettingsView)),
                action: (): void => this.showOptions()
              });
              this.settingLine({
                title: '实况照片',
                detail: appleLivePhotoDefaultPolicyLabel(this.committedSettingsView.appleLivePhotoDefaultPolicy),
                action: (): void => this.showOptions(undefined, true)
              });
              this.settingLine({
                title: '任务与存储',
                detail: this.cacheUsage,
                action: (): void => {
                  void this.refreshCacheUsage();
                  this.panel = 'storage';
                }
              });
              this.settingLine({
                title: '使用帮助与关于',
                detail: '版本、许可与使用说明',
                action: (): void => { this.panel = 'about'; }
              });
            } else {
              this.aboutPanel();
            }
          }.alignItems(HorizontalAlign.Start).width('100%');
        }.width('100%').layoutWeight(1).align(Alignment.Top).scrollBar(BarState.Auto);
      }.padding({ left: 18, right: 18, top: 6, bottom: 16 }).height('100%').width('100%');
    }
  }

  build() {
    Stack() {
      Column() {
        if (!this.compactDetail()) {
          this.header();
        }
        Swiper(this.mainPager) {
          this.queuePage();
          this.ownGalleryPage();
          this.transferPage();
        }
        .index($$this.mainTab).loop(false).indicator(false)
        .disableSwipe(this.compactDetail() || this.viewerOpen || this.galleryDetailMounted ||
          this.galleryHeroPreloadPending || this.panelVisible)
        .width('100%').layoutWeight(1);
      }.width('100%').height('100%')
        .padding({ top: this.topInset, bottom: this.bottomInset, left: this.leftInset, right: this.rightInset });
      if (this.galleryDetailMounted) {
        this.galleryDetailPage();
      }
      if (this.viewerOpen) {
        PhotoViewer({
          topInset: this.topInset, bottomInset: this.bottomInset,
          items: this.viewerItems,
          initialId: this.selectedItemId,
          originalAtStart: this.previewOriginal,
          foreground: this.transferAppVisible && !this.panelVisible,
          onSelection: (id: string, original: boolean): void => {
            this.selectQueueItem(id);
            this.previewOriginal = original;
          },
          onInfo: (): void => this.openPanel('info'),
          onClose: (): void => this.closeViewer()
        });
      }
    }
    .width('100%').height('100%').backgroundColor($r('sys.color.background_secondary'))
    .onAreaChange((_old: Area, area: Area): void => {
      const split: boolean = this.splitLayout();
      this.workspaceWidth = Number(area.width);
      this.workspaceHeight = Number(area.height);
      this.galleryViewportWidth = this.workspaceWidth;
      this.galleryViewportHeight = this.workspaceHeight;
      if (split !== this.splitLayout() && this.splitLayout()) {
        this.refreshVideoDetails();
        this.revealSelection();
      }
      if (this.galleryHeroPreloadPending) this.tryStartGalleryHeroTransition(this.galleryHeroPreloadItemId);
    })
    .bindSheet($$this.panelVisible, this.workspacePanel(), {
      height: this.panelHeight(),
      backgroundColor: $r('sys.color.background_primary'),
      showClose: true,
      dragBar: true,
      onWillDismiss: (action: DismissSheetAction): void => {
        if (!this.writingMovingPhotos && !this.settingsSaving) action.dismiss();
      },
      onDisappear: (): void => {
        this.editorItem = undefined;
        this.movingJobs = [];
      }
    });
  }
}
