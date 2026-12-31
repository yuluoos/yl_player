# yl_player_apple

Shared endorsed iOS and macOS implementation for `yl_player` 0.2. Applications
should depend on `yl_player`; Flutter registers this package on both Apple
platforms. Deployment floors are iOS 15.0 and macOS 12.0 for CocoaPods and Swift
Package Manager.

Opt-in [AirPlay video](../../docs/airplay.md) adds a system route picker, native
external-playback state, direct HLS live/VOD and bounded H.264/AAC remux
for custom VOD and RTMP/RTMPS/HTTP-FLV live. Custom-source conversion requires an explicit
`yl_player_media_delivery` dependency; direct HTTP/HLS AirPlay does not. See the
[Chinese migration guide](../../docs/media-delivery.md). Physical receiver and CarPlay acceptance remain pending.

The package contains one typed registry/session lifecycle, AVPlayer routes,
controlled HLS loading, managed Matroska/FLV/MPEG-TS fallback, VideoToolbox and
AudioToolbox output. The shared `yl_player_media_core` dependency owns the single
FFmpeg bridge XCFramework. AVPlayer handles
HLS and native progressive media where policy permits. Package-owned fallback
also handles VOD HEVC-in-MPEG-TS media playlists, inspected Matroska, and
network FLV with the codec and timing limits in
the [support matrix](../../docs/platform-support.md).

Apple managed networking is available only on the owned Matroska/FLV and
supported MPEG-TS HLS byte
routes. Bounded buffering uses one Player-wide assigned-byte ledger and is
available only on the managed fallback. Hardware-required video needs positive
VideoToolbox evidence before commit; AVPlayer cannot supply that evidence.
Plugin-managed audio uses process-wide ownership leases, with iOS media-playback
session/category management and macOS no-global-session behavior. See
[policy semantics](../../docs/policies.md) for enforcement and transition
restrictions.

The combined XCFramework in `yl_player_media_core` contains iOS device, iOS Simulator, and universal
macOS slices. It uses FFmpeg 9.0.1 for Matroska/FLV/MP4/MPEG-TS/MPEG-PS/AVI demuxing,
packet parsing and DCA/Vorbis audio decoding. Pinned open-source libopus 1.6.1 supplies
SILK/hybrid/CELT Opus decoding with Matroska trim and seek preroll integration
(ordinary VOD, family 0, mono/stereo 48 kHz; active track switches rewind and trim decoder preroll); networking and video decode remain
package/system owned. Binary
redistributors must retain the core package’s `THIRD_PARTY_NOTICES.md`,
`LICENSES/FFmpeg-LGPL-2.1-or-later.txt`, `LICENSES/Opus-BSD.txt`, the artifact lock, and replacement
scripts. The notice documents verification and exact-toolchain rebuild flows.

Focused native and Flutter evidence exists for iOS Simulator and native macOS,
including strict-policy rejection and controlled hardware paths. Physical iOS,
minimum-OS, native Intel decoding, endurance, profiling, full consumer, and
release matrices remain pending final acceptance.

The iOS and macOS plugins negotiate native video surfaces for HDR precision. Managed
Dolby Vision Profile 5 retains dvcC/RPU and uses 10-bit output; in-band HEVC
configuration repair preserves track metadata. AppKitView and UiKitView use the same high-bit-depth sample renderer.
Texture-only consumers still reject managed HDR instead of displaying an invalid base layer. Code/build and native Mac probe evidence are
recorded in [HDR verification](../../docs/verification/2026-09-19-ios-hdr-dolby-vision.html);
The source colored-frame comparison passed on this Mac; active HDR highlights,
sustained playback and physical iOS acceptance remain pending.

## Dolby audio and profile limits

Managed fallback playback identifies AC-3/E-AC-3 and decodes them through
CoreAudio, preserving explicit speaker layouts in PCM and the output graph.
Unknown audio codecs report `decoder.audio_unsupported`.

Managed playback admits single-layer Dolby Vision 8.1 (PQ) and 8.4 (HLG)
with compatible BT.2020 signaling and uncompressed metadata. The bridge keeps
the HEVC samples and adds the `dvvC` configuration. Before decoding, the
player excludes trailing VPS/SPS/PPS after the RPU only when all three
exactly match the active configuration. By default each output frame must
retain its Dolby Vision RPU and 10-bit video-range precision. A decoder that
only produces a base layer reports `decoder.dolby_vision_unsupported`.
Profile 8.2 remains unsupported.

A macOS host can add a localized `YlPlayerProfile8MenuTitle` string to
Info.plist to offer an opt-in HDR base-layer command in the application
menu. The title should explain that it takes effect on reopening media
and omits dynamic Dolby metadata. The preference defaults to off and is
saved per application. For compatible single-layer 8.1/8.4 MP4, MOV and
Matroska VOD, enabling it retains the video slices, timestamps and
10-bit BT.2020 PQ or HLG signal while removing dvvC and RPU from decoder
input. It neither changes the source file nor authorizes software decoding.
Profile 5, Profile 7 FEL, live, DRM and AirPlay have no such fallback.

