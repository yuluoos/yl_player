import '../model/failure.dart';

/// Centralized sanitization for public playback diagnostics.
abstract final class YlSafeDiagnostics {
  static const _fallbackMessage = 'Playback operation failed.';

  /// Fixed public guidance for recognized codes, never native error prose.
  static String? _httpMessage(String code) {
    final statusText = code.startsWith('network.http_status.')
        ? code.substring('network.http_status.'.length)
        : '';
    final status = int.tryParse(statusText);
    if (status != null &&
        status >= 100 &&
        status <= 599 &&
        statusText == '$status') {
      final reason = switch (status) {
        401 =>
          'The media server requires authentication. Check access credentials.',
        403 =>
          'The media server refused the request. Check access credentials and request configuration.',
        404 => 'The requested media resource was not found.',
        408 => 'The media server timed out waiting for the request.',
        410 => 'The requested media resource is no longer available.',
        416 => 'The media server rejected the requested byte range.',
        429 => 'Too many requests. Wait before retrying.',
        >= 500 =>
          'The upstream media service is unavailable or failed to complete the request.',
        >= 300 && < 400 => 'The media redirect could not be followed.',
        _ => 'The media server returned an unexpected HTTP response.',
      };
      return 'HTTP $status: $reason';
    }
    return null;
  }

  static String messageForCode(String code) =>
      _httpMessage(code) ?? _fixedMessageForCode(code);

