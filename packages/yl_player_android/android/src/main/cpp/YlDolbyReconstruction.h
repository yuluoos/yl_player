#pragma once

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>

extern "C" {
#include <libavutil/dovi_meta.h>
#include <libavutil/frame.h>
}

// Offline single-layer reconstruction. Input is an FFmpeg-owned decoded frame,
// not packet side data. A successful result still needs display management
// using the original frame's DM blocks (including trims). Never present as-is.
namespace yl::dolby {

using Linear2020 = std::array<float, 3>;  // Source linear RGB, 1.0 = 100 cd/m².
enum class Status { kReconstructed, kMissingMetadata, kInvalid, kUnsupported };

namespace detail {
using Triple = std::array<double, 3>;

struct Matrix {
  double values[9];

  bool load(const AVRational* src) {
    for (int i = 0; i < 9; ++i) {
      if (src[i].den <= 0) return false;
      values[i] = av_q2d(src[i]);
    }
    return true;
  }

  Triple apply(const Triple& v) const {
    Triple result{};
    for (int i = 0; i < 3; ++i)
      for (int j = 0; j < 3; ++j) result[i] += values[i * 3 + j] * v[j];
    return result;
  }
};

inline double reshape(const AVDOVIReshapingCurve& curve, int channel,
                      const Triple& signal, double scale) {
  int piece = 0;
  const double x = signal[channel];
  while (piece + 2 < curve.num_pivots && x * 1024 >= curve.pivots[piece + 1]) ++piece;
  double value;
  if (curve.mapping_idc[piece] == AV_DOVI_MAPPING_POLYNOMIAL) {
    const auto& p = curve.poly_coef[piece];
    const double quadratic = curve.poly_order[piece] == 2 ? p[2] : 0;
    value = p[0] + x * (p[1] + x * quadratic);
  } else {
    const auto& [a, b, c] = signal;
    const double terms[] = {a, b, c, a * b, a * c, b * c, a * b * c};
    value = curve.mmr_constant[piece];
    for (int i = 0; i < 7; ++i) {
      double sum = 0;
      for (int j = curve.mmr_order[piece] - 1; j >= 0; --j)
        sum = terms[i] * (sum + curve.mmr_coef[piece][j][i]);
      value += sum;
    }
  }
  return std::clamp(value * scale, 0.0, 1.0);
}

struct Transform {
  Triple offsets;
  Matrix nonlinear, linear;
  double scale;

