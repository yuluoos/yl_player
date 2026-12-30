import 'dart:async';
import 'package:flutter/painting.dart';
import 'dash_subtitles.dart';
import 'dash_subtitle_resource.dart';
import 'package:yl_player_platform_interface/yl_player_platform_interface.dart';
import 'subtitle_document.dart';
import 'subtitle_window_loader.dart';
import 'subtitle_resource.dart';
import 'embedded_subtitle_resource.dart';

final class TextSubtitleCue {
  const TextSubtitleCue(
    this.cue,
    this.text, {
    this.elapsed = Duration.zero,
    this.onRenderFailure,
    this.presentationGeneration = 0,
  });

  /// Reports only an active cue owned by this presentation; accepts no raw error.
  final void Function()? onRenderFailure;

  /// Changes on seek, selection, offset and catalog/session replacement.
  final int presentationGeneration;
  final Duration elapsed;
  final SubtitleCue cue;
  final TextSpan text;

  /// Elapsed time only affects motion and fades. A new render generation
  /// still replaces the error callback, even for identical text.
  bool samePresentation(TextSubtitleCue other) =>
      identical(cue, other.cue) &&
      identical(text, other.text) &&
      presentationGeneration == other.presentationGeneration &&
      (elapsed == other.elapsed || !_animated(cue));
}

bool _animated(SubtitleCue cue) {
  final ass = cue.ass;
  return ass != null &&
      (ass.motion != null || ass.fadeInMs > 0 || ass.fadeOutMs > 0);
}

final class _Document {
  _Document(this.document, this.text, {this.extraInputBytes = 0});
  final int extraInputBytes;
  int get inputBytes => document.inputBytes + extraInputBytes;
  final SubtitleDocument document;
  final List<TextSpan> text;
  int get runs => text.fold<int>(0, (n, span) => n + span.children!.length);
}

/// Internal single-owner catalog. Publication happens only after complete I/O,
/// parsing and markup validation, with a separate pending replacement budget.
final class TextSubtitleRuntime {
  YlSubtitleState state = YlSubtitleState();
  Map<String, _Document> _documents = {};
  SubtitleCancellation? _pending;
  Future<void> _scanTail = Future.value();
  Future<void> _windowTail = Future.value();
  SubtitleWindowLoader? _loader;
  _Document? _window;
  String? _windowKey;
  SubtitleCancellation? _windowToken;
  Duration _position = Duration.zero;
  int _selectionGeneration = 0;
  // Retains only failed currently active cues (at most the active-cue limit).
  final _failedCues = <SubtitleCue>{};
  int? _selecting;
  void Function()? onChanged;
  void Function(YlPlayerException)? onFailure;

  /// Clear selected segmented cues immediately before a seek or owner change.
  void suspendWindow() {
    _selectionGeneration++;
    _failedCues.clear();
    _selecting = null;
    _windowToken?.cancel();
    _windowToken = null;
    _windowKey = null;
    _window = null;
  }

  /// Authoritative media positions drive prefetch; rendering remains pure.
  void updatePosition(Duration position) {
    _position = position;
    // A pending selection still needs the newest position when it commits.
    // No selected track means no window work or render failures to prune.
    if (state.selectedTrackId == null) return;
    _pruneFailedCues(position);
    if (_loader == null) return;
    // Embedded windows include lookahead. Finish the active read, then
    // fetch at the newest clock position. Explicit seeks cancel in suspendWindow.
    if (_selecting != null ||
        (_windowToken != null && _loader is! DashSubtitleWindowLoader)) {
      return;
    }
    final work = _loadWindow(position);
    unawaited(
      work.catchError((Object error) {
        // The operation itself filters cancellation and stale ownership.
      }),
    );
  }

