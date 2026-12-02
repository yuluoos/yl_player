# iPhone 与 M1 Mac 的 Release 验收

iPhone 16 和 M1 Mac 均运行 27.2。当前 SDK 工作树以 `f7647fb5` 为父提交，最终源码清单为 `68c8142cf64f3d27e1019c838d4b2d809df0d1b522abb5f71798be3ebb176e41`。iPhone 首轮物理机 DNS、字幕和停止探针使用会话定时器修复前的快照 `79612b6d`。DNS 两个用例各自打开一个空控制器，字幕用例全程只有一个已提交会话。源码复核记录了这两组在最终版本上的适用依据。TVS 单独使用其发布工程固定的 SDK 版本。

| 需求 | iPhone 16 | M1 Mac |
| --- | --- | --- |
| ERR-01 订阅返回 HTML | 整组通过。刷新说明返回网页，保留全部 6 个频道 | 整组通过。错误提示和 6 个已保存频道同屏可见 |
| ERR-03 播放服务器拒绝请求 | 整组通过。直播入口 HTTP 403 编号与设备日志一致，切换健康频道恢复 | 整组通过。直播入口提示 HTTP 403，切换健康频道后显示测试画面 |
| ERR-02 确定性 DNS 失败 | 整组通过。直接 MPD 和子资源各返回一个脱敏编号 | 整组通过。单域名直连后，清单和子资源均返回 DNS 失败，随后已恢复原代理列表 |
| ERR-10 字幕解析与渲染 | 整组通过。失败后同会话继续播放并成功切到 SRT | 整组通过。另以本地 MKV 复验原子替换和字体回退，画出了 388 个红色字形像素 |
| ERR-12 取消、旧会话和未知异常 | 整组通过。两次独立启动的未知异常均显示启动阶段，参考编号与设备日志相符；迟到响应未覆盖新错误或健康频道 | 整组通过。两次独立进程的界面编号均与日志相符；离开频道、切换失败源及恢复画面均通过 |
| REG-LIFE 生命周期 | 既有声明经源码影响复核，并有本轮停止和过期回调实测 | 整组通过。修复前重现两项失败，修复后两次原用例和一次加强断言用例均通过 |

## DNS 失败与读超时

同一个随机测试域名取得公网 NXDOMAIN，设备解析也失败。修复前 iPhone 直接清单和子资源分别等待 15024、15041 毫秒，结果均为连接超时。诊断构建在等待状态看到 Darwin `ENETDOWN`。修复后，命名端点在相应等待状态下异步检查 A 和 AAAA，确认两类地址都不存在后结束连接。任一地址有效、查询无定论、连接就绪或调用取消时由原连接及其截止时间处理。实机分别在 6、11 毫秒返回 `network.dns_failed`。两平台上可解析的 localhost 播放成功，另一个已收到 HTTP 头的 DASH 请求各在一次请求后返回 `network.read_timeout`。[DNS 前后回执](evidence/2026-12-02-apple-release-followup/dns.json) · [超时及会话回执](evidence/2026-12-02-apple-release-followup/lifecycle.json)

Mac 上的公网播放请求先受到现有代理策略限制。系统解析器辅助检查对公网负响应回调一次，对 localhost 和已取消的查询均为零次。另测的本地多播负例在播放器中仍达到连接截止时间，经授权只给当前网络服务添加该随机域名例外，CFNetwork 实测路由切换为直连。相同 Release 程序的清单及子资源分别在 83、9 毫秒返回 DNS 失败，编号不同。随后移除临时条目，核对所有 9 条原配置以及恢复后的有效代理路由。[DNS 回执](evidence/2026-12-02-apple-release-followup/dns.json)

最终 iPhone 构建再次实测时，当前网络对原域名及另选的三个公网负响应域名都返回了地址，未进入负解析分支。上报的 6、11 毫秒来自修复后的首轮真机；最终工作树的 Mac 直连回执独立通过。

## 字幕与会话

测试把无效图片字节交给 Flutter 引擎解码，并让当前选中的 PGS cue 接收失败回调。iPhone 与 Mac 均只产生一次 `subtitle.resource_unavailable`，作用域为 command，不能重试。视频时钟在同一会话前进超过 500 毫秒，切换 SRT 后旧渲染回调未改变新字幕。畸形 SRT 和超大图形字幕分别返回相应字幕错误。此前 iOS 模拟器和 Mac 已验证批量替换及缺字库的实际字形像素。Mac 早期两轮 HLS 未取得首帧。本地 MKV 对照通过。解锁后，原 HLS 上的两个字幕和三个会话用例也全部通过。最终 iPhone 源码实机复验时，字幕失败后播放时钟从 1216 毫秒推进至 1770 毫秒。[字幕回执和输入摘要](evidence/2026-12-02-apple-release-followup/subtitles.json)

两台实机都在受阻 HTTP 加载中执行 stop，分别取得 `load.cancelled` 和旧命令的 `session.stale`。新的 localhost 会话开始播放后才释放旧 HTTP 403，两台设备上的新会话错误数都为零。首轮 iOS 模拟器 81 个原生用例通过，使用的是尚未刷新网络传输源码的模拟器暂存包。最终同步源码的 iOS 模拟器共跑 104 项，失败和跳过均为零；中间有一次测试运行器未连接的尝试。Mac 原生 XCTest 首轮未连接测试运行器，最终重跑 95 项全部通过，跳过为零。Mac Flutter Release 中，旧源与候选重叠时，候选流量定时器抑制了旧会话状态，候选失败后又停止了原会话的定时更新。修复前两个用例实际收到 `network.retry_exhausted`。修复后既有 404、取消和回调顺序三个用例连同字幕两例，在两个独立进程全绿；增加“失败后旧视频时钟继续推进”断言的第三次运行也全绿。[重现与三次修复后回执](evidence/2026-12-02-apple-release-followup/retained-session.json)[会话与测试运行器回执](evidence/2026-12-02-apple-release-followup/lifecycle.json)