  Status prepare(const AVDOVIDecoderConfigurationRecord& config,
                 const AVDOVIRpuDataHeader& h, const AVDOVIDataMapping& m,
                 const AVDOVIColorMetadata& color) {
    const bool ipt = config.dv_profile == 5 && config.dv_bl_signal_compatibility_id == 0;
    const bool compatible = config.dv_profile == 8 &&
        (config.dv_bl_signal_compatibility_id == 1 || config.dv_bl_signal_compatibility_id == 4);
    if ((!ipt && !compatible) || config.dv_version_major != 1 || config.dv_version_minor != 0 ||
        config.dv_md_compression != AV_DOVI_COMPRESSION_NONE || !config.bl_present_flag ||
        !config.rpu_present_flag || config.el_present_flag || !h.disable_residual_flag ||
        m.nlq_method_idc != AV_DOVI_NLQ_NONE || h.rpu_type != 2 || h.rpu_format != 18 ||
        h.vdr_rpu_profile != (ipt ? 0 : 1) || h.bl_video_full_range_flag != (ipt ? 1 : 0) ||
        h.vdr_rpu_normalized_idc != 1 || h.bl_bit_depth != 10 || h.vdr_bit_depth != 12 ||
        h.chroma_resampling_explicit_filter_flag || h.spatial_resampling_filter_flag ||
        h.el_spatial_resampling_filter_flag || h.ext_mapping_idc_0_4 || h.ext_mapping_idc_5_7 ||
        m.mapping_color_space || m.mapping_chroma_format_idc ||
        m.num_x_partitions != 1 || m.num_y_partitions != 1 ||
        color.signal_eotf != 65535 || color.signal_eotf_param0 || color.signal_eotf_param1 ||
        color.signal_eotf_param2 || color.signal_bit_depth != 12 || color.signal_chroma_format ||
        color.signal_full_range_flag != 1 || color.signal_color_space != (ipt ? 2 : 0))
      return Status::kUnsupported;
    if (h.coef_log2_denom > 32 || !nonlinear.load(color.ycc_to_rgb_matrix) ||
        !linear.load(color.rgb_to_lms_matrix)) return Status::kInvalid;
    scale = std::ldexp(1.0, -h.coef_log2_denom);
    for (int c = 0; c < 3; ++c) {
      const auto& offset = color.ycc_to_rgb_offset[c];
      if (offset.den <= 0) return Status::kInvalid;
      offsets[c] = av_q2d(offset);
      const auto& curve = m.curves[c];
      if (curve.num_pivots < 2 || curve.num_pivots > AV_DOVI_MAX_PIECES + 1)
        return Status::kInvalid;
      for (int i = 0; i + 1 < curve.num_pivots; ++i) {
        if (curve.pivots[i + 1] > 1023 || curve.pivots[i] >= curve.pivots[i + 1])
          return Status::kInvalid;
        if (curve.mapping_idc[i] == AV_DOVI_MAPPING_POLYNOMIAL) {
          if (curve.poly_order[i] < 1 || curve.poly_order[i] > 2) return Status::kInvalid;
        } else if (curve.mapping_idc[i] == AV_DOVI_MAPPING_MMR) {
          if (curve.mmr_order[i] < 1 || curve.mmr_order[i] > 3) return Status::kInvalid;
        } else {
          return Status::kUnsupported;
        }
      }
    }
    return Status::kReconstructed;
  }

  Linear2020 pixel(const AVDOVIDataMapping& m, Triple signal) const {
    // BT.2020-referred HPE LMS inverse, as used by libplacebo's DV transform.
    static constexpr Matrix toRgb{{
        3.064396767855625, -2.165961226711146, 0.1015574148869036,
        -0.6561313054026155, 1.785569412983412, -0.1294395103014704,
        0.01736063350053849, -0.04724453156453994, 1.0298894699757705}};
    // Compression can move a code beyond its signalled endpoints. Bound
    // all three inputs before evaluating any curve, including MMR cross terms.
    for (int c = 0; c < 3; ++c) {
      const auto& curve = m.curves[c];
      signal[c] = std::clamp(signal[c], curve.pivots[0] / 1024.0,
                             curve.pivots[curve.num_pivots - 1] / 1024.0);
    }
    Triple adjusted;
    for (int c = 0; c < 3; ++c)
      adjusted[c] = reshape(m.curves[c], c, signal, scale) - offsets[c];
    Triple pq = nonlinear.apply(adjusted);
    for (double& v : pq) {
      const double p = std::pow(std::clamp(v, 0.0, 1.0), 32.0 / 2523.0);
      v = std::pow(std::max(p - 3424.0 / 4096, 0.0) / (2413.0 / 128 - (2392.0 / 128) * p),
                   16384.0 / 2610);
    }
    const Triple rgb = toRgb.apply(linear.apply(pq));
    // Preserve negative and out-of-gamut values for the subsequent target transform.
    return {float(rgb[0] * 100), float(rgb[1] * 100), float(rgb[2] * 100)};
  }
};

template <typename T>
inline bool fits(size_t offset, size_t size) {
  return offset >= sizeof(AVDOVIMetadata) && offset % alignof(T) == 0 &&
         offset <= size && sizeof(T) <= size - offset;
}

inline bool validLayout(const AVDOVIMetadata& meta, size_t size) {
  if (!fits<AVDOVIRpuDataHeader>(meta.header_offset, size) ||
      !fits<AVDOVIDataMapping>(meta.mapping_offset, size) ||
      !fits<AVDOVIColorMetadata>(meta.color_offset, size) ||
      meta.num_ext_blocks < 0 || meta.num_ext_blocks > AV_DOVI_MAX_EXT_BLOCKS)
    return false;
  if (!meta.num_ext_blocks) return true;
  return fits<AVDOVIDmData>(meta.ext_block_offset, size) &&
         meta.ext_block_size >= sizeof(AVDOVIDmData) &&
         meta.ext_block_size % alignof(AVDOVIDmData) == 0 &&
         size_t(meta.num_ext_blocks) <= (size - meta.ext_block_offset) / meta.ext_block_size;
}

struct Plane {
  const uint8_t* data;
  int stride;
  int width, height;