  Future<void> _loadWindow(Duration position, {String? selection}) {
    final command = selection != null;
    final loader = _loader, id = selection ?? state.selectedTrackId;
    if (loader == null || id == null || !loader.tracks.any((t) => t.id == id)) {
      return Future.value();
    }
    final at = position - state.offset;
    final key = loader.windowKey(id, at);
    if (!command && _windowKey == key) return _windowTail;
    if (_windowToken != null) _windowKey = null;
    _windowToken?.cancel();
    final token = SubtitleCancellation();
    _windowToken = token;
    // Keep the committed selection and its time-clipped cues until a
    // replacement has passed both parsing and rendering limits.
    if (!command) _windowKey = key;
    final prior = _windowTail;
    final work = () async {
      try {
        await prior;
        token.check();
        final bytes =
            4 * 1024 * 1024 -
            _documents.values.fold<int>(0, (n, d) => n + d.inputBytes);
        final cues =
            10000 -
            _documents.values.fold<int>(
              0,
              (n, d) => n + d.document.cues.length,
            );
        final runs =
            20000 - _documents.values.fold<int>(0, (n, d) => n + d.runs);
        final document = loader is DashSubtitleWindowLoader && !command
            ? await loader.load(
                id,
                at,
                token,
                maxInputBytes: bytes,
                maxCues: cues,
                onCurrent: (current) {
                  token.check();
                  _window = _renderDocument(current, runs);
                  onChanged?.call();
                },
              )
            : await loader.load(
                id,
                at,
                token,
                maxInputBytes: bytes,
                maxCues: cues,
              );
        token.check();
        _window = _renderDocument(document, runs);
        if (command) {
          _failedCues.clear();
          _windowKey = key;
          state = state.copyWith(selectedTrackId: id);
        } else {
          onChanged?.call();
        }
      } catch (error) {
        // check() suppresses stale errors as well as stale cue publication.
        token.check();
        final failure = error is YlPlayerException
            ? error
            : subtitleFailure(
                error is SubtitleParseException
                    ? switch (error.reason) {
                        SubtitleParseReason.malformed =>
                          YlFailureCodes.subtitleMalformed,
                        SubtitleParseReason.unsupported =>
                          YlFailureCodes.subtitleUnsupported,
                        SubtitleParseReason.limitExceeded =>
                          YlFailureCodes.subtitleTooLarge,
                      }
                    : YlFailureCodes.subtitleMalformed,
              );
        if (!command) onFailure?.call(failure);
        throw failure;
      } finally {
        token.cancel();
        if (identical(_windowToken, token)) {
          _windowToken = null;
          if (!command &&
              loader is! DashSubtitleWindowLoader &&
              _position != position) {
            updatePosition(_position);
          }
        }
      }
    }();
    _windowTail = work.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return work;
  }

  Future<void> selectAt(String? id, Duration position) async {
    if (id == null || !(_loader?.tracks.any((t) => t.id == id) ?? false)) {
      select(id);
      _position = position;
      return;
    }
    final generation = ++_selectionGeneration;
    _selecting = generation;
    _position = position;
    try {
      await _loadWindow(position, selection: id);
    } finally {
      if (_selecting == generation) {
        _selecting = null;
        if (_position != position || _windowKey == null) {
          updatePosition(_position);
        }
      }
    }
  }

  void cancel() {
    _pending?.cancel();
    _pending = null;
    suspendWindow();
    _loader?.clear();
  }

  void reset() {
    cancel();
    state = YlSubtitleState();
    _documents = {};
    _loader?.clear();
    _loader = null;
  }

