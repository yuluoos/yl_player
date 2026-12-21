# 荣耀直播追帧与缓冲中暂停

基线 `85fd9277`，荣耀 STF-AL00，Android 9 / API 28。独立 Flutter Debug 应用静音播放仓库 H.264/AAC 样片，服务端通过 USB 回环供流。本次补充 Android CAP-LIVE 证据。应用内的直播时间偏移无法代替从采集到屏幕的端到端延迟，尚需冻结性能目标并按相同弱网轨迹对照。Android 仍有 17 项待验收。

## 手动倍速和自动追帧

原先健康监控先记录跳转，再由播放器决定是否允许跳转。用户选择半速时，HLS 并未执行跳转，却已经消耗 30 秒冷却期。HTTP-FLV 在同一条件下遇到积压且没有重连余额，还可能直接报告重试耗尽。现在先判断低延迟模式、播放意图、活动状态、用户倍速和是否允许自动跳转。丢帧与再缓冲检查仍独立运行，实际跳转的冷却和重试限额保持原值。

[真机用例](../../../packages/yl_player/example/integration_test/android_hls_catch_up_test.dart)在 0.5 倍速下等到偏移至少 10 秒，再连续采样 8 次确认未强制跳转，随后恢复原速。下表单位为毫秒，恢复时间从最后一个半速样本计至首次观测到偏移低于 6 秒且处于播放状态，包含命令与采样间隔。

| 运行 | 最后半速偏移 | 恢复时间 | 恢复时偏移 |
| --- | ---: | ---: | ---: |
| 原版 edgered | 11055 | 8 秒观察期内未恢复 | 末次仍为 11290 |
| 仅修复追帧 edgegreen | 11081 | 782 | 4817 |
| 最终版 edgefinal | 11094 | 525 | 5245 |

在仓库根目录运行 `python3 -B tool/playback_network/live_fixture.py --protocol hls --hls-catch-up --run-id edge --output /tmp/yl-edge-run`，输出目录需未创建。将输出的回环端口设为 `PORT`，对测试手机执行 `adb reverse --no-rebind tcp:$PORT tcp:$PORT`。在示例目录运行 `flutter test --no-pub integration_test/android_hls_catch_up_test.dart -d "$DEVICE" --dart-define=YL_LIVE_URL=http://127.0.0.1:$PORT/live.m3u8`。结束后移除本次映射并停止服务。新参数仅为本用例启用 36 段滑窗和分段时间戳，默认直播配置不变。

## 缓冲中暂停和切换模式

[模式切换用例](../../../packages/yl_player/example/integration_test/live_mode_switch_test.dart)使用 `stall-and-recover-v1`，从首次请求的第 10 秒至第 15 秒停供。HLS 两次在第 48 个样本后失败。第二次增加日志，暂停前、暂停命令返回、低延迟模式提交后的状态均为缓冲中，版本分别为 53、53、55。Media3 此时的 `isPlaying` 一直为假，无法依靠它的变化通知暂停。修复后还在缓冲期间跟随 `playWhenReady` 更新，暂停时结束两套再缓冲计时，继续播放且仍待数据时重新计时。首次加载、解码器就绪和终态仍单独判断。

- 最终版 HLS 记录 193 个样本。切换完成时为暂停，媒体时钟为 14.947 秒。继续后先缓冲，恢复播放后的两次采样分别为 15.097 和 15.341 秒。通过 3 秒暂停保持、切回流畅、16 轮快速切换、换源和停止检查。
- HTTP-FLV 在修复暂停前后分别记录 203 和 204 个样本，两轮均通过切换、暂停恢复、替换和停止。手动倍速下积压且重连额度耗尽的边界由 JVM 模拟，真机未强制耗尽重试。

## 回归与证据

- [原生回归](../../../packages/yl_player_android/android/src/test/kotlin/dev/ylplayer/yl_player_android/YlCoreFrameHealthTest.kt)先复现两项追帧问题，再复现暂停状态失败。修复后两批不重叠的 208 和 91 项通过，无跳过。暂停用例验证重复缓冲回调不会重启计时，手动暂停 3300 毫秒不计入前后合计 700 毫秒的等待。直播服务和汇总工具 24 项通过。
- [配置、对照和测试统计](evidence/2026-12-21-android-live-catch-up/results.json)及[逐次请求与采样](evidence/2026-12-21-android-live-catch-up/observations.jsonl.gz)保留失败与通过的运行。另有一次 Flutter 连接超时和一次临时日志代码编译失败，均无媒体请求，排除在播放结果之外。超时后单独卸载临时包，最终复核临时包及本轮服务反向端口映射均已清理。
- [源码复核](evidence/2026-12-21-android-live-catch-up/source-review.json)核对原有 49 项的声明和证据。隔离副本使用独立包名，模式测试增加静音调用，诊断轮另加日志。离线依赖解析变更 7 个依赖，锁文件和四份分析配置与仓库快照不同。本轮未验证正式签名包、耳机路由或真实无线网络切换。
