#pragma once

#include "YlDolbyReconstruction.h"
#include "YlDolbyTargets.h"

#include <optional>

extern "C" {
#include <libavutil/crc.h>
}

namespace yl::dolby {

// Centered control codes, not gains or exponents to apply directly to RGB.
// Powers of two make the conversion lossless.
struct TrimControls {
  using Vector = std::array<float, 6>;
  float slope, offset, power, chromaWeight, saturationGain;
  std::optional<float> msWeight;  // L2 code -1 has no numeric weight.
  std::optional<float> midContrast, clip;
  std::optional<Vector> saturation, hue;

  struct LiftGainGamma {
    double lift, gain, gamma;
  };

  // Invert dovi_tool's XML encoding using the centers of the quantized
  // intervals. These estimates cannot recover clipping or rounding losses.
  std::optional<LiftGainGamma> estimatedLiftGainGamma() const {
    const double gain = double(slope) + offset;
    if (gain <= -2.0) return std::nullopt;
    return LiftGainGamma{offset / (1 + gain / 2), gain, -power / (1 + power / 2.0)};
  }
};

enum class TrimStatus { kReady, kAbsent, kMissingMetadata, kUnsupported, kInvalid, kTargetsOnly };

struct DisplayMatch {
  DisplayTarget target;
  TrimControls controls;
};

namespace detail {

template <typename Block>
inline bool validCommon(const Block& b) {
  return b.trim_slope <= 4095 && b.trim_offset <= 4095 && b.trim_power <= 4095 &&
         b.trim_chroma_weight <= 4095 && b.trim_saturation_gain <= 4095 && b.ms_weight <= 4095;
}

inline float centered(int code) { return (code - 2048) / 2048.0f; }

template <typename Block>
inline TrimControls commonControls(const Block& b) {
  TrimControls t{};
  t.slope = centered(b.trim_slope);
  t.offset = centered(b.trim_offset);
  t.power = centered(b.trim_power);
  t.chromaWeight = centered(b.trim_chroma_weight);
  t.saturationGain = centered(b.trim_saturation_gain);
  if (int(b.ms_weight) != -1) t.msWeight = centered(b.ms_weight);
  return t;
}

inline TrimControls::Vector vectorControls(const uint8_t (&codes)[6]) {
  TrimControls::Vector result{};
  for (int i = 0; i < 6; ++i) result[i] = (int(codes[i]) - 128) / 128.0f;
  return result;
}

struct L8Block {
  AVDOVIDmLevel8 codes{};
  unsigned length = 0;

  TrimControls controls() const {
    auto t = commonControls(codes);
    if (length >= 12) t.midContrast = centered(codes.target_mid_contrast);
    if (length >= 13) t.clip = centered(codes.clip_trim);
    if (length >= 19) t.saturation = vectorControls(codes.saturation_vector_field);
    if (length == 25) t.hue = vectorControls(codes.hue_vector_field);
    return t;
  }
};

// FFmpeg's AVDOVIDmLevel8 has no wire length. Missing fields are zero-filled,
// indistinguishable from explicit zeroes. Read the length from the same HEVC
// frame's RPU, bounded to the single-layer syntax used by the offline probe.
// Never search for a bit pattern or guess a layout from the field values.
class TrimRpu {
 public:
  TrimStatus load(const AVFrameSideData* raw) {
    if (!raw) return TrimStatus::kMissingMetadata;
    if (!raw->data || raw->size < 7 || raw->data[0] != 0x19) return TrimStatus::kInvalid;
    if (raw->size > sizeof(bytes_) + 1) return TrimStatus::kUnsupported;
    size_t n = 0;
    int zeros = 0;
    for (size_t i = 1; i < raw->size; ++i) {
      const uint8_t b = raw->data[i];
      if (zeros == 2 && b == 3) {
        if (i + 1 >= raw->size || raw->data[i + 1] > 3) return TrimStatus::kInvalid;
        zeros = 0;
        continue;
      }
      bytes_[n++] = b;
      zeros = b == 0 ? zeros + 1 : 0;
    }
    while (n && bytes_[n - 1] == 0) --n;
    if (n < 6 || bytes_[n - 1] != 0x80 ||
        av_crc(av_crc_get_table(AV_CRC_32_IEEE), UINT32_MAX, bytes_, n - 1) != 0)
      return TrimStatus::kInvalid;
    end_ = (n - 5) * 8;  // CRC and terminator are not payload.
    return TrimStatus::kReady;
  }

