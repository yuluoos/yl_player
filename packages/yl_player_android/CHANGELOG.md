## 0.3.0-dev.9

- Allow four managed retries starting at 550 ms for low-latency HLS without DRM when retry settings are omitted and the source is not marked live. Explicit retry settings still take precedence.
- Improve Mi TV HLS and DASH bitrate switching and restore FFmpeg decoding after surface changes.
- Keep the selected audio programme when Android falls back from Media3 to FFmpeg and apply track changes made in the background on resume. Missing or ambiguous selections report a track error.
- Resume seekable Android videos at the interrupted position when playback switches from Media3 to FFmpeg. A seek during recovery waits for the new decoder and is discarded if playback stops.
- Keep audio and video track selection, video constraints, live-edge seeking and live mode changes responsive on the current Android video while a replacement source prepares.
- Apply speed changes to the current video while another source loads. Keep the latest speed across failed switches and background recovery, even when a seek is pending. A new video starts at its own speed.
- Keep the current video responsive to seek, play and audio focus recovery while a replacement source prepares. If Android denies playback, a failed source change no longer retries that rejected request during rollback.
- Apply mute and audio focus ducking to the current Android video while a replacement loads or playback is being restored. Volume-only focus changes no longer cancel playback startup or a pending resume after transient focus loss.
- Resume the original Android video if a load interrupts foreground recovery and then fails. Keep the latest pause and seek requests, and let a successfully loaded video retain the decoder.
- When multiple videos return to the foreground, honor the last video explicitly selected for playback while the app was hidden. A delayed automatic resume can no longer take the decoder back from that video.
- Keep finished on-demand videos at the end when returning to the foreground or recovering from a failed source change. Seeking back shows a paused preview when the decoder is free. If another video is using it, the seek takes effect on explicit play.
- Restore paused Media3 videos when the app returns to the foreground without waiting for playback to start. If playback is cancelled while reclaiming the decoder, return it to the previous player and allow a later retry.
- Pause the current Android session without waiting for a replacement source to load or a decoder to finish restoring. Respect the latest play or pause request across foreground transitions and keep the replacement's autoplay setting independent.
- With plugin-managed audio, pause promptly if headphones disconnect or audio focus is lost during a source change. Cancel pending autoplay on disconnection or permanent loss. After a transient loss, wait for focus to return and respect manual pauses.
- Report the original playback error when a suspended Android session fails to resume. Allow playback to be retried when another player interrupts recovery or audio focus is denied before an explicit resume.
- Prevent a queued FFmpeg fallback from reclaiming video output after a source change, stop, or restore. Wait for Media3 to detach before switching decoders.
- Give Media3 up to two seconds to release after playback. Stop and close now give up audio focus immediately. If cleanup is still pending after five seconds, stop and loads waiting for those resources report `resource.exhausted`. The output stays reserved until cleanup finishes.
- Release audio focus and the playback engine after a terminal playback error. Preserve HTTP errors from failed seeks and prevent queued commands from restarting a failed session.
- Keep completed on-demand sessions at the end without reclaiming audio focus on late play or pause commands. Seek back into the media before requesting replay.
- Keep playback paused when seeking after completion, including when Media3 switches to FFmpeg. Call play to resume from the new position.
- Interrupt pending FFmpeg network reads when a load is superseded or the player stops or closes. Cancelling live HLS playback also wakes a pending playlist refresh.
- Resume continuous streams and HTTP sources that disallow ranges after a failed source change. Refresh live HLS playlists before returning to the live edge.
- Allow Media3 up to two seconds to acknowledge leaving foreground mode during a source change.
- Release the fallback MediaCodec before another source takes over the video surface. This prevents playback from hanging when switching from AVI back to Media3.
- Keep session and event tracking bounded during repeated channel changes and retries. Ignore cancelled load replies and deliver the first frame only once per session.

## 0.3.0-dev.8