  Future<void> replace(List<YlExternalSubtitle> sources) async {
    cancel();
    // Pair shape is also checked here for internal callers before I/O.
    for (final source in sources) {
      if ((source.format == YlSubtitleFormat.vobsub) !=
          (source.companionSource != null)) {
        throw subtitleFailure(YlFailureCodes.subtitleMalformed);
      }
    }
    final token = SubtitleCancellation();
    _pending = token;
    final retained = state.tracks.where((t) => !t.isExternal).toList();
    if (retained.length + sources.length > 128) {
      _pending = null;
      token.cancel();
      throw subtitleFailure(YlFailureCodes.subtitleTooLarge);
    }
    final documents = {for (final t in retained) t.id: ?_documents[t.id]};
    if (sources.any((s) => retained.any((t) => t.id == s.id))) {
      _pending = null;
      token.cancel();
      throw subtitleFailure(YlFailureCodes.sourceInvalid);
    }
    var bytesLeft =
        4 * 1024 * 1024 -
        documents.values.fold<int>(0, (n, d) => n + d.inputBytes);
    var cuesLeft =
        10000 -
        documents.values.fold<int>(0, (n, d) => n + d.document.cues.length);
    var runsLeft = 20000 - documents.values.fold<int>(0, (n, d) => n + d.runs);
    var bitmapBytesLeft =
        64 * 1024 * 1024 -
        documents.values.fold<int>(0, (n, d) => n + d.document.pgsBitmapBytes);
    try {
      for (final source in sources) {
        final index = source.companionSource == null
            ? null
            : await readSubtitleResource(
                source.companionSource!,
                token,
                bytesLeft,
              );
        if (index != null) bytesLeft -= index.length;
        token.check();
        final bytes = await readSubtitleResource(
          source.source,
          token,
          bytesLeft,
        );
        token.check();
        final limits = SubtitleLimits(
          maxAssRuns: runsLeft,
          maxPgsBitmapBytes: bitmapBytesLeft,
        );
        final doc = index != null
            ? SubtitleDocument.parseVobSub(
                bytes,
                index,
                limits: limits,
                language: source.language,
              )
            : SubtitleDocument.parse(
                bytes,
                limits: limits,
                format: switch (source.format) {
                  YlSubtitleFormat.srt => SubtitleFormat.srt,
                  YlSubtitleFormat.webvtt => SubtitleFormat.webvtt,
                  YlSubtitleFormat.ass => SubtitleFormat.ass,
                  YlSubtitleFormat.ssa => SubtitleFormat.ssa,
                  YlSubtitleFormat.pgs => SubtitleFormat.pgs,
                  _ => SubtitleFormat.ttml,
                },
              );
        bitmapBytesLeft -= doc.pgsBitmapBytes;
        bytesLeft -= bytes.length;
        cuesLeft -= doc.cues.length;
        if (cuesLeft < 0) {
          throw subtitleFailure(YlFailureCodes.subtitleTooLarge);
        }
        final rendered = _renderDocument(doc, runsLeft);
        runsLeft -= rendered.runs;
        documents[source.id] = rendered;
      }
      token.check();
      suspendWindow();
      _documents = documents;
      state = state.copyWith(
        tracks: [
          ...retained,
          for (final source in sources)
            YlSubtitleTrack(
              id: source.id,
              format: source.format,
              isExternal: true,
              label: source.label,
              language: source.language,
              role: source.role,
              contentId: source.contentId,
            ),
        ],
        selectedTrackId:
            (documents.containsKey(state.selectedTrackId) ||
                retained.any((t) => t.id == state.selectedTrackId))
            ? state.selectedTrackId
            : null,
      );
    } on SubtitleParseException catch (error) {
      throw subtitleFailure(switch (error.reason) {
        SubtitleParseReason.malformed => YlFailureCodes.subtitleMalformed,
        SubtitleParseReason.unsupported => YlFailureCodes.subtitleUnsupported,
        SubtitleParseReason.limitExceeded => YlFailureCodes.subtitleTooLarge,
      });
    } finally {
      if (identical(_pending, token)) _pending = null;
      token.cancel();
    }
  }