  TrimStatus verify(L8Block* entries, unsigned count, DisplayTarget* targets, unsigned numTargets) {
    // Follow FFmpeg dovi_rpudec.c through the header, mapping and DM header.
    if (read(6) != 2 || read(11) != 18 || read(4) > 1 || read(4) != 0 ||
        !read(1) || read(1) || read(2) != 0) return TrimStatus::kUnsupported;
    const unsigned denom = ue();
    if (denom > 32 || read(2) != 1) return TrimStatus::kUnsupported;
    skip(1);  // BL range
    if (ue() != 2 || ue() != 2 || ue() != 4 || read(1)) return TrimStatus::kUnsupported;
    const unsigned compression = read(3);
    if (compression > 1 || read(1) || !read(1) || !read(1)) return TrimStatus::kUnsupported;
    const bool previousMapping = read(1);
    if (ue() > 15) return TrimStatus::kInvalid;
    if (!previousMapping && !skipMapping(denom)) return TrimStatus::kUnsupported;
    const unsigned id = ue();
    if (id > 15 || ue() != id) return TrimStatus::kInvalid;
    ue();  // scene refresh
    if (!compression) skip(9 * 16 + 3 * 32 + 9 * 16 + 3 * 16 + 32 + 5 + 3 * 2 + 2 * 12 + 10);
    unsigned found = 0, seenTargets = 0;
    for (int group = 1; group <= 2; ++group) {
      // Compressed frames may inherit L10 without transmitting a second
      // extension group. Only byte alignment can remain after the first.
      if (group == 2 && compression && end_ - pos_ < 8) break;
      const unsigned blocks = ue();
      if (!ok_ || blocks > AV_DOVI_MAX_EXT_BLOCKS || !align()) return TrimStatus::kInvalid;
      for (unsigned i = 0; i < blocks; ++i) {
        const unsigned length = ue();
        const unsigned level = read(8);
        if (!ok_ || !length || length > (end_ - pos_) / 8) return TrimStatus::kInvalid;
        if (level == 10) {
          if (group != 2 || compression) return TrimStatus::kInvalid;
          if (length != 5 && length != 21) return TrimStatus::kUnsupported;
          const unsigned index = read(8);
          unsigned j = 0;
          while (j < numTargets && targets[j].index != index) ++j;
          if (j == numTargets || (seenTargets & (1u << j))) return TrimStatus::kInvalid;
          const auto& t = targets[j];
          if (read(12) != t.profile.maxPq || read(12) != t.profile.minPq ||
              read(8) != t.primaryIndex || (length == 21) != (t.primaryIndex == 255))
            return TrimStatus::kInvalid;
          if (length == 21) {
            for (int code : t.profile.xy)
              if (read(16) != unsigned(code)) return TrimStatus::kInvalid;
          }
          seenTargets |= 1u << j;
          continue;
        }
        if (level != 8) {
          skip(length * 8);
          continue;
        }
        if (group != 2) return TrimStatus::kInvalid;
        if (length != 10 && length != 12 && length != 13 && length != 19 && length != 25)
          return TrimStatus::kUnsupported;
        const unsigned index = read(8);
        unsigned j = 0;
        while (j < count && entries[j].codes.target_display_index != index) ++j;
        if (j == count || entries[j].length || !matches(entries[j].codes, length))
          return TrimStatus::kInvalid;
        entries[j].length = length;
        ++found;
      }
    }
    if (found != count || !align() || pos_ != end_) return TrimStatus::kInvalid;
    // Full records replace the entire static set. Compressed records carry
    // no L10 on the wire. Use the decoder's snapshot, never the previous PTS.
    if (!compression && seenTargets != (1u << numTargets) - 1) return TrimStatus::kInvalid;
    for (unsigned j = 0; j < numTargets; ++j) targets[j].inherited = compression != 0;
    return TrimStatus::kReady;
  }

 private:
  uint8_t bytes_[4096];
  size_t pos_ = 0, end_ = 0;
  bool ok_ = true;

  void skip(unsigned n) {
    if (n > end_ - pos_) ok_ = false;
    else pos_ += n;
  }

