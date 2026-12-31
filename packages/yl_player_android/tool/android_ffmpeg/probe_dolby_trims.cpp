// Numeric trim probe. Use only with local, pinned test media.
#include "../../android/src/main/cpp/YlDolbyTrims.h"

#include <cstdio>
#include <cstdlib>
#include <vector>

extern "C" {
#include <libavcodec/avcodec.h>
#include <libavformat/avformat.h>
}

using namespace yl::dolby;

static void check(bool condition, const char* message) {
  if (!condition) {
    std::fprintf(stderr, "%s\n", message);
    std::exit(1);
  }
}

static void emit(int64_t pts, unsigned level, unsigned key, const TrimControls& t) {
  std::printf("%lld %u %u", static_cast<long long>(pts), level, key);
  for (float v : {t.slope, t.offset, t.power, t.chromaWeight, t.saturationGain})
    std::printf(" %.12g", v);
  if (t.msWeight) std::printf(" %.12g", *t.msWeight);
  else std::printf(" none");
  if (t.midContrast) std::printf(" %.12g", *t.midContrast);
  if (t.clip) std::printf(" %.12g", *t.clip);
  if (t.saturation) for (auto v : *t.saturation) std::printf(" %.12g", v);
  if (t.hue) for (auto v : *t.hue) std::printf(" %.12g", v);
  std::puts("");
}

static void inspect(const AVFrame& frame, const AVCodecParameters& par, bool sol) {
  const auto trims = FrameTrims::fromFrame(frame);
  if (trims.status() == TrimStatus::kAbsent) {
    check(!trims.l2Count() && !trims.l8Count(), "Stale trim");
    std::printf("%lld absent\n", static_cast<long long>(frame.pts));
    return;
  }
  if (trims.status() != TrimStatus::kReady || trims.pts() != frame.pts) {
    std::fprintf(stderr, "Invalid trim at PTS %lld, status %d\n",
                 static_cast<long long>(frame.pts), int(trims.status()));
    std::exit(1);
  }
  if (sol && frame.pts == 24000) {
    const auto* cfg = av_packet_side_data_get(par.coded_side_data, par.nb_coded_side_data,
                                              AV_PKT_DATA_DOVI_CONF);
    check(cfg && cfg->size >= sizeof(AVDOVIDecoderConfigurationRecord), "Missing config");
    const auto& config = *reinterpret_cast<const AVDOVIDecoderConfigurationRecord*>(cfg->data);
    check(frame.width == 1920 && frame.height == 1080, "Unexpected size");
    std::vector<Linear2020> pixels(frame.width * frame.height);
    check(reconstruct(config, frame, pixels.data(), pixels.size()) == Status::kReconstructed &&
          trims.forTargetMaxPq(2081) && trims.pts() == frame.pts, "Unpaired reconstruction");
  }
  unsigned emitted = 0;
  for (unsigned pq = 0; pq <= 4095; ++pq) {
    if (const auto t = trims.forTargetMaxPq(pq)) {
      emit(frame.pts, 2, pq, *t);
      ++emitted;
    }
  }
  for (unsigned index = 0; index <= 255; ++index) {
    if (const auto t = trims.forDisplayIndex(index)) {
      emit(frame.pts, 8, index, *t);
      ++emitted;
    }
  }
  check(emitted == trims.l2Count() + trims.l8Count(), "Wrong target count");
}

int main(int argc, char** argv) {
  check(argc == 2, "Expected one MP4 file");
  AVFormatContext* format = nullptr;
  AVDictionary* options = nullptr;
  av_dict_set(&options, "protocol_whitelist", "file", 0);
  check(avformat_open_input(&format, argv[1], av_find_input_format("mov"), &options) == 0 &&
        avformat_find_stream_info(format, nullptr) >= 0 && format->nb_streams == 1, "Open failed");
  av_dict_free(&options);
  const auto& par = *format->streams[0]->codecpar;
  const bool sol = par.width == 1920;
  const int limit = sol ? 121 : 12;
  const auto* decoder = avcodec_find_decoder(AV_CODEC_ID_HEVC);
  auto* ctx = avcodec_alloc_context3(decoder);
  check(par.codec_id == AV_CODEC_ID_HEVC && ctx && avcodec_parameters_to_context(ctx, &par) == 0,
        "Missing HEVC");
  ctx->thread_count = 2;
  ctx->err_recognition = AV_EF_CRCCHECK | AV_EF_EXPLODE;
  check(avcodec_open2(ctx, decoder, nullptr) == 0, "Cannot open decoder");
  auto* packet = av_packet_alloc();
  auto* frame = av_frame_alloc();
  check(packet && frame, "Allocation failed");
  int count = 0;
  while (count < limit) {
    const int result = av_read_frame(format, packet);
    const bool eof = result == AVERROR_EOF;
    check(result == 0 || eof, "Read error");
    check(avcodec_send_packet(ctx, eof ? nullptr : packet) == 0, "Bad packet");
    av_packet_unref(packet);
    while (count < limit) {
      const int ret = avcodec_receive_frame(ctx, frame);
      if (ret == AVERROR(EAGAIN) && !eof) break;
      check(ret == 0, "Bad frame or unexpected EOF");
      inspect(*frame, par, sol);
      av_frame_unref(frame);
      ++count;
    }
  }
  av_frame_free(&frame);
  av_packet_free(&packet);
  avcodec_free_context(&ctx);
  avformat_close_input(&format);
}
