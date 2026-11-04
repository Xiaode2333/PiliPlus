import 'dart:async';
import 'dart:io';
import 'dart:math';

/// A bounded measurement of the actual signed media URL, including startup cost.
class CdnMeasurement {
  final String url;
  final int bytes;
  final Duration elapsed;

  const CdnMeasurement(this.url, this.bytes, this.elapsed);

  double get bytesPerSecond => bytes * 1000000 / max(1, elapsed.inMicroseconds);
}

class CdnProbe {
  final Map<String, String> headers;
  final String? proxy;

  const CdnProbe({this.headers = const {}, this.proxy});

  /// Cancelling the request also bounds servers that ignore Range or stop sending.
  Future<CdnMeasurement?> measure(
    String url, {
    Duration timeout = const Duration(milliseconds: 1200),
    int sampleBytes = 256 * 1024,
  }) async {
    final client = HttpClient()..connectionTimeout = timeout;
    if (proxy != null) client.findProxy = (_) => proxy!;
    final watch = Stopwatch()..start();
    var bytes = 0;
    var timedOut = false;
    final timer = Timer(timeout, () {
      timedOut = true;
      client.close(force: true);
    });
    try {
      final uri = Uri.parse(url);
      if (uri.scheme != 'http' && uri.scheme != 'https') return null;
      final request = await client.getUrl(uri);
      headers.forEach(request.headers.set);
      request.headers
        ..set(HttpHeaders.rangeHeader, 'bytes=0-${sampleBytes - 1}')
        ..set(HttpHeaders.acceptEncodingHeader, 'identity');
      final response = await request.close();
      if (response.statusCode != 200 && response.statusCode != 206) return null;
      await for (final data in response) {
        bytes += min(data.length, sampleBytes - bytes);
        if (bytes >= sampleBytes) break;
      }
      if (bytes == 0) return null;
      return CdnMeasurement(url, bytes, watch.elapsed);
    } catch (_) {
      if (timedOut && bytes >= 16 * 1024) {
        return CdnMeasurement(url, bytes, watch.elapsed);
      }
      return null;
    } finally {
      timer.cancel();
      client.close(force: true);
    }
  }

  /// All workers share a deadline; queued candidates cannot extend startup time.
  /// A failed scan preserves the caller's working fallback.
  Future<String> select(
    Iterable<String> candidates, {
    required String fallback,
    Duration budget = const Duration(seconds: 3),
    int concurrency = 4,
    void Function(CdnMeasurement)? onMeasured,
  }) async {
    final urls = candidates.toSet().toList();
    if (urls.isEmpty) return fallback;
    final watch = Stopwatch()..start();
    var next = 0;
    CdnMeasurement? best;
    Future<void> worker() async {
      while (next < urls.length && watch.elapsed < budget) {
        final url = urls[next++];
        final remaining = budget - watch.elapsed;
        final result = await measure(
          url,
          timeout: remaining < const Duration(milliseconds: 1200)
              ? remaining
              : const Duration(milliseconds: 1200),
        );
        if (result != null) onMeasured?.call(result);
        if (result != null &&
            (best == null || result.bytesPerSecond > best!.bytesPerSecond)) {
          best = result;
        }
      }
    }

    await Future.wait(
      List.generate(min(concurrency, urls.length), (_) => worker()),
    );
    return best?.url ?? fallback;
  }
}
