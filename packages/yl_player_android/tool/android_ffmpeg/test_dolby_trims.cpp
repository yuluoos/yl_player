// Synthetic AVFrame tests. No display, decoder, or licensed media required.
#include "../../android/src/main/cpp/YlDolbyTrims.h"

#include <cassert>
#include <cstdio>
#include <cstring>
#include <string_view>
#include <vector>

extern "C" {
#include <libavutil/mem.h>
}

using namespace yl::dolby;

namespace {
// Build one uncompressed, identity-mapped test RPU. All optional fields
// deliberately have code 0 so the decoded L8 structure alone is ambiguous.
struct Bits {
  std::vector<uint8_t> bytes;
  unsigned used = 0;

  void put(unsigned value, unsigned n) {
    while (n) {
      if (!(used % 8)) bytes.push_back(0);
      bytes.back() |= ((value >> (--n)) & 1) << (7 - used++ % 8);
    }
  }
  void ue(unsigned x) {
    unsigned bits = 0;
    for (unsigned v = x + 1; v; v >>= 1) ++bits;
    put(x + 1, 2 * bits - 1);
  }
  void align() { put(0, (8 - used % 8) % 8); }
};

std::vector<uint8_t> rpu(unsigned length, unsigned target) {
  Bits b;
  b.put(2, 6); b.put(18, 11); b.put(1, 4); b.put(0, 4);
  b.put(1, 1); b.put(0, 1); b.put(0, 2); b.ue(23);
  b.put(1, 2); b.put(0, 1); b.ue(2); b.ue(2); b.ue(4);
  b.put(0, 5); b.put(1, 1); b.put(1, 1); b.put(0, 1);
  b.ue(0); b.ue(0); b.ue(0);
  for (int i = 0; i < 3; ++i) {
    b.ue(0); b.put(0, 10); b.put(1023, 10);
  }
  b.ue(0); b.ue(0);
  for (int i = 0; i < 3; ++i) {
    b.ue(0); b.ue(0); b.put(0, 1);
    b.ue(0); b.put(0, 23); b.ue(1); b.put(0, 23);
  }
  b.ue(0); b.ue(0); b.ue(0);
  for (int i = 0; i < 509; ++i) b.put(0, 1);  // Placeholder color header
  b.ue(0); b.align();
  b.ue(2); b.align();
  b.ue(2); b.put(254, 8); b.put(2, 16);
  b.ue(length); b.put(8, 8); b.put(target, 8);
  for (unsigned i = 1; i < length; ++i) b.put(0, 8);
  b.align();
  uint32_t crc = av_crc(av_crc_get_table(AV_CRC_32_IEEE), UINT32_MAX,
                        b.bytes.data(), b.bytes.size());
  for (int i = 0; i < 4; ++i) b.put(crc >> (8 * i), 8);
  b.put(0x80, 8);
  std::vector<uint8_t> escaped{0x19};
  int zeros = 0;
  for (uint8_t v : b.bytes) {
    if (zeros == 2 && v <= 3) {
      escaped.push_back(3);
      zeros = 0;
    }
    escaped.push_back(v);
    zeros = v == 0 ? zeros + 1 : 0;
  }
  return escaped;
}

void attach(AVFrame* frame, const std::vector<uint8_t>& bytes) {
  av_frame_remove_side_data(frame, AV_FRAME_DATA_DOVI_RPU_BUFFER);
  auto* side = av_frame_new_side_data(frame, AV_FRAME_DATA_DOVI_RPU_BUFFER, bytes.size());
  assert(side);
  std::memcpy(side->data, bytes.data(), bytes.size());
}
}  // namespace

