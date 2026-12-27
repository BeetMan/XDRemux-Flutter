import type { ApplePrivateInfo, OppoPrivateTail, XiaomiPrivateReport } from './VendorPrivateInfo';

export interface NativeClassificationResult {
  modeKey: string | null;
  folderName: string | null;
  status: string | null;
  rawUserComment: string | null;
  hasTagFlags: boolean;
  tagFlags: bigint;
  unknownFlags: bigint;
  hdrKind: string | null;
  family: string | null;
}

export interface NativePhotoDetails {
  success: boolean;
  errorMessage?: string;
  make?: string;
  model?: string;
  dateTime?: string;
  exposureTime?: string;
  fNumber?: string;
  iso?: string;
  focalLength?: string;
  focalLength35mm?: string;
  exposureBias?: string;
  width?: number;
  height?: number;
  applePhotographicStyles?: boolean;
  appleGainMap?: boolean;
  applePortrait?: boolean;
  huaweiHdr?: boolean;
  huaweiPortrait?: boolean;
  huaweiPortraitReady?: boolean;
  motionPhoto?: boolean;
  hdrKind?: string;
  hdrParseError?: string;
  edrScale?: number;
  gainMapMax?: number;
  /** Private photo data per brand, folded into `vendorPrivateBlocks`.
   *  Each is absent when the photo is not identified as that brand. */
  oppo?: OppoPrivateTail;
  xiaomi?: XiaomiPrivateReport;
  apple?: ApplePrivateInfo;
}

export interface NativeConversionResult {
  success: boolean;
  mode: string | null;
  family: string | null;
  edrScale: number;
  gainMapMax: number;
  errorMessage: string | null;
}

export interface NativeConvertConfig {
  oppoCompat: number;
  oppoCameraTail: number;
  /** Deprecated/ignored slot matching Rust ConvertConfig ABI; pass 0. */
  strictTmap: number;
  applePhotographicStyles: number;
  applePortrait: number;
}

export interface NativeProgress {
  stage: number;
  current: number;
  total: number;
}

/** JSON string returned by xdremux_motion_photo_inspect is parsed and
 * range-checked by MotionPhotoModel before these fields are displayed. */
export interface NativeMotionPhotoItem {
  mime: string;
  semantic: string;
  length: number;
  padding: number;
}

export interface NativeMotionPhotoReport {
  isMotionPhoto: boolean;
  sourceKind: string;
  stillStart: number;
  stillEnd: number;
  videoStart: number;
  videoEnd: number;
  isDualStream?: boolean;
  items: Array<NativeMotionPhotoItem>;
  presentationTimestampUs?: number;
  presentationSource?: string;
  videoWidth?: number;
  videoHeight?: number;
  durationMs?: number;
  fps?: number;
  frameCount?: number;
  videoCodec?: string;
  hasAudio?: boolean;
  audioCodec?: string;
  audioChannels?: number;
  audioSampleRate?: number;
  audioDurationMs?: number;
  primaryBytes?: number;
  secondaryBytes?: number;
  secondaryWidth?: number;
  secondaryHeight?: number;
  secondaryFps?: number;
}

export interface NativePlanClassification {
  modeKey: string | null;
  folderName: string | null;
  status: string | null;
  hdrKind: string | null;
  family: string | null;
}

export interface NativePlanHuawei {
  isHdr?: boolean;
  portraitReady?: boolean;
}

export interface NativePlanPolicy {
  admitted: boolean;
  reason?: string | null;
}

export interface NativePlanOutput {
  fileName?: string;
  container?: 'heic' | 'jpeg';
  lossy?: boolean;
  captureModeFolder?: string | null;
  outputModeFolder?: string | null;
}

/** A null entry means the core accepts this output for the source. */
export interface NativeAdmissionOptions {
  oppo: string | null;
  apple: string | null;
  styles2: string | null;
  styles3: string | null;
  portrait: string | null;
  jpeg: string | null;
}

export interface NativeOutputPlan {
  success: boolean;
  admissionOptions?: NativeAdmissionOptions;
  errorMessage?: string;
  inputName?: string;
  convertible?: boolean;
  requestSatisfied?: boolean;
  convertError?: string | null;
  refusalKind?: 'unusable' | 'request' | null;
  classification?: NativePlanClassification;
  huawei?: NativePlanHuawei | null;
  isMotionPhoto?: boolean;
  policy?: NativePlanPolicy;
  output?: NativePlanOutput;
}

export interface NativePipelineResult {
  success: boolean;
  stage?: string;
  cancelled?: boolean;
  container?: 'heic' | 'jpeg';
  lossy?: boolean;
  jpegQuality?: number;
  mode?: string | null;
  family?: string | null;
  edrScale?: number;
  gainMapMax?: number;
  outputValid?: boolean;
  verified?: Array<string>;
  styles3Applied?: boolean;
  grainSeed?: number;
  errorMessage?: string | null;
}

export interface NativeAppleLiveDiscoverResult {
  found: boolean;
  moviePath?: string;
  presentationTimestampUs?: number | null;
  presentationTimestampSource?: string;
  conflict?: boolean;
  mismatch?: boolean;
  candidatePath?: string;
  errorMessage?: string;
}

export interface NativeAppleLivePairResult {
  paired: boolean;
  code?: string;
  presentationTimestampUs?: number | null;
  presentationTimestampSource?: string;
  errorMessage?: string;
}

export interface NativeGoogleMotionExportResult {
  success: boolean;
  outputPath?: string;
  container?: 'heic' | 'jpeg';
  lossy?: boolean;
  jpegQuality?: number;
  videoMime?: string;
  videoStart?: number;
  videoEnd?: number;
  presentationTimestampUs?: number | null;
  presentationTimestampSource?: string;
  errorMessage?: string;
}

export interface NativeAppleLivePairExportResult {
  success: boolean;
  bundlePath?: string;
  stillPath?: string;
  videoPath?: string;
  movieStylesAttached?: boolean;
  errorMessage?: string;
}
