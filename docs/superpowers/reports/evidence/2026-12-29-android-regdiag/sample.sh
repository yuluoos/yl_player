set -eu
ffmpeg -hide_banner -loglevel error -f lavfi -i testsrc2=size=320x180:rate=24 -t 8 -an -c:v libx264 -preset veryfast -pix_fmt yuv420p -threads 2 -g 24 -bf 0 -f mpegts "$r/first.ts"
ffprobe -v error -show_entries format=duration -of csv=p=0 "$r/first.ts"