int main(int argc, char** argv) {
  AVFrame* frame = av_frame_alloc();
  assert(frame);
  auto read = [&] { return FrameTrims::fromFrame(*frame); };
  frame->pts = 42;
  if (argc == 1) assert(read().status() == TrimStatus::kMissingMetadata);
  size_t size = 0;
  auto* allocated = av_dovi_metadata_alloc(&size);
  auto* side = av_frame_new_side_data(frame, AV_FRAME_DATA_DOVI_METADATA, size);
  assert(allocated && side);
  std::memcpy(side->data, allocated, size);
  av_free(allocated);
  auto* meta = reinterpret_cast<AVDOVIMetadata*>(side->data);
  if (argc == 1) assert(read().status() == TrimStatus::kAbsent && read().pts() == 42);

  auto& a = *av_dovi_get_ext(meta, 0);
  auto& b = *av_dovi_get_ext(meta, 1);
  auto& c = *av_dovi_get_ext(meta, 2);
  a.level = 2;
  if (argc == 2 && std::string_view(argv[1]) == "--l2") {
    meta->num_ext_blocks = 1;
    auto& v = a.l2;
    while (std::scanf("%hu %hu %hu %hu %hu %hu %hd", &v.target_max_pq, &v.trim_slope,
                      &v.trim_offset, &v.trim_power, &v.trim_chroma_weight,
                      &v.trim_saturation_gain, &v.ms_weight) == 7) {
      const auto t = read().forTargetMaxPq(v.target_max_pq);
      assert(t && t->msWeight);
      const auto p = t->estimatedLiftGainGamma();
      assert(p);
      std::printf("%.17g %.17g %.17g %.12g %.12g %.12g\n", p->lift, p->gain, p->gamma,
                  t->chromaWeight, t->saturationGain, *t->msWeight);
    }
    av_frame_free(&frame);
    return 0;
  }
  a.l2 = {2081, 2048, 2048, 2048, 2048, 4095, -1};
  b.level = 2;
  b.l2 = {3079, 1280, 2816, 3072, 0, 1, 0};
  meta->num_ext_blocks = 2;
  const auto pair = read();
  const auto neutral = pair.forTargetMaxPq(2081);
  assert(neutral && !neutral->msWeight && neutral->slope == 0 &&
         neutral->saturationGain == 2047.0f / 2048);
  const auto values = pair.forTargetMaxPq(3079);
  assert(values && values->msWeight == -1 && values->chromaWeight == -1);
  auto xml = values->estimatedLiftGainGamma();
  assert(xml && xml->lift == 0.375 && xml->gain == 0 && xml->gamma == -0.4);
  assert(!pair.forTargetMaxPq(2080) && !pair.forDisplayIndex(1));
  b.l2.trim_slope = b.l2.trim_offset = 0;
  assert(!read().forTargetMaxPq(3079)->estimatedLiftGainGamma());
  b.l2.ms_weight = -2;
  assert(read().status() == TrimStatus::kInvalid && !read().l2Count());
  b.l2 = a.l2;
  assert(read().status() == TrimStatus::kInvalid);
  b.l2.target_max_pq = 4096;
  assert(read().status() == TrimStatus::kInvalid);

  // Both target identities can have the same number without sharing controls.
  a.l2.target_max_pq = 1;
  b = {};
  b.level = 8;
  b.l8.target_display_index = 1;
  assert(read().status() == TrimStatus::kInvalid);  // No L254
  c.level = 254;
  c.l254 = {0, 2};
  meta->num_ext_blocks = 3;
  assert(read().status() == TrimStatus::kMissingMetadata && !read().l2Count());
  for (unsigned length : {10, 12, 13, 19, 25}) {
    attach(frame, rpu(length, 1));
    const auto trims = read();
    assert(trims.status() == TrimStatus::kReady && trims.pts() == 42);
    const auto selected = trims.forDisplayIndex(1);
    assert(selected && selected->slope == -1 && trims.forTargetMaxPq(1)->slope == 0);
    assert(!trims.forDisplayIndex(257) && !trims.forTargetMaxPq(65537));
    assert(bool(selected->midContrast) == (length >= 12));
    assert(bool(selected->clip) == (length >= 13));
    assert(bool(selected->saturation) == (length >= 19));
    assert(bool(selected->hue) == (length == 25));
    if (selected->midContrast) assert(*selected->midContrast == -1);
    if (selected->clip) assert(*selected->clip == -1);
    if (selected->saturation) for (float v : *selected->saturation) assert(v == -1);
    if (selected->hue) for (float v : *selected->hue) assert(v == -1);
  }
  b.l8.hue_vector_field[0] = 1;
  assert(read().status() == TrimStatus::kInvalid && !read().l2Count());
  b.l8.hue_vector_field[0] = 0;
  b.l8.ms_weight = 4096;
  assert(read().status() == TrimStatus::kInvalid);
  b.l8.ms_weight = 0;
  *av_dovi_get_ext(meta, 3) = b;
  meta->num_ext_blocks = 4;
  assert(read().status() == TrimStatus::kInvalid);
  meta->num_ext_blocks = 3;
  attach(frame, rpu(12, 2));
  assert(read().status() == TrimStatus::kInvalid);
  attach(frame, rpu(11, 1));
  assert(read().status() == TrimStatus::kUnsupported);
  auto broken = rpu(25, 1);
  broken[4] ^= 1;
  attach(frame, broken);
  assert(read().status() == TrimStatus::kInvalid);
  auto* raw = av_frame_get_side_data(frame, AV_FRAME_DATA_DOVI_RPU_BUFFER);
  while (raw->size) {
    --raw->size;
    assert(read().status() != TrimStatus::kReady);
  }
  frame->pts = 43;
  meta->num_ext_blocks = 0;
  const auto empty = read();
  assert(empty.status() == TrimStatus::kAbsent && empty.pts() == 43);
  assert(!empty.forDisplayIndex(1) && !empty.forTargetMaxPq(1));
  assert(pair.pts() == 42 && pair.forTargetMaxPq(2081));
  frame->pts = AV_NOPTS_VALUE;
  assert(read().status() == TrimStatus::kInvalid);
  av_frame_free(&frame);
  std::puts("Dolby trim control checks passed");
}
