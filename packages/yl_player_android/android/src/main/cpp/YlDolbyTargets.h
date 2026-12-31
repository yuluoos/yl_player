#pragma once

#include <array>
#include <cmath>
#include <cstdint>
#include <optional>

extern "C" {
#include <libavutil/csp.h>
#include <libavutil/dovi_meta.h>
}

namespace yl::dolby {

// Match in the encoded domain. Peak luminance alone cannot distinguish, for
// example, P3 D65 and cinema P3. Coordinates are R, G, B, white, each x then y.
struct DisplayProfile {
  unsigned minPq, maxPq;
  using Coordinates = std::array<int, 8>;  // CIE xy in units of 1/32767
  Coordinates xy;

  bool operator==(const DisplayProfile& other) const {
    return minPq == other.minPq && maxPq == other.maxPq && xy == other.xy;
  }

  // libdovi primary indices 0..5 have corresponding physical display gamuts
  // in libavutil. Do not substitute a default gamut for an unknown index.
  static std::optional<Coordinates> predefined(unsigned index) {
    static constexpr std::array<AVColorPrimaries, 6> ids{
        AVCOL_PRI_SMPTE432, AVCOL_PRI_BT709, AVCOL_PRI_BT2020,
        AVCOL_PRI_SMPTE170M, AVCOL_PRI_BT470BG, AVCOL_PRI_SMPTE431};
    if (index >= ids.size()) return std::nullopt;
    const auto* desc = av_csp_primaries_desc_from_id(ids[index]);
    if (!desc) return std::nullopt;
    Coordinates result{};
    int i = 0;
    for (const auto& p : {desc->prim.r, desc->prim.g, desc->prim.b, desc->wp}) {
      result[i++] = int(std::lround(32767 * av_q2d(p.x)));
      result[i++] = int(std::lround(32767 * av_q2d(p.y)));
    }
    return result;
  }

  // Physical target subset only. Rounding both coordinates can add one unit.
  bool usable() const {
    if (minPq >= maxPq || maxPq > 4095) return false;
    for (int v : xy) if (v <= 0 || v > 32767) return false;
    for (int i = 0; i < 8; i += 2) if (xy[i] + xy[i + 1] > 32768) return false;
    // The white point must lie strictly inside a nondegenerate RGB triangle.
    const auto edge = [&](int a, int b) {
      return int64_t(xy[b] - xy[a]) * (xy[7] - xy[a + 1]) -
             int64_t(xy[b + 1] - xy[a + 1]) * (xy[6] - xy[a]);
    };
    const auto rg = edge(0, 2), gb = edge(2, 4), br = edge(4, 0);
    return (rg > 0 && gb > 0 && br > 0) || (rg < 0 && gb < 0 && br < 0);
  }
};

struct DisplayTarget {
  unsigned index;
  unsigned primaryIndex;
  DisplayProfile profile;
  bool inherited;  // FFmpeg's effective L10 on a compressed DM record.
};

namespace detail {

// IDs reserved for built-in targets cannot be redefined by L10. See
// dolby_vision/src/rpu/extension_metadata/blocks/level10.rs.
inline bool presetDisplay(unsigned index) {
  switch (index) {
    case 1: case 16: case 18: case 21: case 27: case 28:
    case 37: case 38: case 42: case 48: case 49: return true;
    default: return false;
  }
}

inline std::optional<DisplayProfile::Coordinates> targetCoordinates(const AVDOVIDmLevel10& b) {
  const auto& p = b.target_display_primaries;
  const bool custom = b.target_primary_index == 255;
  DisplayProfile::Coordinates xy{};
  int i = 0;
  for (const auto& pair : {p.prim.r, p.prim.g, p.prim.b, p.wp}) {
    for (const auto& q : {pair.x, pair.y}) {
      if (custom) {
        // Preserve FFmpeg's signed numerator. Never wrap a negative x/y
        // into an unsigned value or clamp an unusable target into gamut.
        if (q.den != 32767) return std::nullopt;
        xy[i++] = q.num;
      } else if (q.num || q.den) {
        return std::nullopt;  // Short form cannot also declare custom xy.
      }
    }
  }
  if (custom) return xy;
  return DisplayProfile::predefined(b.target_primary_index);
}

}  // namespace detail
}  // namespace yl::dolby
