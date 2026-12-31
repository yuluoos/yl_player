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

std::vector<uint8_t> finish(Bits& b) {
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

std::vector<uint8_t> rpu(unsigned length, unsigned target,
                         const std::vector<AVDOVIDmLevel10>& displays = {},
                         unsigned targetLength = 5) {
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
  b.ue(2 + displays.size()); b.align();
  b.ue(2); b.put(254, 8); b.put(2, 16);
  b.ue(length); b.put(8, 8); b.put(target, 8);
  for (unsigned i = 1; i < length; ++i) b.put(0, 8);
  for (const auto& d : displays) {
    b.ue(targetLength); b.put(10, 8); b.put(d.target_display_index, 8);
    b.put(d.target_max_pq, 12); b.put(d.target_min_pq, 12); b.put(d.target_primary_index, 8);
    const auto& p = d.target_display_primaries;
    if (targetLength == 21) {
      for (const auto& point : {p.prim.r, p.prim.g, p.prim.b, p.wp}) {
        b.put(point.x.num, 16); b.put(point.y.num, 16);
      }
    } else {
      for (unsigned i = 5; i < targetLength; ++i) b.put(0, 8);
    }
  }
  return finish(b);
}

void attach(AVFrame* frame, const std::vector<uint8_t>& bytes) {
  av_frame_remove_side_data(frame, AV_FRAME_DATA_DOVI_RPU_BUFFER);
  auto* side = av_frame_new_side_data(frame, AV_FRAME_DATA_DOVI_RPU_BUFFER, bytes.size());
  assert(side);
  std::memcpy(side->data, bytes.data(), bytes.size());
}

void testInheritedTargets(AVFrame* frame, AVDOVIMetadata* meta) {
  auto& version = *av_dovi_get_ext(meta, 0);
  version.level = 254;
  version.l254 = {0, 2};
  auto& target = *av_dovi_get_ext(meta, 1);
  target.level = 10;
  target.l10 = {3, 3079, 7, 0, {}};
  auto& dynamic = *av_dovi_get_ext(meta, 2);
  dynamic.level = 1;
  dynamic.l1 = {1, 3078, 1200};
  meta->num_ext_blocks = 3;

  Bits b;
  b.put(2, 6); b.put(18, 11); b.put(1, 4); b.put(0, 4);
  b.put(1, 1); b.put(0, 1); b.put(0, 2); b.ue(23);
  b.put(1, 2); b.put(0, 1); b.ue(2); b.ue(2); b.ue(4);
  b.put(0, 1); b.put(1, 3); b.put(0, 1); b.put(7, 3);  // compressed, previous mapping
  b.ue(0); b.ue(0); b.ue(0); b.ue(0);
  b.ue(1); b.align();
  b.ue(5); b.put(1, 8); b.put(1, 12); b.put(3078, 12); b.put(1200, 12); b.put(0, 4);
  Bits onlyL1 = b;
  attach(frame, finish(onlyL1));
  const auto inherited = FrameTrims::fromFrame(*frame);
  assert(inherited.status() == TrimStatus::kTargetsOnly);
  const auto d = inherited.displayTarget(3);
  assert(d && d->inherited && !inherited.matchDisplay(d->profile));
  // Even if the decoder omits the illegal static update, reject on raw data.
  b.ue(1); b.align();
  b.ue(5); b.put(10, 8); b.put(3, 8); b.put(3079, 12); b.put(7, 12); b.put(0, 8);
  attach(frame, finish(b));
  const auto bad = FrameTrims::fromFrame(*frame);
  assert(bad.status() == TrimStatus::kInvalid && !bad.displayTarget(3));
}

void testTargets(AVFrame* frame, AVDOVIMetadata* meta) {
  const auto parse = [&] { return FrameTrims::fromFrame(*frame); };
  auto& version = *av_dovi_get_ext(meta, 0);
  version.level = 254;
  version.l254 = {0, 2};
  auto& trim = *av_dovi_get_ext(meta, 1);
  trim.level = 8;
  trim.l8.target_display_index = 3;
  auto& first = *av_dovi_get_ext(meta, 2);
  first.level = 10;
  auto& a = first.l10;
  a = {3, 3079, 7, 0, {}};
  meta->num_ext_blocks = 3;
  assert(parse().status() == TrimStatus::kMissingMetadata);
  for (unsigned primary = 0; primary < 6; ++primary) {
    a.target_primary_index = primary;
    attach(frame, rpu(10, 3, {a}));
    const auto one = parse();
    const auto target = one.displayTarget(3);
    assert(target && !target->inherited && one.matchDisplay(target->profile));
    assert(!one.displayTarget(259) && !one.matchDisplay(target->profile, 259));
    auto other = target->profile;
    ++other.minPq;
    assert(!one.matchDisplay(other, 3));
    other = target->profile;
    --other.maxPq;
    assert(!one.matchDisplay(other, 3));
    other = target->profile;
    ++other.xy[7];
    assert(!one.matchDisplay(other, 3));
  }
  a.target_primary_index = 0;
  auto& second = *av_dovi_get_ext(meta, 3);
  second = first;
  auto& b = second.l10;
  b.target_display_index = 4;
  meta->num_ext_blocks = 4;
  attach(frame, rpu(10, 3, {b, a}));
  const auto ambiguous = parse();
  const auto profile = ambiguous.displayTarget(3).value().profile;
  assert(!ambiguous.matchDisplay(profile));
  assert(ambiguous.matchDisplay(profile, 3) && !ambiguous.matchDisplay(profile, 4));
  b.target_primary_index = 5;  // Same P3 primaries, different white.
  attach(frame, rpu(10, 3, {a, b}));
  const auto separate = parse();
  assert(separate.matchDisplay(profile) && !separate.matchDisplay(profile, 4));
  assert(!separate.matchDisplay(separate.displayTarget(4)->profile));
  const auto rejected = [&](TrimStatus expected) {
    const auto invalid = parse();
    assert(invalid.status() == expected && !invalid.l10Count() && !invalid.l8Count());
    assert(!invalid.matchDisplay(profile, 3));
  };
  b.target_display_index = 3;
  rejected(TrimStatus::kInvalid);
  meta->num_ext_blocks = 3;
  rejected(TrimStatus::kInvalid);  // Extra raw target
  attach(frame, rpu(10, 3, {}));
  rejected(TrimStatus::kInvalid);  // Missing raw target
  attach(frame, rpu(10, 3, {a, a}));
  rejected(TrimStatus::kInvalid);
  attach(frame, rpu(10, 3, {a}, 6));
  rejected(TrimStatus::kUnsupported);
  attach(frame, rpu(10, 3, {a}, 21));
  rejected(TrimStatus::kInvalid);
  attach(frame, rpu(10, 3, {a}));
  ++a.target_min_pq;
  rejected(TrimStatus::kInvalid);
  a.target_min_pq = 3079;
  rejected(TrimStatus::kInvalid);
  a.target_min_pq = 7;
  a.target_max_pq = 4096;
  rejected(TrimStatus::kInvalid);
  a.target_max_pq = 3079;
  a.target_display_index = 1;
  rejected(TrimStatus::kInvalid);
  a.target_display_index = 3;
  a.target_primary_index = 99;
  rejected(TrimStatus::kUnsupported);
  a.target_primary_index = 255;
  auto& p = a.target_display_primaries;
  auto point = [](int x, int y) { return AVCIExy{{x, 32767}, {y, 32767}}; };
  p.prim = {point(20000, 10000), point(9000, 18000), point(4000, 2000)};
  p.wp = point(10248, 10747);
  attach(frame, rpu(10, 3, {a}, 21));
  const auto custom = parse();
  assert(custom.displayTarget(3) && custom.matchDisplay(custom.displayTarget(3)->profile));
  assert(!custom.matchDisplay(profile));
  ++p.wp.x.num;
  rejected(TrimStatus::kInvalid);  // Same index, different wire coordinate
  p.wp = point(31000, 50);
  rejected(TrimStatus::kUnsupported);
  p.wp = point(10248, 10747);
  p.prim.g = p.prim.r;
  rejected(TrimStatus::kUnsupported);
  p.prim.g = point(-1, 18000);
  rejected(TrimStatus::kUnsupported);
  p.prim.g = point(9000, 18000);
  p.prim.g.x.den = 0;
  rejected(TrimStatus::kUnsupported);
  assert(ambiguous.matchDisplay(profile, 3));  // Snapshot survives reuse.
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
  if (argc == 2 && (std::string_view(argv[1]) == "--targets" ||
                    std::string_view(argv[1]) == "--inherited-targets")) {
    if (std::string_view(argv[1]) == "--targets") testTargets(frame, meta);
    else testInheritedTargets(frame, meta);
    av_frame_free(&frame);
    std::puts("Dolby L10 target checks passed");
    return 0;
  }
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
