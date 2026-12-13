// Run with `dart tool/playback_transport_check.dart` (no Flutter runner needed).
// ignore_for_file: avoid_print, avoid_relative_lib_imports
import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import '../lib/utils/playback/cdn_probe.dart';
import '../lib/utils/playback/range_proxy.dart';

void check(bool condition, String message) {
  if (!condition) throw StateError(message);
}

class Origin {
  static int totalActive = 0;
  static int totalPeak = 0;
  late final HttpServer server;
  final data = Uint8List.fromList(
    List.generate(1024 * 1024, (i) => (i * 31 + i ~/ 256) % 256),
  );
  String? etag = '"same-object"';
  int delayMs = 20;
  int metadataDelayMs = 0;
  int bytesPerSecond = 0;
  bool ignoreRange = false;
  bool wrongRange = false;
  bool failChunks = false;
  bool changeTag = false;
  bool truncate = false;
  Future<void>? firstChunkGate;
  int? stalledBodyStart;
  final stalledBodyStarted = Completer<void>();
  final stalledBodyDisconnected = Completer<void>();
  final _stalledSockets = <Socket>{};
  int active = 0;
  int peak = 0;
  int chunks = 0;
  final requested = <int>[];
  final queries = <String>[];
  final headers = <String?>[];

  String get url => 'http://127.0.0.1:${server.port}/video.m4s?sig=one%2btwo';

  Future<void> start() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      final response = request.response;
      try {
        queries.add(request.uri.query);
        headers.add(request.headers.value('referer'));
        if (request.uri.path == '/forbidden') {
          response.statusCode = 403;
          await response.close();
          return;
        }
        if (request.uri.path == '/hang') {
          await Future<void>.delayed(const Duration(milliseconds: 600));
          await response.close();
          return;
        }
        final m = RegExp(r'bytes=(\d+)-(\d+)')
            .firstMatch(request.headers.value('range') ?? '');
        final start = ignoreRange || m == null ? 0 : int.parse(m[1]!);
        final end = ignoreRange || m == null
            ? data.length - 1
            : min(data.length - 1, int.parse(m[2]!));
        final metadata = start == 0 && end == 0;
        if (metadata && metadataDelayMs > 0) {
          await Future<void>.delayed(Duration(milliseconds: metadataDelayMs));
        }
        if (!metadata) {
          active++;
          totalActive++;
          totalPeak = max(totalPeak, totalActive);
          peak = max(peak, active);
          chunks++;
          requested.add(start);
          await Future<void>.delayed(Duration(milliseconds: delayMs));
        }
        try {
          if (start == 0 && !metadata && firstChunkGate != null) {
            await firstChunkGate;
          }
          if (failChunks && !metadata) {
            response.statusCode = 503;
            await response.close();
            return;
          }
          response.statusCode = ignoreRange ? 200 : 206;
          if (!ignoreRange) {
            response.headers.set(
              'content-range',
              'bytes ${wrongRange && !metadata ? start + 1 : start}-$end/${data.length}',
            );
          }
          if (etag != null) {
            response.headers.set(
              'etag',
              changeTag && !metadata ? '"changed"' : etag!,
            );
          }
          response.headers.set('content-type', 'video/mp4');
          response.contentLength = end - start + 1;
          if (start == stalledBodyStart && !metadata) {
            // Send valid headers and one byte, then wait for the proxy to
            // disconnect without ever sending the rest of the declared body.
            final socket = await response.detachSocket(writeHeaders: false);
            _stalledSockets.add(socket);
            socket.write('HTTP/1.1 206 Partial Content\r\n');
            response.headers.forEach((name, values) {
              for (final value in values) {
                socket.write('$name: $value\r\n');
              }
            });
            socket
              ..write('\r\n')
              ..add(Uint8List.sublistView(data, start, start + 1));
            await socket.flush();
            void disconnected() {
              _stalledSockets.remove(socket);
              socket.destroy();
              if (!stalledBodyDisconnected.isCompleted) {
                stalledBodyDisconnected.complete();
              }
            }

            socket.listen(
              (_) {},
              onDone: disconnected,
              onError: (Object _) => disconnected(),
            );
            if (!stalledBodyStarted.isCompleted) stalledBodyStarted.complete();
          } else if (truncate && !metadata) {
            response.add(Uint8List.sublistView(data, start, start + 1));
            await response.flush();
            final socket = await response.detachSocket();
            socket.destroy();
          } else {
            if (bytesPerSecond > 0 && !metadata) {
              await Future<void>.delayed(
                Duration(
                  microseconds: ((end - start + 1) * 1000000 / bytesPerSecond)
                      .ceil(),
                ),
              );
            }
            response.add(Uint8List.sublistView(data, start, end + 1));
            await response.close();
          }
        } finally {
          if (!metadata) {
            active--;
            totalActive--;
          }
        }
      } catch (_) {
        try {
          await response.close();
        } catch (_) {}
      }
    });
  }

  Future<void> close() async {
    await server.close(force: true);
    for (final socket in _stalledSockets) {
      socket.destroy();
    }
    _stalledSockets.clear();
  }
}

