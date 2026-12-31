# Android Dolby Vision 逐帧调色参数

2026-12-31，基于 `14a3db83`。本轮完成 L2、L8 解析后的参数处理，CAP-DV-MAP 仍为 `external_missing`。正式播放路由、JNI 产物、发布台账未变。新增包内源码需要在下一次候选复核时计入。

## 参数与帧的关系

[FrameTrims](../../../packages/yl_player_android/android/src/main/cpp/YlDolbyTrims.h)从传给[单层重建模块](2026-12-31-android-dv-reconstruction.md)的同一张解码帧读取参数。结果持有 PTS 和按值复制的字段，解码器复用 AVFrame 后仍有效。每次从空集合开始。合法空帧保留 PTS，缺少元数据、损坏、未支持和当前帧没有调色块各自可区分。遇到部分错误时整批失败，避免只使用剩余目标。

- L2 按 12 位目标峰值 PQ 码精确匹配，最多 8 项。L8 按显示器索引精确匹配，最多 5 项。两个入口独立，未命中时不选邻近目标、不跨版本回退。索引不是实测屏幕规格，调用方仍须确定目标设备与索引的对应关系。
- 两者的六个基本控制量按 `(code - 2048) / 2048` 居中，L2 的有符号 `ms_weight = -1` 单独保留为空。L8 的中间调对比度和高光裁切采用同一尺度，两组六色向量按 `(code - 128) / 128` 处理。可选项按原始长度分别出现。Lift、Gain、Gamma 通过反算得到量化中心估计，分母为零时不返回估计。公式依据见 [dovi_tool 的 XML 编码实现](https://github.com/quietvoid/dovi_tool/blob/main/dolby_vision/src/xml/parser.rs)。
- [FFmpeg 9.0.1 解码器](https://github.com/FFmpeg/FFmpeg/blob/n9.0.1/libavcodec/dovi_rpudec.c)按长度读取 L8，未传字段清零。[公开结构](https://github.com/FFmpeg/FFmpeg/blob/n9.0.1/libavutil/dovi_meta.h)未提供块长度。遇到 L8 时，模块核对同帧 HEVC RPU 的转义、CRC、块边界、目标及每个字段，区分缺失和显式零。仅接受 10、12、13、19、25 字节的 L8 布局。原始 RPU 前缀之后最多 4096 字节，限定单层、固定系数、10 位基底、12 位重建等已实现的语法。支持在已解码元数据中查找压缩记录对应的动态参数，未扩大像素重建对压缩 DM 的支持。

## 新增验证

[原生探针](../../../packages/yl_player_android/tool/android_ffmpeg/probe_dolby_trims.cpp)输出 PTS、级别、目标和居中值。[对照程序](../../../packages/yl_player_android/tool/android_ffmpeg/check_dolby_trims.py)用有理数反推整数，逐字段与既有解码轨迹比对，检查可选字段个数、空帧和目标顺序。共 **951 个码值完全一致**。

| 输入 | 本轮新增结果 |
| --- | --- |
| [Sol Levante P5](evidence/2026-12-30-android-dv-reference/sources.json) 前 121 帧 | [726 个 L2 码值](evidence/2026-12-31-android-dv-trims/l2.json)，目标 2081。斜率在第 24、120 帧改变。第 24 帧额外验证同一张 AVFrame 同时取得目标参数和源线性重建结果。 |
| [合成 CM4 原始 RPU](evidence/2026-10-29-p07-compressed-cm4/raw-rpus.bin.gz) 重新封入 12 帧 HEVC | [225 个 L8 码值](evidence/2026-12-31-android-dv-trims/l8.txt)，18 个目标块，五种长度分别出现 3、3、3、3、6 次。含 B 帧重排、压缩记录和 6 个空帧，未沿用上帧目标。 |
| [既有 P5 全片解码轨迹](evidence/2026-10-29-p07-cm-frame-provenance/p5-decoded.jsonl.gz) | 只取 154 种不同 L2 参数。原生反算后经另一套正向公式量化，154 组均恢复原码。没有重新解码全片或重测 XML 对齐。 |

Sol Levante 原作 Netflix, Inc.，Dolby, Inc. 修改，采用 [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/)。以上记录只包含派生数值。L8 来自合成输入，未验证真实 CM4 调色内容。

[合成边界测试](../../../packages/yl_player_android/tool/android_ffmpeg/test_dolby_trims.cpp)覆盖特殊权重、显式零值、缺字段、相同数字的不同目标、重复目标、码值越界、未知长度、原始数据缺失或不一致、CRC 损坏和截断。主机 FFmpeg 9.0.2，Clang ASan 和 UBSan 未报错。使用 NDK 28.2.13676358、API 24 和项目缓存的 FFmpeg 9.0.1 静态库，原生探针成功编译链接到 arm64-v8a、armeabi-v7a、x86_64。未执行设备测试。

## 复现与边界

需要 C++17、Python 3、pkg-config、FFmpeg 开发库和带 libx265 的 ffmpeg。默认只使用仓库内材料，传入本地 P5 路径后增加该文件的 121 帧检查。两种方式任选其一。本轮分步编译和运行，直接使用已生成的探针输出做码值核对，没有再运行整套解码。

```sh
python3 -B packages/yl_player_android/tool/android_ffmpeg/check_dolby_trims.py
python3 -B packages/yl_player_android/tool/android_ffmpeg/check_dolby_trims.py --sol-levante build/android-dv-reference-1230/p5.mp4
shasum -a 256 -c docs/superpowers/reports/evidence/2026-12-31-android-dv-trims/SHA256SUMS
```

[映射契约](../specs/2026-09-26-dolby-mapping-contract.md)要求独立的同源目标帧、显示参数和预先冻结的画质容差。当前没有把居中量直接应用于 RGB，也没有推测跨目标插值、L2 与 L8 优先级或目标显示变换。不能据此宣称完整画质、原生信号或正式播放支持。
