import 'dart:convert';

// This transport also runs in the standalone network verification tool.
// ignore: always_use_package_imports
import 'cdn_probe.dart';

/// Stores endpoint performance, never media paths, signatures or expired URLs.
/// Audio and each configured proxy route have independent rankings.
class CdnHistory {
  static const freshness = Duration(minutes: 30);
  static const retention = Duration(hours: 24);
  final DateTime Function() now;
  final _entries = <String, (double, DateTime)>{};

  CdnHistory({Object? data, DateTime Function()? now})
    : now = now ?? DateTime.now {
    if (data is! Map || data['version'] != 1) return;
    final entries = data['entries'];
    if (entries is! Map) return;
    for (final entry in entries.entries.take(128)) {
      final value = entry.value;
      if (entry.key is! String || value is! List || value.length != 2) continue;
      final speed = value[0];
      final time = value[1];
      if (speed is! num || !speed.isFinite || speed <= 0 || time is! int) {
        continue;
      }
      try {
        final measured = DateTime.fromMillisecondsSinceEpoch(time);
        if (_validAge(measured, retention)) {
          _entries[entry.key as String] = (speed.toDouble(), measured);
        }
      } catch (_) {
        // A malformed local cache must not prevent playback.
      }
    }
  }

  bool _validAge(DateTime measured, Duration maxAge) {
    final age = now().difference(measured);
    return !age.isNegative && age <= maxAge;
  }

  String _key(String url, bool isAudio, String? proxy) =>
      jsonEncode([proxy ?? '', isAudio, Uri.parse(url).origin]);

  Map<String, double> scores(
    Iterable<String> urls, {
    bool isAudio = false,
    String? proxy,
    Duration maxAge = freshness,
  }) => {
    for (final url in urls)
      if (_entries[_key(url, isAudio, proxy)] case final entry?)
        if (_validAge(entry.$2, maxAge)) url: entry.$1,
  };

  void record(
    CdnMeasurement result, {
    bool isAudio = false,
    String? proxy,
  }) {
    final speed = result.bytesPerSecond;
    if (!speed.isFinite || speed <= 0) return;
    final key = _key(result.url, isAudio, proxy);
    _entries.remove(key);
    _entries[key] = (speed, now());
    _entries.removeWhere((_, value) => !_validAge(value.$2, retention));
    while (_entries.length > 128) {
      _entries.remove(_entries.keys.first);
    }
  }

  void forget(String url, {bool isAudio = false, String? proxy}) =>
      _entries.remove(_key(url, isAudio, proxy));

  Map<String, Object> toData() => {
    'version': 1,
    'entries': {
      for (final entry in _entries.entries)
        entry.key: [entry.value.$1, entry.value.$2.millisecondsSinceEpoch],
    },
  };
}

/// Reuses persisted rankings with a short reachability check on the NEW signed
/// URL. An expired/failed choice returns to a bounded concurrent measurement.
class CachedCdnSelector {
  final CdnHistory history;
  final CdnProbe probe;

  CdnMeasurement? selectedMeasurement;

  CachedCdnSelector(this.history, this.probe);

  Future<String> select(
    Iterable<String> candidates, {
    required String fallback,
    bool isAudio = false,
    String? proxy,
  }) async {
    final urls = candidates.toSet().toList();
    final previous = history.scores(urls, isAudio: isAudio, proxy: proxy);
    if (previous.isNotEmpty) {
      final best = previous.entries.reduce(
        (a, b) => a.value >= b.value ? a : b,
      );
      final valid = await probe.measure(
        best.key,
        timeout: const Duration(milliseconds: 350),
        sampleBytes: 16 * 1024,
      );
      if (valid != null) {
        selectedMeasurement = valid;
        return best.key;
      }
      history.forget(best.key, isAudio: isAudio, proxy: proxy);
    }
    final ranked = history.scores(
      urls,
      isAudio: isAudio,
      proxy: proxy,
      maxAge: CdnHistory.retention,
    );
    urls.sort((a, b) => (ranked[b] ?? 0).compareTo(ranked[a] ?? 0));
    final measurements = <String, CdnMeasurement>{};
    final selected = await probe.select(
      urls,
      fallback: fallback,
      budget: const Duration(milliseconds: 700),
      sampleBytes: 64 * 1024,
      onMeasured: (result) {
        history.record(result, isAudio: isAudio, proxy: proxy);
        measurements[result.url] = result;
      },
      onFailed: (url) => history.forget(url, isAudio: isAudio, proxy: proxy),
    );
    selectedMeasurement = measurements[selected];
    return selected;
  }
}
