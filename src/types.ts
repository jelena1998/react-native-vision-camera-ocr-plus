export type {
  Frame,
  ReadonlyFrameProcessor,
  FrameProcessorPlugin,
  FrameInternal,
  CameraProps,
  CameraDevice,
} from 'react-native-vision-camera';
export type { ForwardedRef } from 'react';
import type { CameraProps, Frame } from 'react-native-vision-camera';

export type TextRecognitionOptions = {
  /** Only the Latin script is supported. */
  language?: 'latin';
  /** Log per-call timings under the 'OCRTiming' logcat tag. */
  benchmark?: boolean;
};

export type CameraTypes = {
  callback: (data: Text[]) => void;
  options?: TextRecognitionOptions;
} & CameraProps;

export type TextRecognitionPlugin = {
  scanText: (frame: Frame) => Text[];
};
export type Text = {
  blocks: BlocksData;
  resultText: string;
};

type BlocksData = [
  blockFrame: FrameType,
  blockCornerPoints: CornerPointsType,
  lines: LinesData,
  blockLanguages: string[] | [],
  blockText: string,
];

type CornerPointsType = [{ x: number; y: number }];

type FrameType = {
  boundingCenterX: number;
  boundingCenterY: number;
  height: number;
  width: number;
  x: number;
  y: number;
};

type LinesData = [
  lineCornerPoints: CornerPointsType,
  elements: ElementsData,
  lineFrame: FrameType,
  lineLanguages: string[] | [],
  lineText: string,
];

type ElementsData = [
  elementCornerPoints: CornerPointsType,
  elementFrame: FrameType,
  elementText: string,
];

export type PhotoOptions = {
  uri: string;
  orientation?:
    | 'landscapeRight'
    | 'portrait'
    | 'portraitUpsideDown'
    | 'landscapeLeft';
};