  unsigned read(unsigned n) {
    if (!ok_ || n > end_ - pos_) {
      ok_ = false;
      return 0;
    }
    unsigned value = 0;
    for (unsigned i = 0; i < n; ++i, ++pos_)
      value = 2 * value + ((bytes_[pos_ / 8] >> (7 - pos_ % 8)) & 1);
    return value;
  }

  unsigned ue() {
    unsigned zeros = 0;
    while (ok_ && !read(1)) {
      if (++zeros > 31) ok_ = false;
    }
    return ok_ ? (1u << zeros) - 1 + read(zeros) : 0;
  }

  bool align() { return read((8 - pos_ % 8) % 8) == 0 && ok_; }

  bool skipMapping(unsigned denom) {
    if (ue() || ue()) return false;
    unsigned pieces[3];
    for (auto& n : pieces) {
      const unsigned extra = ue();
      if (extra > 7) return false;
      n = extra + 1;
      skip(10 * (n + 1));
    }
    if (ue() || ue()) return false;  // only one spatial partition
    for (unsigned n : pieces) {
      for (unsigned i = 0; i < n; ++i) {
        const unsigned method = ue();
        unsigned coefficients;
        if (method == 0) {
          const unsigned quadratic = ue();
          if (quadratic > 1 || (!quadratic && read(1))) return false;
          coefficients = 2 + quadratic;
        } else if (method == 1) {
          const unsigned order = read(2) + 1;
          if (order > 3) return false;
          coefficients = 1 + order * 7;
        } else {
          return false;
        }
        for (unsigned j = 0; j < coefficients; ++j) {
          ue();  // signed Exp-Golomb uses the same number of bits
          skip(denom);
        }
        if (!ok_) return false;
      }
    }
    return ok_;
  }

  bool matches(const AVDOVIDmLevel8& b, unsigned length) {
    if (read(12) != b.trim_slope || read(12) != b.trim_offset || read(12) != b.trim_power ||
        read(12) != b.trim_chroma_weight || read(12) != b.trim_saturation_gain ||
        read(12) != b.ms_weight) return false;
    if ((length >= 12 ? read(12) : 0) != b.target_mid_contrast ||
        (length >= 13 ? read(12) : 0) != b.clip_trim) return false;
    for (uint8_t v : b.saturation_vector_field)
      if ((length >= 19 ? read(8) : 0) != v) return false;
    for (uint8_t v : b.hue_vector_field)
      if ((length == 25 ? read(8) : 0) != v) return false;
    if (length == 12 && read(4)) return false;
    return ok_;
  }
};

}  // namespace detail

// A value snapshot for the same decoded frame passed to reconstruct(). Never
// cache by presentation order: both trim levels are dynamic, even with a
// reused mapping or a compressed DM record. L2 and L8 use distinct key spaces.
class FrameTrims {
 public:
  static FrameTrims fromFrame(const AVFrame& frame) {
    FrameTrims result;
    const TrimStatus status = result.parse(frame);
    if (status == TrimStatus::kReady || status == TrimStatus::kTargetsOnly ||
        status == TrimStatus::kAbsent) {
      result.pts_ = frame.pts;
    } else {
      result = FrameTrims{};
    }
    result.status_ = status;
    return result;
  }

  TrimStatus status() const { return status_; }
  int64_t pts() const { return pts_; }
  unsigned l2Count() const { return numL2_; }
  unsigned l8Count() const { return numL8_; }
  unsigned l10Count() const { return numL10_; }

  std::optional<DisplayTarget> displayTarget(unsigned index) const {
    for (unsigned i = 0; i < numL10_; ++i)
      if (targets_[i].index == index) return targets_[i];
    return std::nullopt;
  }

  // An unqualified profile must identify exactly one L10. Identical displays
  // can have different creative trims. Never break a tie by block order.
  std::optional<DisplayMatch> matchDisplay(const DisplayProfile& profile,
                                           std::optional<unsigned> index = std::nullopt) const {
    const DisplayTarget* selected = nullptr;
    for (unsigned i = 0; i < numL10_; ++i) {
      const auto& t = targets_[i];
      if ((index && *index != t.index) || !(profile == t.profile)) continue;
      if (selected) return std::nullopt;
      selected = &t;
    }
    if (!selected) return std::nullopt;
    const auto controls = forDisplayIndex(selected->index);
    if (!controls) return std::nullopt;
    return DisplayMatch{*selected, *controls};
  }

