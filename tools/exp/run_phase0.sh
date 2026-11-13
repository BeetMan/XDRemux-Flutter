#!/bin/zsh
# EXPERIMENT (apple-drop-x265 phase 0) -- never merge.
# Usage: run_phase0.sh <vtenc-binary> <out-root>
set -u
VTENC=$1; OUT=$2
ROOT=${0:A:h:h:h}
B=$ROOT/target/release/examples/exp_convert
T=/Volumes/MacData/XDRemux/test-media/sources
F=/Volumes/MacData/XDRemux/XDRemux-upstream/fixtures
STYLES='{"outputMode":"apple","applePhotographicStyles":true}'
PORTRAIT='{"outputMode":"apple","applePhotographicStyles":true,"applePortrait":true}'
# name|input|config|live
SAMPLES=(
  "A1-lhdr-styles|$T/oppo-camera-heic/IMG20260802135928.heic|$STYLES|0"
  "A2-lhdr-styles|$T/legacy-originals/IMG20240214104617.heic|$STYLES|0"
  "B1-uhdr-styles|$T/oppo-camera-heic/IMG20260807131731.heic|$STYLES|0"
  "B2-uhdr-styles|$T/oppo-camera-heic/IMG20260812174130.heic|$STYLES|0"
  "C1-jpeg-styles|$F/IMG_20260620_160335..jpg|$STYLES|0"
  "C2-jpeg-styles|$F/20260312_135625..jpg|$STYLES|0"
  "D1-portrait|$T/oppo-camera-heic/IMG20260807144352.heic|$PORTRAIT|0"
  "D2-portrait|$T/oppo-camera-heic/IMG20260807145722.heic|$PORTRAIT|0"
  "F1-live-styles|$T/oppo-motion-photos/标准 1x.jpg|$STYLES|1"
  "F2-live-styles|$T/oppo-motion-photos/4K Live.jpg|$STYLES|1"
)
for variant in x265 vt; do
  mkdir -p $OUT/$variant
  : > $OUT/$variant/log.txt
  for s in $SAMPLES; do
    name=${s%%|*}; rest=${s#*|}; input=${rest%%|*}; rest=${rest#*|}; cfg=${rest%%|*}; live=${rest#*|}
    out=$OUT/$variant/$name.heic
    {
      echo "=== $name ($variant) <- $input"
      if [[ $variant == vt ]]; then
        XDREMUX_EXP_ENCODER=$VTENC $B run "$input" "$out" "$cfg"
      else
        $B run "$input" "$out" "$cfg"
      fi
      $B verify "$out"
      if [[ $live == 1 ]]; then
        mkdir -p $OUT/$variant/$name-live
        if [[ $variant == vt ]]; then
          XDREMUX_EXP_ENCODER=$VTENC $B live "$input" "$out" $OUT/$variant/$name-live
        else
          $B live "$input" "$out" $OUT/$variant/$name-live
        fi
      fi
    } >> $OUT/$variant/log.txt 2>&1
  done
done