  bool bind(const AVFrame& frame, int i) {
    width = frame.width >> (i != 0);
    height = frame.height >> (i != 0);
    data = frame.data[i];
    stride = frame.linesize[i];
    if (!data || stride < width * 2) return false;
    const AVBufferRef* buffer = av_frame_get_plane_buffer(&frame, i);
    if (!buffer) return false;
    const uintptr_t offset = uintptr_t(data) - uintptr_t(buffer->data);
    return offset <= buffer->size &&
           uint64_t(height - 1) * stride + width * 2 <= buffer->size - offset;
  }

  double at(int x, int y) const {
    const uint8_t* p = data + size_t(y) * stride + 2 * x;
    return (p[0] + 256 * p[1]) / 1024.0;
  }

  // Chroma is co-sited horizontally. LEFT lies half a luma row below TOPLEFT.
  double chroma(int x, int y, bool left) const {
    const int x0 = x / 2, x1 = std::min(x0 + 1, width - 1);
    const int row = std::max(0, 2 * y - int(left));
    const int y0 = row / 4, y1 = std::min(y0 + 1, height - 1);
    const auto horizontal = [&](int r) {
      return x % 2 ? (at(x0, r) + at(x1, r)) * 0.5 : at(x0, r);
    };
    const double fraction = (row % 4) * 0.25;
    return (1 - fraction) * horizontal(y0) + fraction * horizontal(y1);
  }
};
}  // namespace detail

// Output is caller-owned, tightly packed and disjoint from frame. Keep the
// original AVFrame alive with this output for subsequent DM and PTS matching.
inline Status reconstruct(const AVDOVIDecoderConfigurationRecord& config, const AVFrame& frame,
                          Linear2020* output, size_t pixels) {
  if (frame.format != AV_PIX_FMT_YUV420P10LE ||
      (frame.chroma_location != AVCHROMA_LOC_LEFT && frame.chroma_location != AVCHROMA_LOC_TOPLEFT) ||
      frame.width > 8192 || frame.height > 8192 || frame.width % 2 || frame.height % 2)
    return Status::kUnsupported;
  if (!output || frame.width <= 0 || frame.height <= 0 ||
      pixels < size_t(frame.width) * frame.height) return Status::kInvalid;
  const auto* side = av_frame_get_side_data(&frame, AV_FRAME_DATA_DOVI_METADATA);
  if (!side) return Status::kMissingMetadata;
  if (!side->data || side->size < sizeof(AVDOVIMetadata) ||
      uintptr_t(side->data) % alignof(AVDOVIMetadata)) return Status::kInvalid;
  const auto* meta = reinterpret_cast<const AVDOVIMetadata*>(side->data);
  if (!detail::validLayout(*meta, side->size)) return Status::kInvalid;
  const auto& mapping = *av_dovi_get_mapping(meta);
  detail::Transform transform;
  const auto status = transform.prepare(config, *av_dovi_get_header(meta), mapping,
                                        *av_dovi_get_color(meta));
  if (status != Status::kReconstructed) return status;
  detail::Plane planes[3];
  for (int i = 0; i < 3; ++i)
    if (!planes[i].bind(frame, i)) return Status::kInvalid;

  const bool left = frame.chroma_location == AVCHROMA_LOC_LEFT;
  for (int y = 0; y < frame.height; ++y) {
    for (int x = 0; x < frame.width; ++x) {
      const detail::Triple signal{planes[0].at(x, y), planes[1].chroma(x, y, left),
                                  planes[2].chroma(x, y, left)};
      output[y * frame.width + x] = transform.pixel(mapping, signal);
    }
  }
  return Status::kReconstructed;
}

}  // namespace yl::dolby