  std::optional<TrimControls> forTargetMaxPq(unsigned pq) const {
    for (unsigned i = 0; i < numL2_; ++i)
      if (l2_[i].target_max_pq == pq) return detail::commonControls(l2_[i]);
    return std::nullopt;
  }

  std::optional<TrimControls> forDisplayIndex(unsigned index) const {
    for (unsigned i = 0; i < numL8_; ++i)
      if (l8_[i].codes.target_display_index == index) return l8_[i].controls();
    return std::nullopt;
  }

 private:
  TrimStatus status_ = TrimStatus::kAbsent;
  int64_t pts_ = AV_NOPTS_VALUE;
  unsigned numL2_ = 0, numL8_ = 0, numL10_ = 0;
  std::array<AVDOVIDmLevel2, 8> l2_{};
  std::array<detail::L8Block, 5> l8_{};
  std::array<DisplayTarget, 4> targets_{};

  TrimStatus parse(const AVFrame& frame) {
    if (frame.pts == AV_NOPTS_VALUE || frame.decode_error_flags ||
        (frame.flags & AV_FRAME_FLAG_CORRUPT)) return TrimStatus::kInvalid;
    const auto* side = av_frame_get_side_data(&frame, AV_FRAME_DATA_DOVI_METADATA);
    if (!side) return TrimStatus::kMissingMetadata;
    if (!side->data || side->size < sizeof(AVDOVIMetadata) ||
        uintptr_t(side->data) % alignof(AVDOVIMetadata)) return TrimStatus::kInvalid;
    const auto* meta = reinterpret_cast<const AVDOVIMetadata*>(side->data);
    if (!detail::validLayout(*meta, side->size)) return TrimStatus::kInvalid;
    bool cm4 = false;
    for (int i = 0; i < meta->num_ext_blocks; ++i) {
      const auto& dm = *av_dovi_get_ext(meta, i);
      switch (dm.level) {
        case 2:
          if (numL2_ == l2_.size() || !detail::validCommon(dm.l2) ||
              dm.l2.target_max_pq > 4095 || dm.l2.ms_weight < -1 ||
              forTargetMaxPq(dm.l2.target_max_pq)) return TrimStatus::kInvalid;
          l2_[numL2_++] = dm.l2;
          break;
        case 8:
          if (numL8_ == l8_.size() || !detail::validCommon(dm.l8) ||
              dm.l8.target_mid_contrast > 4095 || dm.l8.clip_trim > 4095 ||
              forDisplayIndex(dm.l8.target_display_index)) return TrimStatus::kInvalid;
          l8_[numL8_++].codes = dm.l8;
          break;
        case 10: {
          const auto& b = dm.l10;
          if (numL10_ == targets_.size() || displayTarget(b.target_display_index) ||
              detail::presetDisplay(b.target_display_index) ||
              b.target_min_pq >= b.target_max_pq || b.target_max_pq > 4095)
            return TrimStatus::kInvalid;
          const auto xy = detail::targetCoordinates(b);
          if (!xy) return TrimStatus::kUnsupported;
          DisplayProfile profile{b.target_min_pq, b.target_max_pq, *xy};
          if (!profile.usable()) return TrimStatus::kUnsupported;
          targets_[numL10_++] = {b.target_display_index, b.target_primary_index, profile, false};
          break;
        }
        case 254:
          if (cm4) return TrimStatus::kInvalid;
          cm4 = true;
          break;
        case 1: case 3: case 4: case 5: case 6: case 9: case 11: case 255:
          break;  // Other known blocks stay on the original AVFrame.
        default:
          return TrimStatus::kUnsupported;
      }
    }
    if (numL8_ || numL10_) {
      if (!cm4) return TrimStatus::kInvalid;
      detail::TrimRpu rpu;
      auto status = rpu.load(av_frame_get_side_data(&frame, AV_FRAME_DATA_DOVI_RPU_BUFFER));
      if (status != TrimStatus::kReady) return status;
      status = rpu.verify(l8_.data(), numL8_, targets_.data(), numL10_);
      if (status != TrimStatus::kReady) return status;
    }
    if (!numL2_ && !numL8_) return numL10_ ? TrimStatus::kTargetsOnly : TrimStatus::kAbsent;
    return TrimStatus::kReady;
  }
};

}  // namespace yl::dolby