  /// Serial file scans prevent rapid cancellation/retry from retaining many
  /// open media descriptors. The latest catalog operation wins publication.
  Future<void> discover(YlMediaSource source) {
    cancel();
    final token = SubtitleCancellation();
    _pending = token;
    final prior = _scanTail;
    final work = () async {
      try {
        await prior;
        token.check();
        final isDash =
            source.format == YlMediaFormat.dash ||
            (source.format == YlMediaFormat.automatic &&
                switch (source) {
                  YlNetworkSource() => source.uri.path.toLowerCase().endsWith(
                    '.mpd',
                  ),
                  YlFileSource() => source.path.toLowerCase().endsWith('.mpd'),
                  _ => false,
                });
        if (isDash) {
          final reader = createDashSubtitleReader(source);
          final root = await reader.root(token);
          token.check();
          final catalog = DashSubtitleCatalog.parse(root.bytes, root.location);
          _publishWindowLoader(DashSubtitleWindowLoader(catalog, reader));
          return;
        }
        SubtitleWindowLoader? indexed;
        final data = await readEmbeddedSubtitles(
          source,
          token,
          onIndexed: (loader) => indexed = loader,
        );
        token.check();
        if (indexed case final loader?) {
          _publishWindowLoader(loader);
          return;
        }
        final retained = state.tracks.where((t) => t.isExternal).toList();
        if (data.length + retained.length > 128) {
          throw subtitleFailure(YlFailureCodes.subtitleTooLarge);
        }
        final documents = {for (final t in retained) t.id: _documents[t.id]!};
        var bytesLeft =
            4 * 1024 * 1024 -
            documents.values.fold<int>(0, (n, d) => n + d.inputBytes);
        var cuesLeft =
            10000 -
            documents.values.fold<int>(0, (n, d) => n + d.document.cues.length);
        var runsLeft =
            20000 - documents.values.fold<int>(0, (n, d) => n + d.runs);
        var bitmapBytesLeft =
            64 * 1024 * 1024 -
            documents.values.fold<int>(
              0,
              (n, d) => n + d.document.pgsBitmapBytes,
            );
        for (final entry in data) {
          token.check();
          if (documents.containsKey(entry.track.id)) {
            throw subtitleFailure(YlFailureCodes.sourceInvalid);
          }
          // Zero remaining budget still allows an empty track; parse with the
          // hard ceiling then check aggregate before any publication.
          final limits = SubtitleLimits(
            maxAssRuns: runsLeft,
            maxPgsBitmapBytes: bitmapBytesLeft,
          );
          final doc = entry.track.format == YlSubtitleFormat.pgs
              ? SubtitleDocument.fromEmbeddedPgs(
                  entry.pgsPackets,
                  limits: limits,
                )
              : entry.track.format == YlSubtitleFormat.vobsub
              ? SubtitleDocument.fromEmbeddedVobSub(
                  entry.vobSubPackets,
                  codecPrivate: entry.codecPrivate!,
                  limits: limits,
                )
              : SubtitleDocument.fromEmbeddedPackets(
                  entry.packets,
                  format: switch (entry.track.format) {
                    YlSubtitleFormat.ass => SubtitleFormat.ass,
                    YlSubtitleFormat.ssa => SubtitleFormat.ssa,
                    YlSubtitleFormat.webvtt => SubtitleFormat.webvtt,
                    YlSubtitleFormat.ttml => SubtitleFormat.ttml,
                    _ => SubtitleFormat.srt,
                  },
                  codecPrivate: entry.codecPrivate,
                  sourceBytes: entry.sourceBytes,
                  limits: limits,
                );
          bitmapBytesLeft -= doc.pgsBitmapBytes;
          bytesLeft -= doc.inputBytes + entry.compressionBytes;
          cuesLeft -= doc.cues.length;
          if (bytesLeft < 0 || cuesLeft < 0) {
            throw subtitleFailure(YlFailureCodes.subtitleTooLarge);
          }
          final rendered = _renderDocument(
            doc,
            runsLeft,
            extraInputBytes: entry.compressionBytes,
          );
          runsLeft -= rendered.runs;
          documents[entry.track.id] = rendered;
        }
        token.check();
        suspendWindow();
        _loader?.clear();
        _loader = null;
        _documents = documents;
        state = state.copyWith(
          tracks: [...data.map((d) => d.track), ...retained],
          selectedTrackId: documents.containsKey(state.selectedTrackId)
              ? state.selectedTrackId
              : null,
        );
      } on SubtitleParseException catch (error) {
        throw subtitleFailure(switch (error.reason) {
          SubtitleParseReason.malformed => YlFailureCodes.subtitleMalformed,
          SubtitleParseReason.unsupported => YlFailureCodes.subtitleUnsupported,
          SubtitleParseReason.limitExceeded => YlFailureCodes.subtitleTooLarge,
        });
      } finally {
        if (identical(_pending, token)) _pending = null;
        token.cancel();
      }
    }();
    _scanTail = work.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return work;
  }

  void _publishWindowLoader(SubtitleWindowLoader loader) {
    final retained = state.tracks.where((t) => t.isExternal).toList();
    if (loader.tracks.length + retained.length > 128) {
      throw subtitleFailure(YlFailureCodes.subtitleTooLarge);
    }
    if (loader.tracks.any((t) => retained.any((r) => r.id == t.id))) {
      throw subtitleFailure(YlFailureCodes.sourceInvalid);
    }
    final selected = state.selectedTrackId;
    final tracks = [...loader.tracks, ...retained];
    suspendWindow();
    _loader?.clear();
    _loader = loader;
    _documents = {for (final t in retained) t.id: _documents[t.id]!};
    state = state.copyWith(
      tracks: tracks,
      selectedTrackId: tracks.any((t) => t.id == selected) ? selected : null,
    );
  }