Future<(int, Uint8List, HttpHeaders)> read(
  String url, {
  String? range,
  String method = 'GET',
}) async {
  final client = HttpClient();
  try {
    final request = await client.openUrl(method, Uri.parse(url));
    if (range != null) request.headers.set('range', range);
    final response = await request.close().timeout(const Duration(seconds: 4));
    final bytes = BytesBuilder();
    await for (final part in response.timeout(const Duration(seconds: 4))) {
      bytes.add(part);
    }
    return (response.statusCode, bytes.takeBytes(), response.headers);
  } finally {
    client.close(force: true);
  }
}

void sameBytes(List<int> actual, List<int> expected, String message) {
  check(
    actual.length == expected.length,
    '$message: length ${actual.length} != ${expected.length}',
  );
  for (var i = 0; i < actual.length; i++) {
    check(actual[i] == expected[i], '$message: byte $i');
  }
}

Future<int> benchmark(Origin origin, int connections) async {
  final transport = PlaybackRangeProxy(
    connections: connections,
    chunkSize: 65536,
    cacheChunks: 8,
  );
  try {
    final url = await transport.add(origin.url);
    final watch = Stopwatch()..start();
    final result = await read(url, range: 'bytes=0-524287');
    sameBytes(result.$2, origin.data.sublist(0, 524288), 'benchmark integrity');
    return watch.elapsedMilliseconds;
  } finally {
    transport.close();
  }
}