On macOS 14 and later, managed H.264 and HEVC playback with audio uses
the native surface's timed video queue for seekable files and progressive
HTTP VOD with known duration. Live streams, bounded plans and dual-layer
FEL playback retain their existing scheduling paths. After a stall the timed
queue skips only superseded pictures already due on the presentation clock.
The older macOS path prefers the output-node timestamp mapped to the player
timeline to account for audio render-ahead during rate changes.
Both managed VOD and live playback on macOS run the mixer at the decoded
PCM rate. The output unit converts to the device rate and channel layout,
keeping a 48 kHz stream on a 44.1 kHz device from accumulating clock drift.
This leaves system audio settings and AVPlayer timing unchanged.

An experimental Profile 7 path splits single-track BL/EL access units, decodes
both layers at 10-bit precision, pairs frames by timestamp, and reconstructs FEL
into floating-point HDR output. Missing EL/RPU, unsupported NLQ ranges or Dolby
display trims fail explicitly; there is no base-layer fallback. This is not full
Dolby Vision display-management or external Dolby Vision signaling support.
The reported Baidu source still fails with
`decoder.dolby_vision_fel_metadata_unsupported` because its non-neutral Level 2
trims are not implemented. See the
[FEL verification record](../../docs/verification/2026-09-20-dolby-audio-and-profiles.md).


FairPlay HLS uses a separate AVPlayer/AVContentKeySession/AVPlayerLayer route
negotiated through private schema5. It never reads decoded pixels into the
Flutter texture path. The public license client sends binary SPC/CKC through
an independently configured endpoint; media headers are not license headers.
This initial route requires explicit HLS, platform-default networking without
media headers/credentials, automatic buffering, unconstrained video and no
hardware-required policy. Protected video supports contain/center layout.
Protected audio/variant track catalogs are not yet exposed; system ABR remains
in control. Unsupported strict settings are rejected before replacing playback.

Engineering tests cover ownership, cancellation, recovery, protected view ACKs
and ordinary media regression. Authorized FairPlay playback, device protection,
HDCP and external/HDR output remain unverified without licensed test resources;
see the [DRM contract](../../docs/superpowers/specs/2026-09-26-drm-contract.md).

Ordinary Matroska Vorbis playback uses the bundled FFmpeg native decoder for
mono/stereo at 44.1/48 kHz, with 200 ms seek/track-switch preroll and PCM target
trimming. CodecDelay up to 4096 samples is reflected once in demux timestamps;
the decoder owns overlap priming, and the presenter suppresses negative/preroll
PCM. Other leading trim, rates/channels and strict policies are rejected with
specific errors. Independent Xiph PCM reference tools are
test-only; no commercial SDK or new runtime dependency is introduced.

Ordinary seekable Matroska/WebM video tries a proven hardware decoder first.
The hardware VP9 path retains its validated Profile 0 visible-frame limits.
Default/preferred policies can then use the owned dav1d AV1 Main 8/10-bit or
FFmpeg VP9 decoder only when the exact device, OS, executable/bridge build and
stream descriptor have a measured admission entry. Hardware-required never
uses software. The production admission table is currently empty.
Controlled tests cover hidden VP9 superframes, retained image ownership,
seek/generation fences and transactional DASH Period replacement. Decoder
identity reports the actual selected implementation. Process CPU observations
continue during pause, and current/candidate players share the same budget.

Managed seekable VOD Opus/Vorbis now has real Range, retry, cancellation and
retained PCM accounting coverage. Bounded-buffer, live and hardware-required
combinations retain explicit rejection where their complete contract cannot
be enforced.

MPEG-PS/AVC VOD uses package-owned demux I/O, zero-based presentation time,
and bounded keyframe search. Live and strict managed/bounded/hardware-required
PS requests retain explicit rejection until those policy combinations are
validated. MPEG-2 video remains a diagnostic case outside the required codec set.
Automatic progressive sources inspect at most 4 KiB before choosing a container,
including familiar but wrong extensions. On older Apple systems without MIME
override support, renamed inspected MP4 uses owned sample playback.
Network MP4/MOV VOD with request headers or credentials automatically uses the
owned progressive fallback, preserving metadata during inspection, loading and
seeking. Unheadered default sources retain AVPlayer; HLS routing and progressive
live restrictions are unchanged.


P03 software candidate bridge now includes pinned dav1d AV1 Main 8/10-bit 420
and FFmpeg VP9, with independently retained codec configuration for rebuilds.
Actual reference/output surfaces and compressed copies are reserved before
allocation and stay charged through final CoreVideo release. Discovery retains
an audio-only decoder whitelist, so linking a software video decoder cannot
implicitly admit it during metadata probing. Production software admission is
still empty; controlled pipeline tests do not constitute device qualification.
The reference harness compares every visible planar sample with libaom/libvpx,
checks drain/reset and validates image lifetime after decoder destruction.

Build dependencies: Meson/Ninja (versions pinned in artifact provenance) and
pkg-config in addition to the documented Xcode/FFmpeg/Opus tools. Set
`YL_DAV1D_ARCHIVE` to the exact pinned local tarball for offline verification.
`test_software_video.sh` needs host libaom's `aomdec` and FFmpeg with libvpx
for independent test references; those tools are not product dependencies.

### Application-owned external playback (iOS)

