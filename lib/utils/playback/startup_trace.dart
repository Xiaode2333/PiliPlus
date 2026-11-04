import 'dart:async';

import 'package:PiliPlus/utils/storage.dart';
import 'package:flutter/foundation.dart';

/// Bounded, local startup timings. Contains no media URLs, signatures or account
/// identifiers. Position advancing is observable on every load, including when
/// the native video surface is reused; it is not a screen-render measurement.
class PlaybackStartupTrace {
  final _watch = Stopwatch()..start();
  final _stages = <String, int>{};
  final _startedAt = DateTime.now().toIso8601String();
  bool complete = false;

  void mark(String stage) {
    if (!complete) _stages[stage] = _watch.elapsedMilliseconds;
  }

  void finish() {
    if (complete) return;
    mark('position_advanced');
    complete = true;
    _watch.stop();
    final entry = <String, Object>{'startedAt': _startedAt, ..._stages};
    if (kDebugMode) debugPrint('Playback startup: $entry');
    try {
      const key = 'playbackStartupTimingsV1';
      final previous = GStorage.localCache.get(key);
      final entries = previous is List
          ? previous.take(19).toList()
          : <Object>[];
      unawaited(
        GStorage.localCache
            .put(key, [entry, ...entries])
            .catchError(
              (Object _) {},
            ),
      );
    } catch (_) {
      // Diagnostic storage must never affect playback.
    }
  }
}