- Improve Mi TV playback when switching surfaces, changing DASH resolutions, recovering an expired HLS live window, or switching directly from 1× to 3×.

## 0.3.0-dev.7

- Synchronize the package with the `0.3.0-dev.7` release.

## 0.3.0-dev.6

- Improve playback on low-memory Android TV devices, support tunneled TV playback and E-AC-3, and honor source audio downmix coefficients.

## 0.3.0-dev.5

- Synchronize package and internal dependency versions at `0.3.0-dev.5`.

## 0.3.0-dev.4

- Synchronize package versions and internal dependencies at 0.3.0-dev.4.
- Preserve upstream HTTP status and structured playback failure causes across
  Media3 and managed/native fallback paths.

## 0.3.0-dev.3

- Synchronize the platform contract dependency at 0.3.0-dev.3.
- Include the merged playback, decoder, networking, and lifecycle fixes.

## 0.3.0-dev.1

- Adopt the synchronized 0.3 platform contract and package dependency set while
  retaining the existing Android playback implementation.

## 0.2.0-dev.2

- Report period-adjusted Media3 clock progress even when a live window exposes
  negative or shifting timeline coordinates.

## 0.2.0-dev.1

- Add an Android managed fallback that uses FFmpeg for demuxing and MediaCodec
  hardware video when possible, then bounded H.264/H.265 software video and PCM
  audio decoding when the stream is unsupported by device hardware.
- Add progressive HTTP and AES-128 HLS VOD/live native input, one-shot Media3
  fallback routing, backend-change events, and three-ABI replaceable LGPL
  artifacts with reproducible signed-source build tooling.
- Pace a full native video queue against presentation timestamps instead of
  rendering frames in bursts, reuse allocated YUV textures across software
  frames, route unselected Media3 audio tracks through FFmpeg audio fallback,
  and avoid muting normal-speed PCM when a device rejects playback parameters.
- Implement the typed SPI major 2 registry, per-player transport, source
  assessment, commit/state barrier, session authority, and correlated callbacks.
- Add platform-default and managed Media3 networking with same-origin credential,
  per-attempt timeout, request-wide retry, and redirect policy enforcement.
- Honor system-default, hardware-preferred, and positively verified
  hardware-required decoder policies; reject exact bounded-buffer requests.
- Add one-owner plugin-managed audio focus and generation-safe replacement,
  lifecycle, output, Stop, and Dispose behavior.
- Add generated-callback transport size/schema invariants and publication gates.

## 0.1.0-dev.1

- Add endorsed Android federated registration.
- Set the minimum Android version to API 24.
- Add Media3 1.11.0 playback over SurfaceTexture for HLS, HTTP-FLV, local,
  content, and progressive sources.
- Add bounded buffer policies, HTTP headers, live-edge seek, audio selection,
  adaptive quality limits, state/events, capabilities, and structured errors.
- Add finite jittered retries, strict redirect limits, source-generation event
  isolation, one-active-decoder arbitration, and background/memory cleanup.
- Add automatic constrained/standard/capable device tiers. Android 7/API 24–27,
  32-bit, or at-most-2-GB devices select the constrained tier.
- Require hardware video decoding on Android, cap constrained selection at
  1080p30, and report stable capability/decoder errors when no compatible
  hardware path is available.
- Add source-specific constrained buffer ceilings for local, VOD, HLS live, and
  HTTP-FLV live playback, including a 25% running-low-memory shrink.
- Add downgrade-only runtime health adaptation, bounded HLS catch-up/live-edge
  recovery, and HTTP-FLV backlog reconnect handling.
- Add generation-safe Surface rebuild, three-second transient audio-focus grace,
  network wake mode, and intent-preserving foreground reconstruction.
- Expose Android tier, target bytes, downgrade count, Surface rebuild count, and
  selected video bitrate as nullable playback diagnostics.
- Keep subtitles, background audio, software video decoding, and persistent
  media cache unsupported. Physical Android 7/1.5-GB/32-bit endurance validation
  remains deferred.