A native host using a dedicated Flutter engine for CarPlay can obtain that
engine's published `YlPlayerApplePlugin` and call
`setExternalPlaybackActive(true)` on the main thread before loading media.
This allows existing players and players created while backgrounded to keep
playing, and sets the AVPlayer background policy to `continuesIfPossible`.
The application still owns its audio session, background audio entitlement,
external-route lifecycle, and interruption handling when using `appManaged`.
The switch applies to this engine's players, so do not enable it on the phone's
ordinary playback engine. Call `setExternalPlaybackActive(false)` after stop or
disconnect; revoking while backgrounded suspends non-AirPlay playback. Default
behavior remains unchanged. This API does not grant a system background mode or
prove physical CarPlay/video support.

The iOS `YlAppleMemoryWarningTests` covers background creation, continued
external playback, revocation, and default foreground restoration.

## Dedicated external-display engines

An iOS app that registers its own CarPlay/external-display Flutter engine can
opt ordinary video into Flutter texture composition at registration:

```swift
YlPlayerApplePlugin.register(with: registrar, useFlutterTexture: true)
```

This avoids the main-screen scale used by UIKit platform-view composition in
Flutter versions affected by external-display sizing errors. The normal generated
plugin registration still uses native video surfaces. Choose once per engine,
before creating players. This option uses Flutter's SDR texture pipeline and is
not an HDR presentation mode. FairPlay retains its separate secure native view;
this option does not change protected playback or audio/background policies.

## iOS same-source DASH recovery

For the AVPlayer-backed clear DASH VOD projection, an unconstrained automatic
selection can rebuild the current item after an observed high-to-low transition
with overdue downloads. This runs only during foreground playback at normal
speed, with at least 5 seconds of contiguous buffer and 20 seconds remaining.
Two consecutive 8-second windows must each include at least three media requests
and measured throughput at least 1.25 times the highest available variant's
combined video/audio bandwidth. Unknown or ambiguous output geometry is ineligible.

Each committed Load initially allows two reservations and can unlock one further
round of two, for a lifetime maximum of four. After a successful installation,
renewal requires at least 48 consecutive actual high-rendition texture publications
spanning two seconds, with advancing position and no publication gap above 0.5s.
Intent/credential changes discard the publication window. Presentation size alone
cannot renew the budget. Every reservation is at least 30 seconds after the last;
bandwidth qualification continues during cooldown. Ticket backoff remains 500 ms
for the first source attempt and 1000 ms thereafter.

Cancellation and failure consume the reservation; replacing an item or issuing
playback commands never refunds it. Four exhausted reservations prohibit further
automatic reconstruction. A new committed session receives a new budget even
when a caller reuses a Load request label. Preparation is bounded
to 2 seconds, and commit rechecks the session, item, intent, eligibility and
credential revision. Pause, seek, track/policy commands, a new Load, deactivation
and foreground loss cancel pending work. Audio-route removal still pauses playback.

Recovery reuses the committed manifest snapshot and credential history, retains
the old item during preparation, and seeks the replacement to the current
position. It does not enable recovery for direct HLS, live, DRM, AirPlay, fixed
selection, constrained selection, or the managed DASH program backend. Publication
of new video frames is measured separately from physical audio/video continuity;
release acceptance remains subject to the release ledger.

## iOS HLS VOD and background transitions

When the app enters the background during playback, the player pauses.
For a ready, finite, direct HLS VOD item that has presented a frame, iOS can
reuse the same item for up to two minutes when the loaded media covers
the playhead both at suspension and on return. Without contiguous media
ahead, only the original one-second grace applies. Reuse avoids reloading
the master playlist and can preserve buffered media. It does not enable
background playback.

While paused with buffered media, a forward buffer target above one
second can temporarily drop to one second to reduce speculative reads
that might time out during suspension. During HLS outage recovery or
a pending video retry, the existing target is normally preserved. An
exception applies to automatic, uncapped playback of a recognized
two-variant stream with separate audio. If the higher picture is already
displayed and contiguous media covers six seconds at the current speed,
prefetch can also shrink while paused. Recovery state is recorded
separately so this does not suppress adaptive selection on return.
The player restores the saved target only if it continues with the same
item and the temporary value is still in place. This avoids starting
another refill just before replacing an item. AVPlayer may still discard
loaded ranges and request media again after system suspension, even when
it reuses the item. A loaded range alone does not prove which variant it
contains or that it will survive the first frame on return.

An unexpected AVPlayer pause during foreground playback can leave the
clock stopped despite a ready, buffered item. For direct, clear network
HLS VOD without headers or AirPlay, the player checks again after 500 ms.
It restarts the same item at the requested rate only if playback is
still requested, the app is active, the clock remains paused, no seek or
restoration is pending, and continuous nonempty media covers at least
six seconds at the current speed (at least six media seconds). A pause
command, route removal or an audio interruption cancels the check. An
interruption requires a new play request. The system may report the end
of the interruption after that request. This notification neither revokes
the request nor resumes playback on its own. After a restart, another
automatic attempt requires a second of media progress. Waiting for data
alone never triggers this path. The read timeout remains in effect.