  static String _fixedMessageForCode(String code) => switch (code) {
    YlFailureCodes.playerDisposed =>
      'This player has been disposed. Create a new player to continue.',
    YlFailureCodes.platformUnavailable =>
      'The playback plugin is unavailable. Check plugin registration on this platform.',
    YlFailureCodes.platformIncompatible =>
      'The player and platform plugin are incompatible. Check their versions.',
    YlFailureCodes.sessionStale =>
      'This playback session is no longer active. Use the current session or reload the source.',
    'session.failed' =>
      'This session has failed. Reload the source to start a new session.',
    YlFailureCodes.sourceInvalid || 'source.invalid_uri' =>
      'The media source is invalid. Check the address and source configuration.',
    YlFailureCodes.sourceMissing =>
      'The media could not be found. Check the file location or source address.',
    'track.not_found' =>
      'The selected track is unavailable. Choose a track from the current session.',
    YlFailureCodes.decoderUnsupported =>
      'This playback path does not support the media codec. Choose a compatible track or source.',
    YlFailureCodes.protocolMismatch =>
      'Player communication failed. Check the player and plugin versions.',
    YlFailureCodes.platformFailure =>
      'The playback platform failed for an unknown reason. Include the diagnostic ID when reporting this issue.',
    YlFailureCodes.internal =>
      'An internal playback error occurred. Include the diagnostic ID when reporting this issue.',
    'airplay.delivery_unavailable' =>
      'Custom AirPlay requires the yl_player_media_delivery plugin.',
    'airplay.unsupported_source' =>
      'AirPlay requires a supported unprotected file, HTTP source or RTMP live stream.',
    'airplay.unsupported_codec' =>
      'AirPlay preparation requires H.264 video and mono or stereo AAC-LC audio.',
    'airplay.unsupported_timeline' =>
      'The source timeline is unsupported for AirPlay preparation.',
    'airplay.resource_limit' =>
      'AirPlay processing exceeded its resource limit.',
    'airplay.remux_failed' =>
      'AirPlay HLS output failed. Check the connection, source timeline and codecs.',
    'airplay.lan_unavailable' =>
      'AirPlay requires a reachable Wi-Fi or Ethernet IPv4 address.',

    YlFailureCodes.drmSessionFailed =>
      'The system DRM session failed. Reload the source or check device DRM support.',
    YlFailureCodes.drmProtectionInsufficient =>
      'The required DRM protection is unavailable. Use a device and output path meeting the content protection requirements.',
    YlFailureCodes.drmProvisioningRequired =>
      'The device DRM system requires provisioning. Complete device DRM initialization before retrying.',
    YlFailureCodes.drmConfigInvalid =>
      'The DRM configuration is incomplete or invalid. Check delivery format, certificate, content ID and license policy.',
    YlFailureCodes.drmUnsupported =>
      'This adapter does not support the requested protected playback path.',
    YlFailureCodes.drmSchemeMismatch =>
      'The DRM scheme does not match this platform. Use Widevine on Android or FairPlay on Apple.',
    YlFailureCodes.drmEncryptionModeUnsupported =>
      'The requested encryption mode is unavailable on this operating system.',
    YlFailureCodes.drmLicenseDenied =>
      'The license server refused the request. Check authorization and license request configuration.',
    YlFailureCodes.drmLicenseExpired =>
      'The license has expired according to explicit DRM evidence. Renew authorization.',
    YlFailureCodes.drmLicenseTimeout =>
      'The license request exceeded its deadline. Check the connection and license service.',
    YlFailureCodes.drmLicenseFailed =>
      'The license request failed. Check the connection and license service.',
    YlFailureCodes.drmLicenseRedirectRejected =>
      'The license redirect was rejected by the POST policy. Configure the final license endpoint.',
    YlFailureCodes.drmPayloadTooLarge =>
      'The DRM request or response exceeds its byte limit.',
    YlFailureCodes.drmLicenseResponseInvalid =>
      'The license server returned an empty or unsupported response.',

    YlFailureCodes.dashManifestInvalid =>
      'The DASH manifest could not be parsed. Ask the provider for a valid UTF-8 MPD.',
    YlFailureCodes.dashDynamicUnsupported =>
      'Dynamic DASH manifests are not supported by this playback path. Choose a static DASH VOD source.',
    YlFailureCodes.dashProtectionUnsupported =>
      'The DASH manifest contains a protected-content declaration unsupported by this playback path. Choose a compatible source.',
    YlFailureCodes.dashSegmentBaseUnsupported =>
      'DASH SegmentBase addressing is not supported by this playback path. Choose a compatible SegmentTemplate or SegmentList source.',
    YlFailureCodes.dashManifestTooLarge =>
      'The DASH manifest exceeds the 2 MiB input limit. Ask the provider for a smaller manifest.',

    YlFailureCodes.decoderUnavailable || 'decoder.video_hardware_unavailable' =>
      'The required decoder is unavailable for this media. Choose a compatible video track.',
    YlFailureCodes.resourceExhausted => 'Playback reached a resource limit.',
    'decoder.dolby_vision_unsupported' =>
      'The playback path does not support this Dolby Vision profile or display metadata.',
    'decoder.video_configuration_invalid' =>
      'The player could not use this video codec configuration. Choose a compatible video track.',
    'decoder.video_vp9_unsupported' =>
      'VP9 currently requires fixed-size Profile 0, 8-bit SDR visible frames without superframes. Try another video track.',
    'policy.vp9_unsupported' =>
      'VP9 currently supports seekable Matroska or WebM VOD without strict networking or buffer policies.',
    'decoder.audio_vorbis_unsupported' =>
      'Vorbis requires valid Vorbis I headers, mono or stereo at 44.1 or 48 kHz, and zero CodecDelay. Try another audio track.',
    'decoder.audio_vorbis_failed' =>
      'The Vorbis audio packet or timing is invalid. Try another audio track or a complete media file.',
    'policy.vorbis_unsupported' =>
      'Vorbis currently supports ordinary Matroska VOD without strict networking, buffer or hardware policies.',
    'policy.vorbis_track_switch_unsupported' =>
      'Activate or resume playback before switching a Vorbis track.',
    'decoder.audio_opus_unsupported' =>
      'Opus currently requires mapping family 0 and mono or stereo at 48 kHz. Try an AAC or FLAC audio track.',
    'decoder.audio_opus_failed' =>
      'The Opus audio packet or timing is invalid. Try another audio track or a complete media file.',
    'policy.opus_track_switch_unsupported' =>
      'Activate or resume playback before switching an Opus track.',
    'policy.opus_unsupported' =>
      'Opus currently supports ordinary Matroska VOD without managed networking, bounded buffering or hardware-required decoding.',

    'container.mp4_open_failed' =>
      'The MP4 media could not be opened. Try a complete MP4 file with supported codecs.',
    'container.avi_timing_unsupported' =>
      'The AVI video lacks supported presentation timing. Use a file with explicit timestamps or Baseline AVC without frame reordering.',
    'container.avi_open_failed' =>
      'The AVI media could not be opened. Check that the source is complete and uses supported codecs.',
    'container.avi_seek_failed' =>
      'The AVI seek failed. Try another position or a complete media file with a usable index.',
    'container.avi_malformed' =>
      'The AVI packet stream is damaged. Try a complete copy of the media.',
    'container.avi_live_unsupported' =>
      'AVI currently supports on-demand playback only. Use a supported live stream format.',
    'container.mpegts_open_failed' =>
      'The MPEG-TS media or its timeline could not be read. Check that the source contains a complete supported transport stream.',
    'container.mpegts_seek_failed' =>
      'The MPEG-TS seek could not find a usable keyframe within the bounded search. Try an earlier position or a media file with more frequent keyframes.',
    'container.mpegts_malformed' =>
      'The MPEG-TS packet stream is damaged. Try a complete copy of the media.',
    'container.mpegts_live_unsupported' =>
      'Standalone MPEG-TS currently supports on-demand playback only. Use a supported live stream format.',

    'render.audio_engine_failed' =>
      'Audio output is unavailable. Check the selected audio device and reload the media to rebuild playback.',
    'source.seek_failed' =>
      'The playback position could not be restored. Reload the source to continue.',
    'policy.video_selection_unsupported' =>
      'The requested video quality is unavailable for this source.',
    YlFailureCodes.networkProtocolUnsupported =>
      'The media transport protocol is not supported. Use a supported source protocol.',
    'network.rtmp_tls_failed' =>
      'The secure RTMP connection failed TLS verification or negotiation. Check the server certificate, hostname and TLS configuration.',
    YlFailureCodes.networkRtmpHandshakeFailed =>
      'The RTMP connection could not be established. Check the connection and server configuration, then try again.',
    YlFailureCodes.networkRtmpStreamUnavailable =>
      'The RTMP stream is unavailable. Check the stream name and whether the publisher is active.',
    YlFailureCodes.networkRtmpDisconnected =>
      'The RTMP connection was lost during playback. Check the connection and try again.',
    YlFailureCodes.networkDnsFailed =>
      'The media host could not be resolved. Check the network connection and source host configuration.',
    YlFailureCodes.networkHttpForbidden =>
      'HTTP 403: The media server refused the request. Check access credentials and request configuration.',
    'network.retry_exhausted' =>
      'The configured network retry attempts were exhausted. Check the connection and try again.',
    YlFailureCodes.loadCancelled => 'The operation was cancelled.',
    YlFailureCodes.containerRtmpTrackLayoutChanged =>
      'The RTMP track configuration changed. Reload the stream to continue playback.',
    YlFailureCodes.containerUnsupported =>
      'The media container is not supported. Try a compatible version of the media.',
    YlFailureCodes.videoConstraintsReloadRequired =>
      'Reload the DASH source with new video constraints to change or clear the limits.',
    YlFailureCodes.qualityConstraintUnsupported =>
      'The source cannot satisfy the requested video constraints. Choose compatible limits or another source.',
    YlFailureCodes.policyUnsupported =>
      'The requested playback policy is unsupported. Check the playback configuration.',
    'network.connect_timeout' =>
      'The connection to the media server timed out.',
    'network.read_timeout' => 'The media request timed out while reading.',
    'network.tls_failed' =>
      'The secure media connection failed. Check the server certificate and TLS configuration.',
    'network.connection_failed' =>
      'The connection to the media server could not be established.',
    'network.connection_lost' =>
      'The connection to the media server was interrupted.',
    'network.offline' =>
      'The network is unavailable. Check the internet connection.',
    'network.redirect_limit' =>
      'The media request exceeded the configured redirect limit.',
    'network.request' || 'network.failed' =>
      'The media request failed before a usable response was received.',
    'network.http_status' =>
      'The media server returned an unexpected HTTP response; its status is unavailable.',
    'network.response_invalid' =>
      'The media server returned an invalid response.',
    _ => _fallbackMessage,
  };
  static const _redactedCredential = '<redacted-credential>';
  static const _redactedHeader = '<redacted-header>';
  static const _redactedPath = '<redacted-path>';
  static const _redactedQuery = '<redacted-query>';
  static const _redactedUri = '<redacted-uri>';
  static const _maximumLength = 512;
  static const _httpTokenCharacters = r"A-Za-z0-9!#$%&'*+\-.^_`|~";
  static const _sensitiveNameTerm = r'(?:token|key|secret|credential|auth)';

