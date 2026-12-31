// Offline probe for the pinned 1080p24 Sol Levante sources. Only emit numeric
// samples and metadata counts. Do not encode an untrimmed display rendering.
#include "../../android/src/main/cpp/YlDolbyReconstruction.h"

#include <cstdio>
#include <cstdlib>
#include <string_view>
#include <vector>

extern "C" {
#include <libavcodec/avcodec.h>
#include <libavformat/avformat.h>
#include <libavutil/crc.h>
}

using namespace yl::dolby;

static void require(bool ok, const char* message) {
  if (!ok) {
    std::fprintf(stderr, "%s\n", message);
    std::exit(1);
  }
}

static void inspect(const AVDOVIDecoderConfigurationRecord& config, const AVFrame& frame) {
  require(frame.width == 1920 && frame.height == 1080, "Unexpected dimensions");
  std::vector<Linear2020> pixels(frame.width * frame.height);
  const auto* side = av_frame_get_side_data(&frame, AV_FRAME_DATA_DOVI_METADATA);
  require(side != nullptr, "No decoded Dolby metadata");
  const auto* table = av_crc_get_table(AV_CRC_32_IEEE);
  const auto original = av_crc(table, 0, side->data, side->size);
  const auto result = reconstruct(config, frame, pixels.data(), pixels.size());
  if (result != Status::kReconstructed) {
    std::fprintf(stderr, "Reconstruction failed at PTS %lld, status %d\n",
                 static_cast<long long>(frame.pts), int(result));
    std::exit(1);
  }
  require(original == av_crc(table, 0, side->data, side->size), "Modified DM metadata");
  const auto* meta = reinterpret_cast<const AVDOVIMetadata*>(side->data);
  require(av_dovi_find_level(meta, 1) && av_dovi_find_level(meta, 2), "Missing L1 or L2");
  double low = 1e30, high = -1e30;
  for (const auto& rgb : pixels) {
    for (double v : rgb) {
      require(std::isfinite(v), "Non-finite RGB");
      low = std::min(low, v);
      high = std::max(high, v);
    }
  }
  require(high > low, "Constant frame");
  std::printf("%lld %d %d %.9g %.9g\n", static_cast<long long>(frame.pts),
              av_dovi_get_color(meta)->scene_refresh_flag, meta->num_ext_blocks, low, high);
  if (config.dv_bl_signal_compatibility_id == 4 && frame.pts == 718000) {
    const auto& p = pixels[247 * frame.width + 672];
    std::printf("672 247 %.9g %.9g %.9g\n", p[0], p[1], p[2]);
  }
  for (int y : {0, 1, 2, 115, 240, 371, 538, 539, 540, 541, 695, 862, 1078, 1079}) {
    for (int x : {0, 1, 2, 223, 472, 761, 958, 959, 960, 961, 1200, 1573, 1918, 1919}) {
      const auto& p = pixels[y * frame.width + x];
      std::printf("%d %d %.9g %.9g %.9g\n", x, y, p[0], p[1], p[2]);
    }
  }
}

int main(int argc, char** argv) {
  require(argc == 2 || (argc == 3 && std::string_view(argv[2]) == "--first-cut"),
          "Expected local MP4 [--first-cut]");
  AVFormatContext* format = nullptr;
  require(avformat_open_input(&format, argv[1], nullptr, nullptr) == 0 &&
          avformat_find_stream_info(format, nullptr) >= 0, "Open failed");
  const AVCodec* codec = nullptr;
  const int stream = av_find_best_stream(format, AVMEDIA_TYPE_VIDEO, -1, -1, &codec, 0);
  require(stream >= 0 && codec->id == AV_CODEC_ID_HEVC, "Expected HEVC");
  const auto* video = format->streams[stream];
  require(video->time_base.num == 1 && video->time_base.den == 24000, "Unexpected timescale");
  const auto* par = video->codecpar;
  const auto* side = av_packet_side_data_get(par->coded_side_data, par->nb_coded_side_data,
                                             AV_PKT_DATA_DOVI_CONF);
  require(side && side->size >= sizeof(AVDOVIDecoderConfigurationRecord), "No DV config");
  const auto& config = *reinterpret_cast<const AVDOVIDecoderConfigurationRecord*>(side->data);
  auto* ctx = avcodec_alloc_context3(codec);
  require(ctx && avcodec_parameters_to_context(ctx, par) == 0, "Bad codec parameters");
  ctx->thread_count = 3;
  require(avcodec_open2(ctx, codec, nullptr) == 0, "HEVC decoder unavailable");
  AVFrame* frame = av_frame_alloc();
  AVPacket* packet = av_packet_alloc();
  require(frame && packet, "Allocation failed");
  int n = 0;
  while (n <= (argc == 3 ? 719 : 1070)) {
    require(av_read_frame(format, packet) == 0, "Truncated sample");
    if (packet->stream_index == stream) {
      require(avcodec_send_packet(ctx, packet) == 0, "Bad packet");
      int ret;
      while ((ret = avcodec_receive_frame(ctx, frame)) == 0) {
        require(frame->pts == n * 1000, "Unexpected PTS");
        if (n == 718 || n == 719 || n == 1069 || n == 1070) inspect(config, *frame);
        ++n;
        av_frame_unref(frame);
      }
      require(ret == AVERROR(EAGAIN), "Decode failed");
    }
    av_packet_unref(packet);
  }
  av_packet_free(&packet);
  av_frame_free(&frame);
  avcodec_free_context(&ctx);
  avformat_close_input(&format);
}
