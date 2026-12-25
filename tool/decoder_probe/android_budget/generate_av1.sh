#!/bin/sh
# Generate owned SDR AV1/Opus fixtures with a one-second RGBW marker and 997 Hz tone.
set -eu
out=${1:?Specify a fixture directory}
mode=${2:-}
mkdir -p "$out"
for variant in 640x360-30 854x480-30 640x360-24 854x480-24 640x360-bt601-30 854x480-bt601-30 \
    1280x720 1920x1080 1920x1080-25 1280x720-25 1280x720-30 1280x720-23976 1280x720-2997 1920x1080-30 1920x1080-2997 1920x1080-23976; do
  if [ "$mode" = --release-scenarios ] && [ "$variant" != 1280x720-30 ]; then continue; fi
  size=${variant%%-*}
  matrix=bt709
  case "$variant" in
    *-bt601-*) matrix=smpte170m ;;
  esac
  rate=24
  if [ "$variant" != "$size" ]; then rate=${variant##*-}; fi
  if [ "$rate" = 2997 ]; then rate=30000/1001; fi
  if [ "$rate" = 23976 ]; then rate=24000/1001; fi
  case "$variant" in
    640x360-24|854x480-24)
      # Keep the audio packets identical to the corresponding 30 fps control.
      set -- -i "$out/av1-$size-30.mkv" -map 0:v:0 -map 1:a:0 -c:a copy ;;
    *)
      set -- -f lavfi -i "sine=frequency=997:sample_rate=48000:duration=12" -c:a libopus -b:a 64k ;;
  esac
  ffmpeg -v error -nostdin -n \
    -f lavfi -i "testsrc2=size=${size}:rate=${rate}:duration=12" \
    "$@" \
    -vf "drawbox=iw/3:ih/3:iw/3:ih/3:red:t=fill,drawbox=iw/3:ih/3:iw/3:ih/3:lime:t=fill:enable='between(mod(t,4),1,2)',drawbox=iw/3:ih/3:iw/3:ih/3:blue:t=fill:enable='between(mod(t,4),2,3)',drawbox=iw/3:ih/3:iw/3:ih/3:white:t=fill:enable='gte(mod(t,4),3)',setparams=range=limited:color_primaries=$matrix:color_trc=$matrix:colorspace=$matrix" \
    -c:v libsvtav1 -svtav1-params "color-primaries=$matrix:transfer-characteristics=$matrix:matrix-coefficients=$matrix" -preset 10 -crf 36 -g 24 -pix_fmt yuv420p -colorspace "$matrix" -color_trc "$matrix" -color_primaries "$matrix" \
    -fflags +bitexact -flags:v +bitexact -flags:a +bitexact "$out/av1-$variant.mkv"
done

if [ "$mode" = --release-scenarios ]; then exit 0; fi

# Keep all twelve seconds of video, but stop reading audio after five.
source="$out/av1-1280x720-30.mkv"
ffmpeg -v error -nostdin -n -i "$source" -t 5 -i "$source" \
  -map 0:v:0 -map 1:a:0 -c copy -fflags +bitexact "$out/av1-1280x720-tail.mkv"

# A file without an audio stream has no AudioTrack clock at any point.
ffmpeg -v error -nostdin -n -i "$source" -map 0:v:0 -c copy -fflags +bitexact \
  "$out/av1-1280x720-silent.mkv"

# No padding packets. The first audio timestamp is six seconds into the video.
ffmpeg -v error -nostdin -n -i "$source" -itsoffset 6 -i "$source" -t 12 \
  -map 0:v:0 -map 1:a:0 -c copy -fflags +bitexact "$out/av1-1280x720-delay.mkv"

# Drop Opus packets only. Preserve video and the timestamps on both sides
# of the gap, including a shorter gap within one AudioTrack queue.
for variant in gap shortgap; do
  end=7
  if [ "$variant" = shortgap ]; then end=4.4; fi
  ffmpeg -v error -nostdin -n -i "$source" -c copy \
    -bsf:a "noise=drop='between(pts*tb,4,$end)'" -fflags +bitexact \
    "$out/av1-1280x720-$variant.mkv"
done