  static const _sensitiveHeaderNamePattern =
      '(?:authorization|proxy-authorization|cookie|set-cookie|'
      '[$_httpTokenCharacters]*$_sensitiveNameTerm'
      '[$_httpTokenCharacters]*)';

  // Values can contain spaces, escaped quotes, or even unterminated quoted
  // strings. Once a credential assignment starts, do not guess its end.
  static const _credentialNamePattern =
      '[$_httpTokenCharacters]*'
      r'(?:password|passwd|credential|secret|token|key|auth)'
      '[$_httpTokenCharacters]*';
  static final RegExp _credentialAssignmentPattern = RegExp(
    '(?<![$_httpTokenCharacters])(?:'
    '["\x27]$_credentialNamePattern["\x27]\\s*[:=]|'
    '$_credentialNamePattern\\s*=)[\\s\\S]*',
    caseSensitive: false,
  );
  static const _headerValuePattern = r'[^\r\n]*(?:\r?\n[ \t]+[^\r\n]*)*';

  static final RegExp _credentialPattern = RegExp(
    r'\b(?:bearer|basic)\s+\S+|'
    '(?<![$_httpTokenCharacters])[$_httpTokenCharacters]*'
    r'(?:password|passwd|credential|secret|token|key|auth)'
    '[$_httpTokenCharacters]*\\s*[=:]\\s*\\S+|'
    r'\b[^\s:@/]+:[^\s@/]+@',
    caseSensitive: false,
  );
  static final RegExp _genericHeaderPattern = RegExp(
    '(?<![$_httpTokenCharacters])'
    '[$_httpTokenCharacters]+[ \\t]*:[ \\t]*$_headerValuePattern',
  );
  static final RegExp _lineBreakPattern = RegExp(r'[\r\n]+');
  static final RegExp _pathPattern = RegExp(
    r'(?:(?:[A-Za-z]:[\\/])|(?:~[\\/])|(?:\.\.?[\\/])|/)[^\s,;\)\]\}]+|'
    r'\b(?:[A-Za-z0-9._-]+[\\/])+(?:[A-Za-z0-9._-]+)(?::\d+(?::\d+)?)?',
  );
  static final RegExp _queryPattern = RegExp(r'\?[^\s#]*');
  static final RegExp _sensitiveHeaderPattern = RegExp(
    '(?<![$_httpTokenCharacters])'
    '$_sensitiveHeaderNamePattern[ \\t]*:[ \\t]*$_headerValuePattern',
    caseSensitive: false,
  );
  static final RegExp _stackFramePattern = RegExp(
    r'(?:^|\s)#\d+\s+|\bat\s+\S+\s*\(|'
    r'\([^\s()]+\.(?:dart|kt|java|swift|m|mm):\d+(?::\d+)?\)',
    caseSensitive: false,
    multiLine: true,
  );
  static final RegExp _uriPattern = RegExp(
    r'(?<![A-Za-z0-9+.-])'
    '(?!$_sensitiveHeaderNamePattern\\s*:)'
    r'[A-Za-z][A-Za-z0-9+.-]*:[^\s<>()\[\]{}]+',
    caseSensitive: false,
  );

