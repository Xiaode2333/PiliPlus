import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

/// Verified prefix downloaded from this exact signed URL. Kept only briefly in
/// memory so selecting a CDN does not discard the bytes the player needs first.
class CdnMediaSample {
  final String url;
  final Uint8List bytes;
  final int totalLength;
  final String contentType;
  final String? etag;
  final String? lastModified;
  final DateTime measuredAt;

  CdnMediaSample({
    required this.url,
    required this.bytes,
    required this.totalLength,
    required this.contentType,
    this.etag,
    this.lastModified,
  }) : measuredAt = DateTime.now();
}

/// A bounded measurement of the actual signed media URL, including startup cost.
class CdnMeasurement {
  final String url;
  final int bytes;
  final Duration elapsed;
  final CdnMediaSample? sample;

  const CdnMeasurement(this.url, this.bytes, this.elapsed, {this.sample});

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
    final prefix = BytesBuilder(copy: false);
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
      final match = RegExp(r'^bytes 0-(\d+)/(\d+)$').firstMatch(
        response.headers.value(HttpHeaders.contentRangeHeader) ?? '',
      );
      final validRange =
          response.statusCode == 206 &&
          match != null &&
          int.parse(match[1]!) == min(sampleBytes, int.parse(match[2]!)) - 1;
      var received = 0;
      await for (final data in response) {
        received += data.length;
        if (validRange && prefix.length < sampleBytes) {
          prefix.add(
            data.sublist(0, min(data.length, sampleBytes - prefix.length)),
          );
        }
        bytes += min(data.length, sampleBytes - bytes);
        // A reusable Range must reach EOF so truncated/oversized bodies cannot
        // be passed to the transport. Servers ignoring Range remain bounded.
        if (!validRange && bytes >= sampleBytes) break;
        if (validRange && received > sampleBytes) return null;
      }
      if (bytes == 0) return null;
      final complete = validRange && received == int.parse(match[1]!) + 1;
      return CdnMeasurement(
        url,
        bytes,
        watch.elapsed,
        sample: complete
            ? CdnMediaSample(
                url: url,
                bytes: prefix.takeBytes(),
                totalLength: int.parse(match[2]!),
                contentType:
                    response.headers.contentType?.toString() ??
                    'application/octet-stream',
                etag: response.headers.value(HttpHeaders.etagHeader),
                lastModified: response.headers.value(
                  HttpHeaders.lastModifiedHeader,
                ),
              )
            : null,
      );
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
    int sampleBytes = 256 * 1024,
    void Function(CdnMeasurement)? onMeasured,
    void Function(String)? onFailed,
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
          sampleBytes: sampleBytes,
          timeout: remaining < const Duration(milliseconds: 1200)
              ? remaining
              : const Duration(milliseconds: 1200),
        );
        if (result != null) onMeasured?.call(result);
        if (result == null) onFailed?.call(url);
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