## 分发包与制品

TVS `c730de66` 的发布工程固定播放器 `41e0b7fb`。本次打包得到 1.2.9+2 的自签 IPA 和 arm64 DMG。IPA 的 17 个 Mach-O 已检查，开发重签后核对 AOT 代码段，在 iPhone 安装并启动，TVS 首页出现无线数据权限弹窗。DMG 经过只读挂载、应用签名与架构检查。两包保留原 SDK 固定版本。当前 DNS 修复由另一套直接编译工作树的 Release 探针验收。两端正式包已在前台验证未知异常的阶段、诊断编号、迟到错误和恢复播放。[制品哈希与身份记录](evidence/2026-12-02-apple-release-followup/distribution.json)

旧分发包在两端都把直播入口的 HTTP 403 显示为“视频加载失败”。TVS 媒体代理现在将当前直播入口的拒绝原因交给启动流程，生成脱敏编号。修复后，iPhone 的 `tvs-25cb9b34b13d4a48` 和 Mac 的 `tvs-e24d8f8622a96be4` 分别与本机日志对应。两端均可切回健康频道。IPA 使用开发签名安装，DMG 的实机副本隔离了订阅数据库，两者均已核对编译后的 Flutter 代码。所测 TVS 基线为 `c730de6` 加四个文件的变更。相邻工作树上另有独立音频提交 `e541d82`，已逐文件核对并写回相同修复。[403 修复前后回执](evidence/2026-12-02-apple-release-followup/consumer-err03.json) · [未知异常与迟到响应回执](evidence/2026-12-02-apple-release-followup/consumer-err12.json)

将已保存订阅的响应切换到 HTTP 200 的网页时，两端均显示“本次返回网页内容，未更新频道”，并保留 6 个频道。iPhone 参考编号为 `b78fd6dfb8b4e2ca`，Mac 为 `b6259d6e04d90db6`。此前签名测试也覆盖空正文、仅有 M3U 头、重新打开和后续有效刷新。[订阅回执](evidence/2026-12-02-apple-release-followup/consumer-err01.json)

在同一份修复后的正式包上，iPhone 与 Mac 各自按顺序运行了超时脚本、不支持的宿主接口、空结果和有效脚本。前三项分别展示相应原因和编号，有效脚本恢复到真实视频画面。另一个十线路频道在第 2、7 条跳过 RTSP、UDP，其余八条均由源端返回 403。每台设备依次请求 1、3、4、5、6、8、9、10，每条各一次。页面按顺序显示前八项及“另有 2 次失败”，可见的六个 HTTP 编号均与设备日志一致。全跳过频道单独标明两次地址检查。结合先前签名 Release 的解析器复用和资源释放证据，两端 ERR-04、ERR-05、ERR-11 完成整组验收。最后已恢复原 iPhone TVS 并核对全部 15 个持久化文件，Mac 隔离订阅恢复为 6 个频道。[脚本与多线路回执](evidence/2026-12-02-apple-release-followup/consumer-resolver-and-fallback.json)

FFmpeg 验证器已与 12 月 1 日签名五目标重建时审核的锁文件对齐。原 CI 制品分片在本机通过，校验 18 个文件或链接、3 个切片、5 种架构、58 个 Swift 符号和 9 个预期拒绝用例。远程 CI 仍待对应版本的实际运行结果。[制品门槛](evidence/2026-12-02-apple-release-followup/artifact.json) · [逐组源码影响复核](evidence/2026-12-02-apple-release-followup/source-review.json)

## 尚未完成的 Apple 验收

iOS 和 macOS 各有 15/33 组通过，分别还有 18 组开放。错误提示剩 ERR-07（许可证拒绝、失效、超时）和 ERR-09（有效但不支持的杜比样本）。REG-DIAG 已补充此次正式包的脱敏和编号证据，完整矩阵仍需要这些错误类别。能力与回归组还缺最低系统、Intel Mac 和其他设备、真实受保护或 HDR 输出链、独立参考画面、原始脚本、代表性 RTMPS 订阅、三协议性能目标和音频路由场景。跨平台台账当前通过 42/102，另有 27 组未完成整组验收，33 组缺外部条件。正式分发配置、性能基线和当前源码的远程 CI 仍开放。[组级台账](../../../tool/release_readiness/inventory.json)

## 复验入口

将归档的 Dart 探针复制到隔离的 `packages/yl_player/example/lib/`，并在同目录放入 `packages/yl_player/test/support/pgs_fixture.dart` 和 `packages/yl_player/example/integration_test/support/range_media_server.dart`。保留 example 自带的 MKV 资源和媒体插件。分别以 `flutter build ios --release -t lib/acceptance.dart` 或 `flutter build macos --release -t lib/acceptance.dart` 构建。会话探针将入口替换为 `lib/races.dart`。在签名设备或 Mac 运行后读取 `APPLE_RESULT_subtitle`、`APPLE_RESULT_dns` 或 `RACE_RESULT`。对照回执字段检查实际结果。DNS 测试前独立确认域名的负响应以及系统路由。源码目录内的 Dart 文件经过格式化，实际执行输入的原始哈希也已归档。[探针目录](evidence/2026-12-02-apple-release-followup/probes/)
