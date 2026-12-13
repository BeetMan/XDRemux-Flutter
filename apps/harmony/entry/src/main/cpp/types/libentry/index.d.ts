export interface ClassificationResult {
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

export interface ApplePrivateInfo {
  version?: number;
  colorTemperature?: number;
  aeStable?: boolean;
  afStable?: boolean;
  focusPosition?: number;
  afConfidence?: number;
  signalToNoiseRatio?: number;
  hdrHeadroom?: number;
  hdrGain?: number;
  photoIdentifier?: string;
  contentIdentifier?: string;
}

export interface MovingPhotoVideoProbe {
  durationMs: number;
  width: number;
  height: number;
  hasAudio: boolean;
  remuxed: boolean;
  mime: string;
  warning: string;
}

export const prepareMovingPhotoVideo: (inputPath: string, outputMp4Path: string) => Promise<MovingPhotoVideoProbe>;

export interface PhotoDetails {
  appleGainMap?: boolean;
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
  applePortrait?: boolean;
  hdrKind?: string;
  hdrParseError?: string;
  edrScale?: number;
  gainMapMax?: number;
  apple?: ApplePrivateInfo;
}

export interface ConversionResult {
  success: boolean;
  mode: string | null;
  family: string | null;
  edrScale: number;
  gainMapMax: number;
  errorMessage: string | null;
}

export interface ConvertConfig {
  oppoCompat: number;
  oppoCameraTail: number;
  /** Deprecated/ignored slot kept to match Rust ConvertConfig ABI; pass 0. */
  strictTmap: number;
  applePhotographicStyles: number;
  applePortrait: number;
}

/** Bridge-only options; these do not change Rust's five-byte ConvertConfig. */
export interface ConvertOptions {
  applePhotographicStyles3?: boolean;
  grainSeed?: number;
}

export interface Progress {
  stage: number;
  current: number;
  total: number;
}

export const version: () => Promise<string>;
export const classify: (path: string) => Promise<ClassificationResult>;
export const inspect: (path: string) => Promise<string>;
export const huaweiInspect: (path: string) => Promise<string>;
export const diagnosePortrait: (path: string) => Promise<string>;
export const remuxHuaweiPortrait: (inputPath: string, outputPath: string) => Promise<string>;
export const attachStyleLayers: (
  inputPath: string,
  outputPath: string,
  grainSeed: number,
  flags: number
) => Promise<string>;
export const verifyHuaweiPortraitOutput: (path: string) => Promise<boolean>;
export const motionInspect: (path: string) => Promise<string>;
export const motionSplit: (path: string, outputDirectory: string) => Promise<string>;
export const motionExtractStill: (inputPath: string, outputPath: string) => Promise<string>;
export const livePhotoMake: (sourcePath: string, stillPath: string, outputDirectory: string) => Promise<string>;
export const livePhotoPairValid: (stillPath: string, movPath: string) => Promise<boolean>;
export const livePhotoBundleMake: (stillPath: string, movPath: string, bundlePath: string) => Promise<string>;
export const livePhotoBundleValid: (bundlePath: string) => Promise<boolean>;
export const planOutput: (inputPath: string, configJson?: string) => Promise<string>;
export const convertPipeline: (
  inputPath: string,
  outputPath: string,
  configJson: string,
  progressHandle: number
) => Promise<string>;
export const verifyOutput: (path: string) => Promise<boolean>;
export const verifyHdrJpegOutput: (path: string) => Promise<boolean>;
export const verifyStyles3Output: (path: string) => Promise<boolean>;
export const verifyPortraitOutput: (path: string) => Promise<boolean>;
export const discoverAppleLiveMovie: (stillPath: string) => Promise<string>;
export const verifyAppleLivePair: (stillPath: string, moviePath: string) => Promise<string>;
export const exportGoogleMotionPhoto: (
  stillPath: string,
  moviePath: string,
  outputPath: string,
  target: string,
  jpegQuality?: number
) => Promise<string>;
export const verifyGoogleMotionPhotoOutput: (path: string, target: string) => Promise<boolean>;
export const pairAppleLiveMovie: (
  stillPath: string,
  sourceMoviePath: string,
  bundle: boolean
) => Promise<string>;
export const convert: (
  inputPath: string,
  outputPath: string,
  config: ConvertConfig,
  progressHandle: number,
  options?: ConvertOptions
) => Promise<ConversionResult>;
export const progressBegin: () => number;
export const progressRead: (handle: number) => Progress;
export const progressEnd: (handle: number) => void;
export const progressCancel: (handle: number) => void;
export const transferAbiVersion: () => number;
export const transferCreate: (configJson: string) => number;
export const transferSubmit: (handle: number, requestJson: string) => number;
export const transferPoll: (handle: number, maxEvents: number, maxBytes: number) => string;
export const transferStop: (handle: number) => number;
export const transferRelease: (handle: number) => number;