  /// Produces a bounded diagnostic string with sensitive shapes removed.
  /// Credential assignments discard the remaining text because their value
  /// boundaries may be ambiguous. This heuristic is not a boundary for raw
  /// native exceptions; use [messageForCode] for those.
  static String redact(String input) {
    var output = input.replaceAll(_uriPattern, _redactedUri);
    output = output.replaceAll(
      _credentialAssignmentPattern,
      _redactedCredential,
    );
    output = output.replaceAll(_sensitiveHeaderPattern, _redactedHeader);
    output = output.replaceAll(_genericHeaderPattern, _redactedHeader);
    output = output.replaceAll(_queryPattern, _redactedQuery);
    output = output.replaceAll(_credentialPattern, _redactedCredential);
    output = output.replaceAll(_pathPattern, _redactedPath);
    output = output.replaceAll(_lineBreakPattern, ' ');
    if (output.length > _maximumLength) {
      return output.substring(0, _maximumLength);
    }
    return output;
  }

  /// Returns a safe public message, using a fixed fallback for unsafe input.
  /// Use [messageForCode] for untrusted native prose, including encoded values
  /// that cannot be recognized by shape.
  static String publicMessage(String input) {
    if (_containsUnsafeShape(input)) {
      return _fallbackMessage;
    }
    return redact(input);
  }

  static bool _containsUnsafeShape(String input) =>
      _uriPattern.hasMatch(input) ||
      _genericHeaderPattern.hasMatch(input) ||
      _credentialAssignmentPattern.hasMatch(input) ||
      _credentialPattern.hasMatch(input) ||
      _lineBreakPattern.hasMatch(input) ||
      _stackFramePattern.hasMatch(input) ||
      _queryPattern.hasMatch(input) ||
      _pathPattern.hasMatch(input);
}