  void select(String? id) {
    if (id != null && !state.tracks.any((t) => t.id == id)) {
      throw subtitleFailure(YlFailureCodes.sourceInvalid);
    }
    suspendWindow();
    state = state.copyWith(selectedTrackId: id);
  }

  void offset(Duration value) {
    suspendWindow();
    state = state.copyWith(offset: value);
    updatePosition(_position);
  }

  List<SubtitleCue> _activeCues(Duration position) =>
      (_documents[state.selectedTrackId] ?? _window)?.document.cuesAt(
        position,
        offset: state.offset,
      ) ??
      const [];

  void _pruneFailedCues(Duration position) {
    if (_failedCues.isEmpty) return;
    final active = _activeCues(position).toSet();
    _failedCues.removeWhere((cue) => !active.contains(cue));
  }

  void _renderFailed(SubtitleCue cue, int generation) {
    if (generation != _selectionGeneration ||
        !_activeCues(_position).contains(cue) ||
        !_failedCues.add(cue)) {
      return;
    }
    onFailure?.call(
      subtitleFailure(YlFailureCodes.subtitleResourceUnavailable),
    );
  }

  bool get hasSelectedDocument => _documents.containsKey(state.selectedTrackId);

  // A cold overlay can prepare one plain subtitle, never skip an active cue
  // or advance a bitmap, styled animation, or simultaneous group.
  Duration? nextPlainTextAfterGap(Duration position) {
    final doc = _documents[state.selectedTrackId]?.document;
    if (doc == null || _activeCues(position).isNotEmpty) return null;
    final offset = state.offset;
    final start = doc.nextStartAfter(position, offset: offset);
    if (start == null) return null;
    final next = doc.cuesAt(start, offset: offset);
    if (next.length != 1) return null;
    final cue = next.single;
    if (cue.pgs != null ||
        cue.ass != null ||
        cue.region != null ||
        cue.end - cue.start < const Duration(milliseconds: 250)) {
      return null;
    }
    return start;
  }

  // A handoff must replace the only visible text cue without a gap.
  // Never cross a second boundary, advance an animation or skip a short cue.
  Duration? nextTextReplacement(Duration position, Duration margin) {
    if (margin <= Duration.zero) return null;
    final doc = _documents[state.selectedTrackId]?.document;
    if (doc == null) return null;
    final offset = state.offset;
    final active = doc.cuesAt(position, offset: offset);
    if (active.length != 1) return null;
    final old = active.single;
    final end = old.end + offset;
    if (old.pgs != null ||
        _animated(old) ||
        old.end - old.start <= margin ||
        doc.nextStartAfter(position, offset: offset) != end) {
      return null;
    }
    final incoming = doc.cuesAt(end, offset: offset);
    if (incoming.length != 1 ||
        incoming.single.pgs != null ||
        _animated(incoming.single)) {
      return null;
    }
    return end;
  }

  // Only a complete document can prove the absence of an earlier boundary.
  // Segmented tracks retain the regular cadence for window prefetch.
  ({Duration? next, bool continuous}) timingAt(Duration position) {
    final id = state.selectedTrackId;
    if (id == null) return (next: null, continuous: false);
    final doc = _documents[id]?.document;
    if (doc == null) return (next: null, continuous: true);
    var next = doc.nextStartAfter(position, offset: state.offset);
    for (final cue in doc.cuesAt(position, offset: state.offset)) {
      if (_animated(cue)) return (next: null, continuous: true);
      final end = cue.end + state.offset;
      if (next == null || end < next) next = end;
    }
    return (next: next, continuous: false);
  }

  List<TextSubtitleCue> cuesAt(Duration position) {
    final doc = _documents[state.selectedTrackId] ?? _window;
    if (doc == null) return const [];
    final generation = _selectionGeneration;
    return [
      for (final cue in doc.document.cuesAt(position, offset: state.offset))
        if (!_failedCues.contains(cue))
          TextSubtitleCue(
            cue,
            doc.text[cue.ordinal],
            elapsed: position - state.offset - cue.start,
            presentationGeneration: generation,
            onRenderFailure: () => _renderFailed(cue, generation),
          ),
    ];
  }
}