If an outage interrupted automatic high-rendition playback, returning
after a second or more can restart adaptive selection using a fresh
AVURLAsset at the same URL, reusing the prepared HLS loader and master.
The surface keeps the last image and its geometry while the new item
seeks to the saved position. Outside outage recovery, the same reset
can avoid backtracking when the pause reaches the configured read timeout
and lasts at least one second. Both paths require an identified rendition
pair, speeds above 1x through 1.5x, and position updates at most 250 ms
apart. The same speed and update limits apply to the high-buffer
exception above. If a previously buffered item loses its loaded ranges
while paused, the same eligible session can still reuse its prepared
master for the new timeline within the original deadline. An explicit
pause or a fixed video choice prevents this reset.

On this reset the proxy retires the previous item's local media URLs and
closes its readers. If the player had selected the higher variant and
either displayed it or just completed a fast high read, the new item can
start with that variant first in the prepared master. This hint requires
a recognized small two-variant AVC pair with separate audio and no
same-origin video loss during the pause or in the preceding six seconds.
It leaves both variants available to AVPlayer. Its choice can change
before the first frame. When the pause began during recovery, a fallback
item that already requested high can also restart selection after six
seconds of suspension. This does not change the bitrate advice deadline.

When the pause spans the configured read timeout, an old partial video
GET may time out as the app wakes. On replacement, the proxy preserves
that loss for transfer recovery, but the timeout during suspension does
not impose a bitrate ceiling or an audio refill limit on the new item.
Other connection errors, failed requests before headers and subsequent
losses retain their existing handling.

In automatic buffering mode without a byte cap, a fast high segment can
limit the first refill as soon as it completes. The higher playlist must
have been requested for the same recognized pair, speed and update
interval. Before the high picture is displayed, the limit is the larger
of the configured read window and the normal target scaled by playback
speed. With the defaults at 1.25x this is 15 media seconds. While high
is displayed the limit is the normal unscaled target (10 media seconds).
These are ceilings on the existing refill policy. The read must take
under half a second and have finished within the last two seconds when
the limit takes effect.
During an intentional gap between requests, the target can remain in
effect until the playable reserve drops more than one media second
below it or falls below six seconds of playback at the current rate.
This leaves room to start the next segment before a full refill.

For direct VOD with separate audio, AVPlayer can read far beyond the
playhead before the app goes into the background. Once the first high
picture has been on screen for half a second, the player can temporarily
limit the forward target to five seconds of playback if at least ten
continuous seconds are already playable. This applies only in the first
twelve seconds at the current speed. The limit ends when the reserve
drops below 8.5 seconds or six seconds have passed since the first high
picture. Recovery and explicit buffer settings take precedence. This
limit is skipped on a high-rendition restart.

The first high picture can arrive just before AVPlayer asks for the
next high segment. For the first 500 ms after this picture the player
keeps the normal refill policy without the extra fast-transfer limit.
If a high transfer is interrupted during the opening batch, the player
can finish the retry without immediately filling another large batch.
From 0.5 to 6 seconds after the first high picture, this requires high
to remain visible, no bitrate ceiling and at least eight contiguous
seconds of playback in reserve. The forward target then covers five
playback seconds. The normal target applies once the reserve falls
below eight seconds or high recovery ends.
On a replacement timeline following a high pause during recovery, a
variant change or a pause as long as the read timeout, the first high
picture starts a six-second grace period for the fast-transfer limit.
This protects the first refill when iOS has discarded buffered media.
If the initial batch slowed down, a high pause starting within twelve
seconds of the opening limit and lasting at least six seconds can also
trigger a seek on a new timeline using the prepared master. In this
case the high-first hint requires a recent fast high transfer, and both
renditions remain available. The grace period lasts at least the read
window so the new timeline can rebuild the reserve. A fast, successful
high transfer followed by a deliberate break in prefetching preserves
the usual resume behavior. The grace period starts when high playback
begins. A later return to high on the same timeline does not restart it.
A seek or a new timeline resets the observation.

If this slower opening batch is followed by a pause as long as the
read timeout, a new item may have to reload video while alternate audio
is already reading well ahead. In automatic mode without a byte cap,
the first refill then targets at most six seconds of playback at the
requested rate. The limit ends two seconds after the first high picture
or one read timeout after returning, whichever comes first. It does not
set a minimum startup buffer or restrict the available renditions.

If AVPlayer is still waiting to minimize stalls during that first read
window, the player can try immediate playback once when the contiguous
range at the playhead covers three seconds at the requested speed.
Once the replacement has reported a playing update on either known
rendition, the next wait needs 2.5 seconds of continuous playback.
The app must be active and the same ready item must still have playback
intent. The player checks output permission again and keeps the original
stall deadline. Pause, a route loss, interruption, seek or replacement
cancels this observation. A gap before the last loaded range cannot
satisfy the check.

When the app goes inactive during this fast refill or while already
displaying high, the player can temporarily lower the target to five
seconds of playback if at least six seconds are already playable.
This also applies to the high picture after a loss. It avoids starting
another segment just before suspension. This target applies for less
than one second from the last active check and excludes external playback and the
background playback override. A pause or item replacement clears that
observation. The player can continue playing through a transient change
such as opening Control Center.

AVPlayer can queue the next high segment and its alternate audio between
the app resigning active and the next position update. For this automatic
VOD path the player samples contiguous playback time on the notification
as well as on periodic updates. With the high picture displayed and six
playable seconds in hand, a new full GET on an immutable origin can wait
up to one second within the retry policy. An active sample, falling
reserve or another reader can end the wait. Once the host confirms a
background pause with enough high media, one pending GET per track can
stay suspended until playback or a seek on the same item. Retirement
cancels both without sending their requests. Audio initialization,
suffixes and retries bypass this hold.