Future<void> main() async {
  final origins = <Origin>[];
  final transports = <PlaybackRangeProxy>[];
  Future<Origin> origin() async {
    final value = Origin();
    origins.add(value);
    await value.start();
    return value;
  }

  PlaybackRangeProxy transport() {
    final value = PlaybackRangeProxy(
      chunkSize: 65536,
      cacheChunks: 8,
      headers: {'referer': 'https://www.bilibili.com'},
    );
    transports.add(value);
    return value;
  }

  try {
    final a = await origin();
    final p = transport();
    final url = await p.add(a.url);
    check(url != a.url, 'Range origin should use loopback');
    var result = await read(url, range: 'bytes=123-150777');
    check(
      result.$1 == 206 &&
          result.$3.value('content-range') == 'bytes 123-150777/1048576',
      'Range response headers',
    );
    sameBytes(
      result.$2,
      a.data.sublist(123, 150778),
      'unaligned multi-block Range',
    );
    final before = a.chunks;
    await read(url, range: 'bytes=200-300');
    check(a.chunks == before, 'recent backseek should hit cache');
    result = await read(url, range: 'bytes=-117');
    sameBytes(result.$2, a.data.sublist(a.data.length - 117), 'suffix Range');
    result = await read(url, range: 'bytes=1048500-');
    sameBytes(result.$2, a.data.sublist(1048500), 'open-ended Range');
    check((await read(url, method: 'HEAD')).$2.isEmpty, 'HEAD has no body');
    check(
      (await read(url, range: 'bytes=9999999-')).$1 == 416,
      'out-of-bounds Range',
    );
    check(
      (await read(url, range: 'bytes=0-1,3-4')).$1 == 416,
      'multipart is rejected',
    );
    check((await read(url, range: 'bytes=9-2')).$1 == 416, 'reversed Range');
    check((await read(url, method: 'POST')).$1 == 405, 'unsupported method');
    check(
      (await read(url.replaceFirst('/media', '/other'))).$1 == 404,
      'unregistered route',
    );
    result = await read(url);
    sameBytes(result.$2, a.data, 'complete body');
    check(p.cachedBytes <= 8 * 65536, 'LRU cache bound');
    check(
      a.queries.every((q) => q == Uri.parse(a.url).query),
      'signed query must be preserved',
    );
    check(
      a.headers.every((h) => h == 'https://www.bilibili.com'),
      'media headers forwarded',
    );
    print(
      'PASS Range, HEAD, suffix, seek cache, invalid requests, signed URL, memory cap',
    );

    final noRange = await origin()
      ..ignoreRange = true;
    check(
      await transport().add(noRange.url) == noRange.url,
      '200 origins must fall back direct',
    );
    final weak = await origin()
      ..etag = 'W/"weak"';
    final other = await origin();
    final weakUrl = await transport().add(
      weak.url,
      alternatives: {other.url: 10000000},
    );
    await read(weakUrl, range: 'bytes=0-131071');
    check(other.chunks == 0, 'weak validator cannot mix origins');
    print('PASS unsupported Range fallback and weak ETag isolation');

    final fast = await origin()
      ..delayMs = 25;
    final slow = await origin()
      ..delayMs = 150;
    const probe = CdnProbe();
    final selected = await probe.select([
      slow.url,
      fast.url,
    ], fallback: slow.url);
    check(
      selected == fast.url,
      'auto selection must prefer actual faster download',
    );
    final badUrl = Uri.parse(fast.url).replace(path: '/forbidden').toString();
    check(
      await probe.select([badUrl], fallback: fast.url) == fast.url,
      'all probes fail fallback',
    );
    final hangUrl = Uri.parse(fast.url).replace(path: '/hang').toString();
    final deadline = Stopwatch()..start();
    await probe.select(
      List.generate(20, (i) => '$hangUrl&n=$i'),
      fallback: fast.url,
      budget: const Duration(milliseconds: 100),
    );
    check(deadline.elapsedMilliseconds < 500, 'probe has one global deadline');
    print('PASS fastest selection, failure fallback, global probe deadline');

    final single = await benchmark(slow, 1);
    final parallel = await benchmark(slow, 4);
    check(
      parallel * 1.7 < single,
      'parallel improvement: single=$single parallel=$parallel',
    );
    check(slow.peak <= 4, 'per-resource connection cap');
    print(
      'PASS synthetic benchmark: 1 connection ${single}ms; 4 connections ${parallel}ms (${(single / parallel).toStringAsFixed(2)}x)',
    );

    final primary = await origin();
    final backup = await origin();
    final mixed = transport();
    final mixedUrl = await mixed.add(
      primary.url,
      alternatives: {primary.url: 1000000, backup.url: 1000000},
    );
    result = await read(mixedUrl, range: 'bytes=0-524287');
    sameBytes(
      result.$2,
      primary.data.sublist(0, 524288),
      'multi-origin integrity',
    );
    check(
      primary.chunks > 0 && backup.chunks > 0,
      'equal-speed origins should both serve chunks',
    );

    final mismatched = await origin()
      ..etag = '"different-object"';
    final safeUrl = await transport().add(
      primary.url,
      alternatives: {mismatched.url: 999999999},
    );
    await read(safeUrl, range: 'bytes=0-131071');
    check(mismatched.chunks == 0, 'different ETag must never be mixed');
    print('PASS multi-CDN data integrity and mismatched object rejection');

    final preferred = await origin();
    final uncompetitive = await origin();
    final concentratedUrl = await transport().add(
      preferred.url,
      alternatives: {preferred.url: 10000000, uncompetitive.url: 100},
    );
    await read(concentratedUrl, range: 'bytes=0-524287');
    check(
      preferred.peak == 4 && uncompetitive.chunks == 0,
      'four connections may concentrate on the fastest CDN',
    );

    final shared = transport();
    final media = await Future.wait([
      shared.add(primary.url),
      shared.add(backup.url),
    ]);
    Origin.totalPeak = 0;
    await Future.wait(media.map((url) => read(url, range: 'bytes=0-524287')));
    check(
      Origin.totalPeak <= 4,
      'audio and video must share one four-connection cap',
    );
    check(shared.cachedBytes <= 2 * 8 * 65536, 'combined cache bound');
    print('PASS same-CDN concentration and shared audio/video connection cap');

    final seeking = await origin()
      ..delayMs = 80;
    final seekUrl = await transport().add(seeking.url);
    final seekClient = HttpClient();
    final seekRequest = await seekClient.getUrl(Uri.parse(seekUrl));
    final seekResponse = await seekRequest.close();
    await seekResponse.first;
    seekClient.close(force: true);
    final seekResult = await read(seekUrl, range: 'bytes=950000-950099');
    sameBytes(
      seekResult.$2,
      seeking.data.sublist(950000, 950100),
      'seek priority',
    );
    check(
      seeking.requested.contains(14 * 65536),
      'new seek window is downloaded',
    );
    print('PASS disconnect and jump to new playback window');

    final failing = await origin()
      ..failChunks = true;
    final reliable = await origin();
    final retryUrl = await transport().add(
      failing.url,
      alternatives: {failing.url: 100000000, reliable.url: 1000000},
    );
    result = await read(retryUrl, range: 'bytes=0-131071');
    sameBytes(
      result.$2,
      reliable.data.sublist(0, 131072),
      'failed origin reroutes to validated alternate',
    );
    check(
      failing.chunks > 0 && reliable.chunks > 0,
      'source failover exercised',
    );
    print('PASS failed source cooldown and alternate retry');

    const testDeadline = Duration(seconds: 2);
    final stalled = await origin()
      ..stalledBodyStart = 0;
    final healthy = await origin();
    final bodyTimeout = PlaybackRangeProxy(
      connections: 1,
      chunkSize: 65536,
      timeout: const Duration(milliseconds: 250),
    );
    transports.add(bodyTimeout);
    final bodyTimeoutUrl = await bodyTimeout.add(
      stalled.url,
      alternatives: {stalled.url: 100000000, healthy.url: 1000000},
    );
    result = await read(bodyTimeoutUrl, range: 'bytes=0-99').timeout(
      testDeadline,
      onTimeout: () => throw StateError('stalled body must time out and retry'),
    );
    sameBytes(result.$2, healthy.data.sublist(0, 100), 'body timeout failover');
    check(
      stalled.stalledBodyStarted.isCompleted &&
          stalled.chunks == 1 &&
          healthy.chunks == 1,
      'failover exercised after valid headers and a partial body',
    );
    await stalled.stalledBodyDisconnected.future.timeout(testDeadline);
    print('PASS stalled response body times out, disconnects and retries');

    final firstChunkGate = Completer<void>();
    final stalledPrefetch = await origin()
      ..firstChunkGate = firstChunkGate.future
      ..stalledBodyStart = 65536;
    final seekTransport = PlaybackRangeProxy(connections: 2, chunkSize: 65536);
    transports.add(seekTransport);
    final stalledPrefetchUrl = await seekTransport.add(stalledPrefetch.url);
    final previousRead = read(stalledPrefetchUrl, range: 'bytes=0-131071')
        .then<void>(
          (_) {},
          onError: (Object _) {},
        );
    try {
      // Hold the demanded first block so the stalled second block is still
      // only prefetch when a new, distant Range request arrives.
      await stalledPrefetch.stalledBodyStarted.future.timeout(testDeadline);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      final seek = await read(stalledPrefetchUrl, range: 'bytes=950000-950099')
          .timeout(
            testDeadline,
            onTimeout: () =>
                throw StateError('seek must reclaim prefetch slot'),
          );
      sameBytes(seek.$2, stalledPrefetch.data.sublist(950000, 950100), 'seek');
      await stalledPrefetch.stalledBodyDisconnected.future.timeout(
        testDeadline,
      );
    } finally {
      seekTransport.close();
      firstChunkGate.complete();
      await previousRead;
    }
    print('PASS seek cancels a stalled prefetch body and frees its slot');

    for (final mode in ['wrongRange', 'changedTag', 'truncated']) {
      final broken = await origin();
      if (mode == 'wrongRange') broken.wrongRange = true;
      if (mode == 'changedTag') broken.changeTag = true;
      if (mode == 'truncated') broken.truncate = true;
      final brokenUrl = await transport().add(broken.url);
      var rejected = false;
      try {
        await read(brokenUrl, range: 'bytes=0-99');
      } catch (_) {
        rejected = true;
      }
      check(rejected, '$mode must not be returned as successful media');
    }
    print('PASS wrong Range, changed validator, truncated body rejection');
    final startup = await origin()
      ..delayMs = 0;
    final sample = await const CdnProbe().measure(
      startup.url,
      sampleBytes: 16384,
    );
    check(sample?.sample != null, 'valid range retains startup bytes');
    final optimized = PlaybackRangeProxy();
    transports.add(optimized);
    final countBefore = startup.queries.length;
    final cachedUrl = await optimized.add(
      startup.url,
      initialSample: sample!.sample,
    );
    check(
      startup.queries.length == countBefore,
      'sample skips duplicate metadata request',
    );
    var cachedRead = await read(cachedUrl, range: 'bytes=0-99');
    sameBytes(
      cachedRead.$2,
      startup.data.sublist(0, 100),
      'sample data reused',
    );
    check(
      !startup.requested.skip(1).contains(0),
      'sample prefix is not downloaded twice',
    );
    cachedRead = await read(cachedUrl, range: 'bytes=16000-900000');
    sameBytes(
      cachedRead.$2,
      startup.data.sublist(16000, 900001),
      'small/large boundary with short sample',
    );
    cachedRead = await read(cachedUrl, range: 'bytes=500000-520000');
    sameBytes(
      cachedRead.$2,
      startup.data.sublist(500000, 520001),
      'seek at adaptive chunk boundary',
    );

    final stalledBackup = await origin()
      ..metadataDelayMs = 1200;
    final nonblocking = transport();
    final watch = Stopwatch()..start();
    final primaryUrl = await nonblocking.add(
      startup.url,
      alternatives: {stalledBackup.url: 9999999},
    );
    await read(primaryUrl, range: 'bytes=0-99');
    check(
      watch.elapsedMilliseconds < 700,
      'slow backup must not gate first data',
    );
    nonblocking.close(); // Also cancel a pending backup identity check.

    final limited = await origin()
      ..delayMs = 0
      ..bytesPerSecond = 512 * 1024;
    final baselineWatch = Stopwatch()..start();
    await read(limited.url, range: 'bytes=0-524287');
    final baselineTime = baselineWatch.elapsedMilliseconds;
    final small = PlaybackRangeProxy();
    transports.add(small);
    final smallUrl = await small.add(limited.url);
    final smallWatch = Stopwatch()..start();
    await read(smallUrl, range: 'bytes=0-99');
    final smallTime = smallWatch.elapsedMilliseconds;
    check(
      smallTime * 3 < baselineTime,
      'startup block reduces first-data delay',
    );
    print(
      'PASS startup prefix reuse, adaptive boundaries, nonblocking backup validation',
    );
    print(
      'PASS controlled 512 KiB/s first-data benchmark: 512 KiB gate=${baselineTime}ms; small block=${smallTime}ms',
    );
    print('ALL PLAYBACK TRANSPORT CHECKS PASSED');
  } finally {
    for (final proxy in transports) {
      proxy.close();
    }
    await Future.wait(origins.map((origin) => origin.close()));
  }
}
