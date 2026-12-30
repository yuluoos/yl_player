set -eu
ffmpeg -hide_banner -loglevel error -f lavfi -i "color=red:size=640x360:rate=24:duration=40,drawbox=x=320:y=0:w=320:h=180:color=lime:t=fill,drawbox=x=0:y=180:w=320:h=180:color=blue:t=fill,drawbox=x=320:y=180:w=320:h=180:color=yellow:t=fill,hflip=enable='gte(t,20)'" -an -c:v libx264 -preset veryfast -g 24 -pix_fmt yuv420p -threads 2 "$host/assets/test_media/view.mp4"
