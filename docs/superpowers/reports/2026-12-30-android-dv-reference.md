# Android CAP-DV-MAP 公开参考素材核验

2026-12-30 · 基于 `2a38613b` · 仍为 `external_missing`

本次新增了 Sol Levante 的制片 XML 与 Profile 5 码流逐帧比对，以及两部作品各两个转场的跨版本画面核对。可以用这些数据定位参考素材和排查错帧。没有取得经确认的目标映射图、误差容限或 Android 映射结果。未重跑已通过的拒播、HDR 字幕或副屏用例，未修改生产准入和发布台账。

## 来源与样本

[Netflix Open Content](https://opencontent.netflix.com/) 提供 Sparks 和 Sol Levante 的公开素材。[Dolby 官方仓库](https://github.com/DolbyLaboratories/dolby-vision-contents/tree/957c53ac160e11ae581aa1f4fe811a8ad6cf27df)提供 Sol Levante 的三个 Profile、每种两档分辨率，未列 Profile 7 和对应目标参考。原作归 Netflix, Inc.，Dolby, Inc. 修改了三种编码版本，采用 [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/)。本报告记录派生的哈希、元数据和数值。

[文件清单](evidence/2026-12-30-android-dv-reference/sources.json)逐一绑定 URL、长度、SHA-256 和局部读取范围。SDR 候选来自 Netflix 的 [Sol Levante 目录](https://s3.amazonaws.com/download.opencontent.netflix.com/?prefix=SolLevante%2Fsdr%2F&delimiter=%2F)和 [Sparks 目录](https://s3.amazonaws.com/download.opencontent.netflix.com/?prefix=sparks%2Fsdr%2F&delimiter=%2F)。每个 MOV 只取头、尾部索引和 8 个 ProRes 视频样本。两个视频轨均标记为 apch 和 nclc 1/1/1。时间以视频轨的 mdhd、stts 计，用 stsc、stsz、co64 对应字节范围。原媒体保留在忽略目录 `build/android-dv-reference-1230/`，未加入 Git。

## Sol Levante 的 6,314 帧

[输入核验工具](../../../tool/dolby_reference/cm29_alignment.py)将 Netflix 发布的 24 fps MDF 2.0.5 与[已有解码帧记录](evidence/2026-10-29-p07-cm-frame-provenance/p5-decoded.json)按 PTS 对齐。使用 CM 2.9 的 [L1 范围](https://github.com/quietvoid/dovi_tool/blob/main/dolby_vision/src/rpu/extension_metadata/blocks/level1.rs)和 [XML 换算关系](https://github.com/quietvoid/dovi_tool/blob/main/dolby_vision/src/xml/parser.rs)作为诊断依据，按 XML 十进制值作有理数运算，仅适用该素材的单一 100 nit 目标。没有对结果回填容差。

| 核对内容 | [结果](evidence/2026-12-30-android-dv-reference/cm29.json) |
| --- | --- |
| 以呈现时间定位场景刷新 | 72 个镜头起点逐一吻合 |
| L1 最小、平均、最大 PQ 码值 | 6,314 帧，差异 0 帧 |
| L2 目标亮度和六个调色参数 | 154 组不同码值，差异 0 帧 |
| 逐帧覆盖 | 338 条，按 EditOffset 应用，缺失或重复均拒绝 |

仅比较 XML 可对应的 P5 L1、L2 和刷新位置。没有将该结果外推到 L4、CM 4.0、P8 元数据、FEL 或播放器实际采用的调色参数。

## 两部作品的画面对应

[帧核验脚本](evidence/2026-12-30-android-dv-reference/compare_cuts.py)以 FFmpeg 9.0.2 离线解码。Sol Levante 的 P5、P8.1、P8.4 使用官方 1080p 原片的基础层取样，保留各自的像素摘要。P5 四帧的摘要与历史轨迹吻合。Sparks 四份 EXR 均核对 Netflix 原始 VDM 清单。将各图缩至 256×135 灰度，以水平、垂直一阶差分向量的余弦相似度比较 SDR 的前一帧、同编号帧及后一帧。灰度比较只检查结构，不能测量亮度、色域或颜色精度。

| 作品 | 零起始帧号 | 与同编号 SDR 的比较 | 对应结果 |
| --- | --- | ---: | --- |
| Sol Levante，24 fps，6,314 帧 | 718、719、1069、1070 | 三种 Profile 共 12 次 | 每次同编号最高 |
| Sparks，60000/1001 fps，13,777 帧 | 916、917、1483、1484 | 4000 nit EXR 与 HDR10 TIFF 共 8 次 | 每次同编号最高 |

[完整分数](evidence/2026-12-30-android-dv-reference/cuts.json)中，同编号比最佳相邻帧最少高 0.0237268。结果仅覆盖四处转场的局部时序。不能证明全片逐帧一致、同一调色版本或映射正确。Sparks XML 的 1000 nit P3 目标为 ID 48，1000 nit Rec.2020 为 ID 49。抽样镜头标出 1、27、48。公开 TIFF 标注 Rec.2020，缺少从具体目标到 TIFF 的生成记录。Sol Levante 的 100 nit 目标为 BT.709、BT.1886、16 位 RGB，全范围。公开 SDR 为 10 位 4:2:2 ProRes，未取得调色、色度重采样及量化流程。

## 发布缺口

1. 缺少独立生成的同输入目标输出、精确目标配置、处理版本和预先核定的误差依据。[Dolby CM Offline](https://customer.dolby.com/content-creation-and-delivery/dolby-vision-professional-tools)可从母版生成目标输出，下载需登录。[专业解码工具](https://customer.dolby.com/content-creation-and-delivery/dolby-vision-professional-decoder-toolkit)另需相应购买或评估授权。本轮仅使用无需登录的公开素材。
2. 现有社区 FEL 样本仍缺同源双层重建和目标参考。两部 Netflix 作品不能替它提供目标帧。[原始范围](../specs/2026-09-20-playback-expansion-requirements.md)要求单独核查重建与显示映射。
3. 本轮只读核对 Pixel 6 Pro 的 `dumpsys display`，HDR 类型集合为 2、3、4，未声明 Dolby Vision。[Android Media3 选解码器逻辑](../../../packages/yl_player_android/android/src/main/kotlin/dev/ylplayer/yl_player_android/YlOutputRenderersFactory.kt#L463)还明确拒绝 Profile 07。没有通过普通 HEVC 或模拟声明来替代完整映射。要完成验收，仍需实际执行适用的重建和调色、采集输出，并按[独立参考契约](../../../tool/dolby_reference/REFERENCE_COMPARISON.md)比较全图、边界和色度边缘。
