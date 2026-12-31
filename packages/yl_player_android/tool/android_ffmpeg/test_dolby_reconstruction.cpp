// Synthetic 4x4 fixtures, no media or device needed.
#include "../../android/src/main/cpp/YlDolbyReconstruction.h"

#include <cassert>
#include <cstring>

extern "C" {
#include <libavutil/mem.h>
}

using namespace yl::dolby;

int main() {
  AVFrame* f = av_frame_alloc();
  assert(f);
  f->format = AV_PIX_FMT_YUV420P10LE;
  f->width = f->height = 4;
  f->chroma_location = AVCHROMA_LOC_TOPLEFT;
  assert(av_frame_get_buffer(f, 32) == 0);
  for (int i = 0; i < 3; ++i) {
    for (int y = 0; y < (i ? 2 : 4); ++y) {
      auto* row = reinterpret_cast<uint16_t*>(f->data[i] + y * f->linesize[i]);
      std::fill_n(row, i ? 2 : 4, 512);
    }
  }
  detail::Plane test{};
  assert(test.bind(*f, 1));
  f->data[1][0] = 128;
  assert(test.chroma(1, 1, true) == 560.0 / 1024);
  assert(test.chroma(1, 1, false) == 544.0 / 1024);
  assert(test.chroma(0, 0, true) == 640.0 / 1024);
  assert(test.chroma(3, 3, false) == 0.5);
  f->data[1][0] = 0;

  AVDOVIDecoderConfigurationRecord cfg{};
  cfg.dv_version_major = cfg.bl_present_flag = cfg.rpu_present_flag = 1;
  cfg.dv_profile = 5;
  Linear2020 out[16]{};
  auto run = [&]() { return reconstruct(cfg, *f, out, 16); };
  assert(run() == Status::kMissingMetadata);

  size_t bytes = 0;
  auto* meta = av_dovi_metadata_alloc(&bytes);
  assert(meta);
  auto* side = av_frame_new_side_data(f, AV_FRAME_DATA_DOVI_METADATA, bytes);
  assert(side);
  std::memcpy(side->data, meta, bytes);
  av_free(meta);
  meta = reinterpret_cast<AVDOVIMetadata*>(side->data);
  auto& h = *av_dovi_get_header(meta);
  h.rpu_type = 2;
  h.rpu_format = 18;
  h.disable_residual_flag = h.bl_video_full_range_flag = h.vdr_rpu_normalized_idc = 1;
  h.bl_bit_depth = 10;
  h.vdr_bit_depth = 12;
  h.coef_log2_denom = 23;
  auto& m = *av_dovi_get_mapping(meta);
  m.nlq_method_idc = AV_DOVI_NLQ_NONE;
  m.num_x_partitions = m.num_y_partitions = 1;
  auto& color = *av_dovi_get_color(meta);
  color.signal_eotf = 65535;
  color.signal_bit_depth = 12;
  color.signal_full_range_flag = 1;
  color.signal_color_space = 2;
  for (int i = 0; i < 9; ++i) {
    color.ycc_to_rgb_matrix[i] = color.rgb_to_lms_matrix[i] = {int(i % 4 == 0), 1};
  }
  constexpr int unit = 1 << 23;
  for (int i = 0; i < 3; ++i) {
    color.ycc_to_rgb_offset[i] = {0, 1};
    auto& c = m.curves[i];
    c.num_pivots = 2;
    c.pivots[1] = 1023;
    c.poly_order[0] = 1;
    c.poly_coef[0][1] = unit;
    c.poly_coef[0][2] = unit;  // Unused tail of the previous mapping must be ignored.
  }
  assert(run() == Status::kReconstructed);
  // PQ 0.5 = 92.2457 cd/m². This also catches 512/1023 instead of 512/1024.
  for (const auto& rgb : out)
    for (float v : rgb) assert(std::abs(v - 0.922457) < 0.0001);

  auto& luma = m.curves[0];
  luma.num_pivots = 3;
  luma.pivots[1] = 512;
  luma.pivots[2] = 1023;
  luma.poly_order[1] = 2;
  luma.poly_coef[1][2] = unit;
  assert(detail::reshape(luma, 0, {0.5, 0, 0}, 1.0 / unit) == 0.25);
  assert(detail::reshape(luma, 0, {0.25, 0, 0}, 1.0 / unit) == 0.25);
  auto& cb = m.curves[1];
  cb.mapping_idc[0] = AV_DOVI_MAPPING_MMR;
  cb.mmr_order[0] = 3;
  cb.mmr_constant[0] = -unit / 8;
  cb.mmr_coef[0][0][3] = unit;
  cb.mmr_coef[0][1][4] = unit;
  cb.mmr_coef[0][2][6] = unit;
  assert(detail::reshape(cb, 1, {0.5, 0.5, 0.25}, 1.0 / unit) ==
         0.125 + 0.015625 + 1.0 / 4096);
  // Clamping only the polynomial would leave MMR dependent on out-of-range Y.
  luma.pivots[2] = 768;
  auto& y = *reinterpret_cast<uint16_t*>(f->data[0]);
  y = 768;
  assert(run() == Status::kReconstructed);
  const auto boundary = out[0];
  y = 979;
  assert(run() == Status::kReconstructed && out[0] == boundary);
  luma.pivots[0] = 256;
  y = 256;
  assert(run() == Status::kReconstructed);
  const auto floor = out[0];
  y = 0;
  assert(run() == Status::kReconstructed && out[0] == floor && floor != boundary);

  // Unsupported inputs and malformed metadata must fail before writing output.
  out[0] = {-1, -2, -3};
  cfg.dv_profile = 7;
  assert(run() == Status::kUnsupported);
  cfg.dv_profile = 5;
  cfg.el_present_flag = 1;
  assert(run() == Status::kUnsupported);
  cfg.el_present_flag = 0;
  h.disable_residual_flag = 0;
  assert(run() == Status::kUnsupported);
  h.disable_residual_flag = 1;
  cfg.dv_md_compression = AV_DOVI_COMPRESSION_LIMITED;
  assert(run() == Status::kUnsupported);
  cfg.dv_md_compression = AV_DOVI_COMPRESSION_NONE;
  f->chroma_location = AVCHROMA_LOC_UNSPECIFIED;
  assert(run() == Status::kUnsupported);
  f->chroma_location = AVCHROMA_LOC_LEFT;
  assert(reconstruct(cfg, *f, out, 15) == Status::kInvalid);
  cb.mmr_order[0] = 4;
  assert(run() == Status::kInvalid);
  cb.mmr_order[0] = 3;
  luma.pivots[1] = luma.pivots[0];
  assert(run() == Status::kInvalid);
  luma.pivots[1] = 512;
  color.ycc_to_rgb_offset[0].den = 0;
  assert(run() == Status::kInvalid);
  color.ycc_to_rgb_offset[0].den = 1;
  const int stride = f->linesize[2];
  f->linesize[2] = 1;
  assert(run() == Status::kInvalid);
  f->linesize[2] = stride;
  meta->num_ext_blocks = AV_DOVI_MAX_EXT_BLOCKS + 1;
  assert(run() == Status::kInvalid);
  meta->num_ext_blocks = 1;
  meta->ext_block_size = 0;
  assert(run() == Status::kInvalid);
  meta->num_ext_blocks = 0;
  meta->mapping_offset = SIZE_MAX;
  assert(run() == Status::kInvalid);
  assert((out[0] == Linear2020{-1, -2, -3}));
  av_frame_free(&f);
}