A slow high transfer in progress or a video retry disables the fast
refill limit while active. A recorded video loss, including a high GET that continued on
a validated suffix, disables the limit for the rest of this loader's
lifetime. The suffix retry alone does not lower the bitrate ceiling.
Initial variant preference and the transport recovery windows are unchanged.

When an iOS pause lasts at least one read timeout, restoring the
timeline can require both the video and alternate audio playlists.
During the first read window the loader can retry a transient failure
before any body bytes arrive, even after HTTP 200. This applies only
to a recognized same-origin video pair and declared audio playlists
on direct VOD with a known minimum video bitrate. A truncated 200 can
also retry if it starts with `#EXTM3U`, ends before its declared length
and has no content encoding or range. The loader discards the entire
unpublished body before requesting the playlist again and counts both
attempts toward network traffic. A redirect, stripped credentials or
bytes already delivered to the player exclude this recovery. Concurrent
readers share the original retry budget. This behavior does not depend
on the optional playback buffer.

Pending seeks, custom request headers, DRM, AirPlay, live streams and
DASH are excluded. Memory pressure releases the stored item. The player
also checks elapsed time, item identity and health on return, even if the
OS suspended its timer. Expired or invalid items use normal restoration.
A user pause during the interruption still takes precedence.

The iOS sample buffer surface stops enqueueing frames in the background.
It retains the latest frame and submits it again on return. A failed
display layer or one that requires a decoder flush is replaced on return.
An ordinary foreground notification leaves a healthy layer attached.
If replaying the retained image reveals a delayed decoder failure, the
original layer can be replaced once before the next fresh frame arrives.
Losing the active audio output pauses playback even with app-managed
audio. Reconnecting a device requires an explicit play request.

### Reusing completed high video on a new timeline

The proxy can hand a complete high segment to the next timeline of the
same player session once. This requires the immutable video opt-in below
and explicit HTTP freshness. A handoff can avoid an upstream request
after iOS discards the original item's loaded ranges. It does not change
the network byte counter or supply a bandwidth observation.

- Only a successful, uninterrupted, full high-video GET that qualified
  for the existing immutable prefix buffer is eligible. The next request
  must match its absolute URL and still be eligible for the same high
  rendition. A full GET and `Range: bytes=0-` both request all bytes.
  The latter receives a 206 with the exact full interval. Conditional
  ranges, partial reads and prefix retries bypass this handoff.
  A hit consumes the entry. The same timeline
  cannot use it, and unused entries do not survive another replacement.
- The origin must return a valid HTTP `Date` and a single positive
  `Cache-Control` lifetime in `max-age`. The proxy accepts `private` or
  `public` visibility and `immutable`. It rejects unknown directives,
  `no-store`, `no-cache`, `Vary`, `Set-Cookie`, `Pragma`, nonzero `Age`
  and transfer encoding.
  It limits freshness to 120 seconds from the origin date.
- A session holds at most 16 such high segments in memory (128 KiB each,
  up to 2 MiB of payload). These keep their original buffer reservations.
  Expiry, eviction or cancellation releases them. Nothing is written to
  disk. There is no corresponding replay of audio, other renditions,
  retries or partial responses.

### Optional in-memory HLS playback buffer on iOS

By default the player discards completed `no-store` media after delivery.
For an origin you control, you can separately authorize holding unplayed
audio and video in memory for **one automatic playback operation**. Add
the exact origin to the app's `Info.plist` and to
`YLPlayerImmutableHLSVideoOrigins` below. Alternate audio also requires
`YLPlayerImmutableHLSAudioOrigins`. The scheme, host and port must match.

```xml
<key>YLPlayerHLSPlaybackBufferOrigins</key>
<array>
  <string>https://vod.example.com</string>
</array>
```