_Document _renderDocument(
  SubtitleDocument doc,
  int runsLeft, {
  int extraInputBytes = 0,
}) {
  final text = <TextSpan>[];
  for (final cue in doc.cues) {
    final span = cue.pgs != null
        ? const TextSpan(children: [])
        : cue.ass != null
        ? TextSpan(
            children: [
              for (final run in cue.ass!.runs)
                TextSpan(
                  text: run.text,
                  style: TextStyle(
                    fontWeight: run.style.bold
                        ? FontWeight.bold
                        : FontWeight.normal,
                  ),
                ),
            ],
          )
        : cue.textRuns == null
        ? parseSubtitleText(cue.payload)
        : TextSpan(
            children: [
              for (final run in cue.textRuns!)
                TextSpan(
                  text: run.text,
                  style: TextStyle(
                    fontWeight: run.bold ? FontWeight.bold : FontWeight.normal,
                    fontStyle: run.italic ? FontStyle.italic : FontStyle.normal,
                    decoration: run.underline
                        ? TextDecoration.underline
                        : TextDecoration.none,
                    color: Color(run.color),
                    fontSize: run.fontSize,
                    fontFamily: run.fontFamily,
                    backgroundColor: run.backgroundColor == null
                        ? null
                        : Color(run.backgroundColor!),
                  ),
                ),
            ],
          );
    runsLeft -= span.children!.length;
    if (runsLeft < 0) {
      throw subtitleFailure(YlFailureCodes.subtitleTooLarge);
    }
    text.add(span);
  }
  return _Document(doc, text, extraInputBytes: extraInputBytes);
}

/// A deliberately closed markup subset. Never treats payload as HTML or loads
/// fonts/images. Rejects unknown tags instead of displaying raw control markup.
TextSpan parseSubtitleText(String payload) {
  if (payload.contains(r'{\')) {
    throw subtitleFailure(YlFailureCodes.subtitleUnsupported);
  }
  final spans = <TextSpan>[];
  final stack = <String>[];
  var cursor = 0;
  void malformed() => throw subtitleFailure(YlFailureCodes.subtitleMalformed);
  while (cursor < payload.length) {
    if (payload[cursor] == '<') {
      final end = payload.indexOf('>', cursor);
      if (end < 0) malformed();
      final tag = payload.substring(cursor + 1, end);
      final closing = tag.startsWith('/');
      final name = closing ? tag.substring(1) : tag;
      if (!['b', 'i', 'u'].contains(name)) {
        throw subtitleFailure(YlFailureCodes.subtitleUnsupported);
      }
      if (closing) {
        if (stack.isEmpty || stack.removeLast() != name) malformed();
      } else {
        if (stack.length >= 16) {
          throw subtitleFailure(YlFailureCodes.subtitleTooLarge);
        }
        stack.add(name);
      }
      cursor = end + 1;
      continue;
    }
    final end = payload.indexOf('<', cursor);
    final raw = payload.substring(cursor, end < 0 ? payload.length : end);
    final text = raw.replaceAllMapped(RegExp(r'&([^;\s]{1,16});'), (match) {
      final entity = match[1]!;
      const named = {
        'amp': '&',
        'lt': '<',
        'gt': '>',
        'nbsp': '\u00a0',
        'lrm': '\u200e',
        'rlm': '\u200f',
        'quot': '"',
        'apos': "'",
      };
      if (named.containsKey(entity)) return named[entity]!;
      if (!entity.startsWith('#')) {
        throw subtitleFailure(YlFailureCodes.subtitleUnsupported);
      }
      final hex = entity.startsWith('#x');
      final value = int.tryParse(
        entity.substring(hex ? 2 : 1),
        radix: hex ? 16 : 10,
      );
      if (value == null ||
          value <= 0 ||
          value > 0x10ffff ||
          (value >= 0xd800 && value <= 0xdfff)) {
        malformed();
      }
      return String.fromCharCode(value!);
    });
    spans.add(
      TextSpan(
        text: text,
        style: TextStyle(
          fontWeight: stack.contains('b') ? FontWeight.bold : FontWeight.normal,
          fontStyle: stack.contains('i') ? FontStyle.italic : FontStyle.normal,
          decoration: stack.contains('u')
              ? TextDecoration.underline
              : TextDecoration.none,
        ),
      ),
    );
    if (spans.length > 512) {
      throw subtitleFailure(YlFailureCodes.subtitleTooLarge);
    }
    cursor = end < 0 ? payload.length : end;
  }
  if (stack.isNotEmpty) malformed();
  return TextSpan(children: spans);
}