Enable this only if the content owner permits this use and the app makes
the behavior clear to its users. Leave the key absent for sensitive media,
mutable URLs, or contracts that require immediate disposal of delivered
bytes. The HTTP cache still rejects `no-store`. This option treats the
unplayed part of a movie as application playback state during recovery.
See [HTTP cache rules](https://www.rfc-editor.org/rfc/rfc9111.html#section-5.2.2.5)
and [application use of retrieved data](https://www.rfc-editor.org/rfc/rfc9111.html#section-6).

- This applies to the automatic direct VOD path with alternate audio and
  the two-rendition ladder, above 1× through 1.5×. It requires a managed
  buffer budget, no custom request headers or credentials and the existing
  immutable prefix checks. Only uninterrupted full 200 responses with
  `Cache-Control: no-store` alone qualify. The VOD playlist must end,
  use unique same-origin whole `.m4s` segments and declare their durations.
  Keys, byte ranges, redirects and ambiguous metadata disable the handoff.
- When iOS replaces an item after a long background pause, the player
  keeps only unplayed segments inside the continuous loaded interval.
  The replacement must confirm the same track, playlist URL, segment URL
  and media interval within its first read timeout. During a foreground
  interruption, only a rollback behind a later pending high-video prefix
  can use an earlier unplayed high segment. Ordinary reads cannot replay it.
  Each handoff is single-use and adds no upstream bytes or bandwidth sample.
- The buffer shares existing reservations for at most 16 high video
  segments of 128 KiB and 24 audio segments of 16 KiB (2.375 MiB of
  payload in total). Entries expire after 120 seconds. Playback progress
  releases played media. A seek, speed or track change, playback completion
  or cancellation clears it. No disk storage or sharing across loads.

## iOS HLS video recovery on immutable origins

By default, the HLS proxy only creates a suffix request for an interrupted
response when it can validate the representation. It also forwards ranges
requested by AVPlayer itself.

Enable recovery separately for video and alternate audio. Only list origins you
control where **each segment URL for the selected track always identifies the
same bytes** across retries, CDN nodes and deployments. Add the exact origin
to the application's `Info.plist`. Omit the audio key if only video URLs are
immutable. An existing video entry also covers the first interruption.

```xml
<key>YLPlayerImmutableHLSVideoOrigins</key>
<array>
  <string>https://vod.example.com</string>
</array>
<key>YLPlayerImmutableHLSAudioOrigins</key>
<array>
  <string>https://vod.example.com</string>
</array>
```

Each entry covers the entire origin, including its port. Use HTTPS in production.
Plain HTTP is restricted to loopback. Leave the list empty for mutable URLs,
shared hosts without that guarantee, and playlists that reuse segment names.
A changed file of the same length could otherwise mix data from two versions.

This opt-in applies to the iOS proxy for clear HLS VOD without request headers
or credentials. It covers same-origin, unredirected full MP4 segment reads
(`.m4s`) without ETag or Last-Modified. The proxy streams the initial response
and can retain one incomplete segment per track within the memory budget.
The video limit is 64 KiB, or 128 KiB for a recognized high rendition, for
up to six seconds after interruption. Alternate audio has a separate limit
of 16 KiB for up to eight seconds because AVPlayer can reopen audio later
during a switch. When AVPlayer abandons a high read, even after a retry,
a full read of a different video segment normally releases the abandoned
prefix. If the last reader leaves a low rendition during a suffix retry,
the proxy keeps its prefix available for a matching reopen until an
immutable high segment needs the slot or the original deadline expires.
When rebuilding a timeline after suspension, the seek can first
request earlier segments of either variant. These reads can preserve
the previous item's unfinished high prefix until the matching request
or the existing deadline. The prefix occupies the single video slot
during that interval, so a competing read cannot reserve a second
prefix. Normal rendition switches still release abandoned prefixes.
Only explicitly fresh high video is eligible for the one-time handoff above.

If the last reader leaves during the final quarter of an initial high
video transfer, the proxy can suspend that GET once for up to 125 ms
or a tenth of the read timeout, whichever is shorter. At most 16 KiB
may remain and the last bytes must have arrived within 250 ms. An
identical full high request during this interval can take over the
live transfer. A different video GET ends the wait immediately. If
the interval expires, only the existing incomplete prefix is retained.

If a full GET had to retry before receiving headers, AVPlayer can
replace the reader even near the beginning of the body. For these
retries the same handoff works throughout an incomplete immutable
high video or alternate audio response. The last bytes must still be
less than 250 ms old. The handoff lasts at most 125 ms for high video
and 600 ms for alternate audio, capped at a tenth of the read timeout.
Each track has its own slot. A matching request takes over immediately.
A different GET on that track cancels the suspended transfer, and a
different full segment read normally releases its abandoned prefix. Neither
track can take over the other's data or extend the original retry budget.

The proxy normally requests the missing bytes when the player reopens the
same segment for a full read. On compatible small two-rendition AVC playlists
with separate audio, an interrupted low rendition can also finish on the
original connection within the retry budget. This applies when no recent
video recovery was in progress at the start of the response. If a low
segment needed three or more retries to finish, the second suffix retry of
another interruption in the next 12 seconds can wait up to one additional
base interval (at most 500 ms within the configured retry delay cap).
Client offsets take precedence. The server must advertise byte ranges
and return an exact 206 suffix with its length. A full 200 response cannot
be appended to a published prefix. Completed responses are never cached
by this mechanism.

On iOS, when the low rendition was requested less than two seconds ago
and the same origin had a video interruption within the last 12 seconds,
the proxy can finish a truncated alternate audio segment on its existing
connection. This requires an eligible immutable prefix and a missing tail
of at most 1 KiB and at most one eighth of the body. The same exact 206
checks and retry limits apply. Initialization data is excluded.
If this suffix finishes alongside a low video request still retrying
on the same origin, one new audio segment can give the video a head
start of up to 500 ms within the retry policy. The suffix itself,
reopens of the same audio segment and range retries skip this wait.

During the first read window on a replacement timeline, video can
stall before the player can report a playable range. If two distinct
same-origin audio segments have completed, the first up to 250 ms
before the high GET or during it and the second while video is
progressing, the next audio prefetch can yield for up to 250 ms when the
measured video transfer is projected to take at least 1.5 seconds.
At 1.75 seconds or more the limit is 500 ms. The wait ends within the
first two seconds of the video transfer. The retry policy can shorten it.

During automatic playback on the two-rendition playlists described below,
the player can leave bitrate selection to AVPlayer after a partial high
read if the proxy has the matching immutable prefix. The current high
picture must have enough continuous buffer at playback speed for two
configured backoffs plus 2.5 seconds. The estimate must be less than
600 ms old. The interruption still counts for playlist and media retries.
This also applies to a second loss while normal prefetch pacing is suspended.
While the high picture is still displayed, reopening the segment keeps
the recovery buffer target for the rest of the six-second recovery window.

When an immutable high segment reopens, the proxy checks the exact 206
range, length and representation before sending the saved prefix. With
a recent sample covering six seconds of high playback and a positive
transfer budget, it then streams the remaining bytes as they arrive.
While rebuilding the slower opening batch after a long pause, the proxy
can also stream the validated response before the item has accumulated
that reserve. This exception lasts at most one read timeout after return.
An identical reader can join the same live transfer. Both use the
existing video reservation. This retry path never retains a completed
`no-store` response. The separate playback buffer above is opt-in.

## iOS HLS alternate audio retries

During automatic HLS VOD playback above 1× and up to 1.5×, AVPlayer can
reopen a separate audio segment while video recovers from a connection loss.
If the original audio GET received no headers, the proxy may hold its second
retry for up to five additional seconds within the configured retry limit.
This lets a matching reader share the pending request. The proxy needs a
recent measurement of at least three seconds of continuous playback buffer.
It releases the retry when a matching reader arrives, the buffer runs low,
or the measurement expires. This can delay audio prefetch if no reader joins.
Sharing an unanswered full GET works independently of the immutable origin
lists during video recovery. For an opted-in immutable audio origin with
at least six seconds of continuous playback reserve, a second unanswered
retry may wait even without a recent video loss. On these origins, the
same wait can apply to a pending suffix retry on a full reopen. The proxy
needs an unpublished prefix and one reader. A matching full GET can then
receive the prefix and the validated suffix together. A later GET after
completion goes upstream.

An unanswered audio GET can also block AVPlayer from reopening a
truncated high video segment. For the first three seconds after a loss
with sufficient high playback reserve, the proxy checks for a pending
video prefix after the normal backoffs and short reopen grace. It skips
the extended wait for a second audio reader only if that prefix still
needs reopening. Both tracks must be opted in on the same source origin.
Audio suffix retries keep their existing wait.

While a validated immutable high video suffix is arriving, one new
audio prefetch can yield for up to 1.25 seconds within the retry policy.
Normally this requires six playable seconds of high video and protects
the last five. During the six-second video recovery window, if the high
picture had enough reserve to reopen on this timeline, the same check
can start at 2.5 playable seconds and protects the last two. The proxy
checks every 50 ms and releases audio when it reaches that floor, the
sample expires, video makes no progress for 250 ms or the read ends.
Audio retries and suffix requests bypass this wait.

For an opted-in immutable audio or video origin, one additional reader can
also join a running full GET after headers. The proxy sends that reader the
in-flight prefix already held for recovery (up to the per-track limits
above), then forwards the remaining chunks to both readers. URL, range and
credential handling must match. The last chunk closes this join window
before delivery.

On compatible small two-rendition AVC playlists with separate audio, automatic
playback above 1× and up to 1.5× can reduce speculative downloads once the high
rendition is visible. With frequent position updates (250 ms or less), a deep
continuous buffer lets the player reduce prefetch and then raise the target
in stages. When the threshold is at least three media seconds above the
normal low watermark, playback can consume an extra second of reserve before
audio and video refill together. In that case, when refilling at the full
target, the player can enter the smaller target up to half a media second
below the usual threshold. This accounts for a segment completing between
position updates. It leaves the refill and recovery boundaries unchanged.
A low reserve skips the intermediate step.
On iOS, the first published high frame triggers a buffer check immediately.
The frame size takes precedence on that tick because AVPlayer can still
report the previous rendition. If a pending segment finishes during the
longer coasting interval, the player keeps the smaller target until the
normal refill boundary or until the buffer is within one second of the
full target. When starting a new cycle with at least one second above the
refill threshold, the player still skips the smallest target. Network
recovery and explicit quality settings take precedence.

When backgrounding interrupts high playback during recovery, the time
spent paused can outlast the loss timer. On a fresh timeline, the first
high refill can reach the normal speed-adjusted target before reducing
prefetch. This applies for at most six seconds of playback after the
resume position and ends within one media second of the target. A new
recovery window, a slow read, or a new departure takes precedence.

A switch to low may abandon a high request before the proxy sees any
network error. For the same automatic two-rendition VOD with separate
audio and an explicitly immutable video origin, a full low read during
suspension or in the preceding second can prompt a fresh selection on
return after at least six seconds away. The item must have displayed
high, and another high request or retiring the timeline clears the
signal. This leaves the transport retry and bitrate advice unchanged.

On iOS, after the same item has displayed the higher rendition and
fallen back to the lower one, a large low-rendition refill can reach the
end of the title before AVPlayer reconsiders the higher variant. For
automatic, uncapped direct VOD with a recognized pair, separate audio,
speed above 1x through 1.5x and position updates at most 250 ms apart,
eight seconds of continuous playback reserve can cap the forward target
at five seconds of playback. Releasing the cap below six seconds lets
AVPlayer request a new group of segments before it starts topping up
one segment at a time. The cap also ends when the low picture disappears.
A seek clears the history. When a high pause interrupts a deep opening
batch that has slowed down, a replacement item can apply the same limit
to its low refill before its own first high frame. This does not count
as a high frame for any other decision.

The picture can remain low while AVPlayer has already switched its reads
back to high. Once this item has displayed high, a complete high read
taking less than half a second can lift the low refill cap for up to one
second. This requires an explicitly immutable video origin. A newer low
request, a video retry, a recent loss or a change of timeline invalidates
the observation. While the observation is valid, the forward target
can include one extra media second at the segment boundary, up to
30 seconds. Continuous playback reserve can protect the high transfer
before the picture switches. Audio and video recovery targets still
take precedence. AVPlayer selects the rendition.

On the original playback timeline, once a high picture has been seen,
the same automatic mode can release a temporary bitrate ceiling early.
The low rendition must be on screen with two seconds of continuous
playback at the requested rate, and at least two seconds must have
passed since the loss. Release applies only to that loss. It cannot
change the first upgrade, force high playback, extend the six-second
ceiling or shorten the retry windows. AVPlayer still chooses the rendition.

On iOS, when the high rendition above is already visible, a slow full
high-rendition read (at least one second) can give separate audio priority
over the next same-origin high-rendition `.m4s` read. The next read must
arrive within 300 ms while audio is active or finished less than 250 ms
ago, with at least six seconds of continuous playback at the current
speed. This gives the next audio request a chance to arrive in the same
position update. The proxy waits at most 250 ms for immutable video
and one second otherwise, subject to the network policy. Every 50 ms
it checks for ongoing audio or an audio
completion in the last 100 ms. It releases video when audio clears, the
reserve falls to five seconds, the sample expires, another reader joins
or video recovery begins. Startup, low-rendition requests and byte-range
resumes bypass this wait.
For opted-in immutable video, the proxy starts measuring the delayed
transfer when it actually resumes. That lets a slow read protect its
last bytes from the next audio burst without counting time in the queue.

While that high rendition is on screen, the player also checks whether
a full high-rendition response is still competing with audio 1.25 seconds
after the request started. With at least six seconds of playable reserve
and the same retry policy, it uses the configured forward buffer duration
without the extra playback-rate margin for one update per response.
Pending response headers, retries, redirects and video recovery do not
trigger this adjustment. It does not change the initial quality selection
or set a new bitrate limit.

On iOS, a truncated video response or a video retry before response
headers suspends this pacing for 12 seconds. Once that window has
elapsed and no video retry is in progress, subsequent high-rendition
reads can yield to audio again. The proxy retains the interruption
history for range recovery. A new interruption starts a new window.

For a progressing, immutable high segment, a new audio prefetch
can compete with the last video bytes even before a connection drops.
In the 100 ms before the normal 500 ms check, the player can already
yield to that video if measured progress projects at least 1.75 seconds
for the whole segment and a fresh high-rendition reserve covers at
least six seconds. This uses the same single wait and retry budget.
If a full audio segment from the same origin has already finished
during this read and at least eight seconds remain playable, the
same check can begin after 250 ms.

During recovery a slow immutable high video response can instead defer
one new audio request, normally for up to 1.25 seconds. The proxy checks for recent
video progress even after an initial attempt failed before headers.
The usual 500 ms check can start at 250 ms if the current transfer
rate projects at least 1.75 seconds for the whole segment, audio has
yet to refill and at least six seconds of playback remain buffered.
Between 125 and 250 ms the same reserve requires a projection of
at least four seconds before a speculative audio read can wait.
If another full audio segment already arrived during this video read,
the early check can start at 125 ms with at least four seconds of buffer
and a projected transfer time of at least two seconds. A short audio
segment that completes between video headers and the first video byte
counts toward this check. Video data must be progressing before any wait.
An alternate audio `EXT-X-MAP` may be fetched alongside its first segment.
The map keeps its audio retry policy and can neither consume the single
wait nor count as a completed audio segment, even if both use `.m4s`.
From 400 to just under 500 ms,
the required buffer is 3.25 seconds, enough for the maximum 1.25 second
yield plus two seconds of playback. The projection still applies.
It normally reserves two seconds of playable media and can use a
one-second floor once a fresh full audio `.m4s` GET completes during this read.
After that refill, if at least six seconds of playable media remain, the
next audio wait is normally capped at 250 ms. If the measured progress
of an immutable video segment projects a total transfer time of at
least two seconds, that cap rises to 750 ms. The network retry budget
can shorten both waits.

During normal playback and recovery, the same yield can be extended
once for an incomplete high segment on an immutable origin. A projection
of at least 1.75 seconds for the body and a fresh reserve of at least
six seconds normally apply. The extra allowance is bounded by the
time left in the first two seconds of the video read, the reserve
above five seconds and the retry policy, up to 1.5 seconds total.
During recovery, after a full audio GET completes during this same
video read, the extra allowance can also use a smaller reserve of at
least 2.5 seconds while keeping two seconds playable. A new yield
starting in the last 250 ms requires this audio progress and at most
one quarter of the high body (no more than 16 KiB) still missing. This does
not delay a retry or a suffix request for audio. It does not retain a
completed response or change the origin's cache policy.
A stale buffer sample, 250 ms without video bytes, or termination of
the video read releases audio at the next check.
