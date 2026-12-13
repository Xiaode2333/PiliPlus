import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

// This transport also runs in the standalone network verification tool.
// ignore: always_use_package_imports
import 'cdn_probe.dart';

/// Per-player loopback transport. The player chooses the playback position;
/// byte windows follow its Range requests, so VBR time/byte guesses are unnecessary.
/// Alternate origins must have the same path, length and strong ETag before
/// their chunks can be combined. Unverifiable origins remain single-source.
class PlaybackRangeProxy {
  final Map<String, String> headers;
  final String? proxy;
  final int connections;
  final int chunkSize;
  final int cacheChunks;
  final Duration timeout;
  final _resources = <String, _RangeResource>{};
  HttpServer? _server;
  Future<HttpServer>? _binding;
  int _active = 0;
  bool _closed = false;

  PlaybackRangeProxy({
    this.headers = const {},
    this.proxy,
    this.connections = 4,
    this.chunkSize = 512 * 1024,
    this.cacheChunks = 32,
    this.timeout = const Duration(seconds: 8),
  }) : assert(connections > 0),
       assert(chunkSize > 0),
       assert(cacheChunks >= connections);

  /// Unsupported/chunked origins stay direct. Never turn a 200 response into
  /// fabricated range support or silently splice a truncated/wrong range.
  Future<String> add(
    String url, {
    Map<String, double> alternatives = const {},
    CdnMediaSample? initialSample,
  }) async {
    final uri = Uri.tryParse(url);
    if (_closed ||
        uri == null ||
        (uri.scheme != 'https' && uri.scheme != 'http')) {
      return url;
    }
    final sample = initialSample;
    final reusable =
        sample != null &&
        sample.url == url &&
        sample.bytes.isNotEmpty &&
        sample.bytes.length <= min(64 * 1024, chunkSize) &&
        sample.totalLength >= sample.bytes.length &&
        DateTime.now().difference(sample.measuredAt) >= Duration.zero &&
        DateTime.now().difference(sample.measuredAt) <
            const Duration(seconds: 10);
    final resource = _RangeResource(this, uri, {
      for (final entry in alternatives.entries)
        if (Uri.tryParse(entry.key) case final parsed?)
          parsed.toString(): entry.value,
    }, reusable ? sample : null);
    if (!await resource.initialize() || _closed) {
      resource.close();
      return url;
    }
    try {
      _binding ??= HttpServer.bind(InternetAddress.loopbackIPv4, 0).then((
        server,
      ) {
        server.listen(_handle);
        return server;
      });
      _server = await _binding;
      if (_closed) {
        resource.close();
        await _server?.close(force: true);
        return url;
      }
      final random = Random.secure();
      final token = List.generate(
        24,
        (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
      ).join();
      final path = '/$token/media';
      _resources[path] = resource;
      return 'http://127.0.0.1:${_server!.port}$path';
    } catch (_) {
      resource.close();
      return url;
    }
  }

  Future<void> _handle(HttpRequest request) async {
    try {
      final resource = _resources[request.uri.path];
      if (_closed || resource == null) {
        request.response.statusCode = HttpStatus.notFound;
        await request.response.close();
        return;
      }
      await resource.serve(request);
    } catch (_) {
      // If headers have already been sent, terminate rather than marking a
      // partial body as a successful complete response. mpv can retry the Range.
      try {
        final socket = await request.response.detachSocket(writeHeaders: false);
        socket.destroy();
      } catch (_) {}
    }
  }

  void close() {
    _closed = true;
    for (final resource in _resources.values) {
      resource.close();
    }
    _resources.clear();
    unawaited(_server?.close(force: true));
    _server = null;
  }

  /// Includes both audio and video; in-flight chunks add at most 4 * chunkSize.
  int get cachedBytes => _resources.values.fold(
    0,
    (sum, resource) =>
        sum +
        resource.cache.values.fold(0, (bytes, chunk) => bytes + chunk.length),
  );

  void _pump() {
    if (_closed) return;
    final queued =
        [
          for (final resource in _resources.values)
            for (final job in resource.jobs.values)
              if (!resource.closed && !job.running && !job.cancelled)
                (resource, job),
        ]..sort((a, b) {
          if (a.$2.demanded != b.$2.demanded) return a.$2.demanded ? -1 : 1;
          return (a.$2.index - a.$1.window).abs().compareTo(
            (b.$2.index - b.$1.window).abs(),
          );
        });
    for (final entry in queued.take(max(0, connections - _active))) {
      entry.$2.running = true;
      _active++;
      unawaited(entry.$1._run(entry.$2));
    }
  }
}

class _ChunkJob {
  final int index;
  final result = Completer<Uint8List?>();
  HttpClientRequest? request;
  StreamIterator<List<int>>? body;
  bool demanded = false;
  bool cancelled = false;
  bool running = false;

  _ChunkJob(this.index);

  void abortDownload() {
    // Request.abort is a no-op once the response headers have arrived.
    // Cancelling the body iterator closes that connection and wakes moveNext.
    if (body case final iterator?) {
      iterator.cancel().ignore();
    } else {
      request?.abort();
    }
  }

  void cancel() {
    cancelled = true;
    abortDownload();
    if (!result.isCompleted) result.complete(null);
  }
}

class _RangeOrigin {
  final PlaybackRangeProxy owner;
  final Uri uri;
  late final HttpClient client;
  int length = 0;
  int active = 0;
  double speed;
  DateTime retryAfter = DateTime.fromMillisecondsSinceEpoch(0);
  String contentType = 'application/octet-stream';
  String? etag;
  String? lastModified;

  _RangeOrigin(this.owner, this.uri, this.speed) {
    client = HttpClient()
      ..autoUncompress = false
      ..connectionTimeout = owner.timeout
      ..maxConnectionsPerHost = owner.connections;
    if (owner.proxy != null) client.findProxy = (_) => owner.proxy!;
  }

  Future<bool> initialize([CdnMediaSample? sample]) async {
    if (sample != null) {
      length = sample.totalLength;
      contentType = sample.contentType;
      final tag = sample.etag;
      etag = tag != null && !tag.startsWith('W/') ? tag : null;
      lastModified = sample.lastModified;
      return true;
    }
    HttpClientRequest? request;
    final timer = Timer(
      const Duration(seconds: 2),
      () => client.close(force: true),
    );
    try {
      request = await client.getUrl(uri);
      owner.headers.forEach(request.headers.set);
      request.headers
        ..set(HttpHeaders.rangeHeader, 'bytes=0-0')
        ..set(HttpHeaders.acceptEncodingHeader, 'identity');
      final response = await request.close();
      final match = RegExp(r'^bytes 0-0/(\d+)$').firstMatch(
        response.headers.value(HttpHeaders.contentRangeHeader) ?? '',
      );
      if (response.statusCode != 206 || match == null) return false;
      length = int.parse(match[1]!);
      if (length <= 0) return false;
      contentType =
          response.headers.value(HttpHeaders.contentTypeHeader) ?? contentType;
      final tag = response.headers.value(HttpHeaders.etagHeader);
      if (tag != null && !tag.startsWith('W/')) etag = tag;
      lastModified = response.headers.value(HttpHeaders.lastModifiedHeader);
      var received = 0;
      await for (final data in response) {
        received += data.length;
        if (received > 1) return false;
      }
      return received == 1;
    } catch (_) {
      return false;
    } finally {
      timer.cancel();
      request?.abort();
    }
  }

  void close() => client.close(force: true);
}

class _RangeResource {
  final PlaybackRangeProxy owner;
  final Uri uri;
  final Map<String, double> alternatives;
  final CdnMediaSample? initialSample;
  final origins = <_RangeOrigin>[];
  final _pendingOrigins = <_RangeOrigin>{};
  Future<void>? _checkingAlternatives;
  final cache = <int, Uint8List>{};
  final jobs = <int, _ChunkJob>{};
  int window = 0;
  bool closed = false;

  _RangeResource(this.owner, this.uri, this.alternatives, this.initialSample);

  _RangeOrigin get primary => origins.first;
  int get length => primary.length;
  String get contentType => primary.contentType;

  Future<bool> initialize() async {
    final first = _RangeOrigin(
      owner,
      uri,
      alternatives[uri.toString()] ?? 1024 * 1024,
    );
    origins.add(first);
    if (!await first.initialize(initialSample) || closed) return false;
    if (initialSample case final sample?) cache[0] = sample.bytes;
    return !closed;
  }

  Future<void> _checkAlternatives() async {
    final first = primary;
    if (closed || first.etag == null) return;
    final ranked =
        alternatives.entries.where((e) => e.key != uri.toString()).toList()
          ..sort((a, b) => b.value.compareTo(a.value));
    // Validate in the background after the player starts reading. A dead
    // backup cannot hold up opening or delivering data from the primary.
    await Future.wait(
      ranked.where((e) => Uri.tryParse(e.key)?.path == uri.path).take(2).map((
        entry,
      ) async {
        final other = _RangeOrigin(owner, Uri.parse(entry.key), entry.value);
        _pendingOrigins.add(other);
        final valid = await other.initialize();
        _pendingOrigins.remove(other);
        if (!closed &&
            valid &&
            other.length == length &&
            other.etag == first.etag) {
          origins.add(other);
        } else {
          other.close();
        }
      }),
    );
  }

  // Read the MP4 header and first media packets in small validated blocks;
  // larger steady-state blocks must not gate the first decoded frame.
  int get _smallSize => min(64 * 1024, owner.chunkSize);
  int get _prefixSize => initialSample?.bytes.length ?? _smallSize;
  int get _smallBlocks => owner.chunkSize > _smallSize ? 8 : 1;
  int get _smallEnd => _prefixSize + (_smallBlocks - 1) * _smallSize;
  int _blockStart(int index) => index == 0
      ? 0
      : index < _smallBlocks
      ? _prefixSize + (index - 1) * _smallSize
      : _smallEnd + (index - _smallBlocks) * owner.chunkSize;
  int _blockIndex(int offset) => offset < _prefixSize
      ? 0
      : offset < _smallEnd
      ? 1 + (offset - _prefixSize) ~/ _smallSize
      : _smallBlocks + (offset - _smallEnd) ~/ owner.chunkSize;
  int _blockSize(int index) => index == 0
      ? _prefixSize
      : index < _smallBlocks
      ? _smallSize
      : owner.chunkSize;

  _RangeOrigin _chooseOrigin() {
    final now = DateTime.now();
    final available = origins.where((o) => !o.retryAfter.isAfter(now)).toList();
    final candidates = (available.isEmpty ? origins.toList() : available)
      ..sort(
        (a, b) =>
            (b.speed / (b.active + 1)).compareTo(a.speed / (a.active + 1)),
      );
    return candidates.first;
  }

  void _headers(
    HttpClientRequest request,
    int start,
    int end,
    _RangeOrigin origin,
  ) {
    owner.headers.forEach(request.headers.set);
    request.headers
      ..set(HttpHeaders.acceptEncodingHeader, 'identity')
      ..set(HttpHeaders.rangeHeader, 'bytes=$start-$end');
    final validator = origin.etag ?? origin.lastModified;
    if (validator != null) {
      request.headers.set(HttpHeaders.ifRangeHeader, validator);
    }
  }

  Future<void> serve(HttpRequest request) async {
    final response = request.response;
    if (request.method != 'GET' && request.method != 'HEAD') {
      response.statusCode = HttpStatus.methodNotAllowed;
      response.headers.set(HttpHeaders.allowHeader, 'GET, HEAD');
      await response.close();
      return;
    }
    final range = request.headers.value(HttpHeaders.rangeHeader);
    var start = 0;
    var end = length - 1;
    if (range != null) {
      final match = RegExp(r'^bytes=(\d*)-(\d*)$').firstMatch(range);
      var valid =
          match != null && (match[1]!.isNotEmpty || match[2]!.isNotEmpty);
      if (valid) {
        final a = int.tryParse(match[1]!);
        final b = int.tryParse(match[2]!);
        if (match[1]!.isEmpty) {
          valid = b != null && b > 0;
          if (valid) start = max(0, length - b);
        } else {
          valid = a != null && (match[2]!.isEmpty || b != null);
          if (valid) {
            start = a;
            end = min(b ?? end, end);
          }
        }
      }
      if (!valid || start >= length || start > end) {
        response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
        response.headers.set(HttpHeaders.contentRangeHeader, 'bytes */$length');
        await response.close();
        return;
      }
      response.statusCode = HttpStatus.partialContent;
      response.headers.set(
        HttpHeaders.contentRangeHeader,
        'bytes $start-$end/$length',
      );
    }
    response.headers
      ..set(HttpHeaders.contentTypeHeader, contentType)
      ..set(HttpHeaders.acceptRangesHeader, 'bytes');
    response.contentLength = end - start + 1;
    if (request.method == 'HEAD') {
      await response.close();
      return;
    }
    var disconnected = false;
    unawaited(
      response.done.then<void>(
        (_) {
          disconnected = true;
        },
        onError: (Object _) {
          disconnected = true;
        },
      ),
    );
    for (var offset = start; offset <= end && !closed && !disconnected;) {
      final index = _blockIndex(offset);
      _moveWindow(index, _blockIndex(end));
      final data = await _chunk(index);
      if (data == null || closed) {
        throw const HttpException('Range download failed');
      }
      if (disconnected) break;
      final from = offset - _blockStart(index);
      final count = min(data.length - from, end - offset + 1);
      response.add(Uint8List.sublistView(data, from, from + count));
      await response.flush();
      offset += count;
    }
    await response.close();
  }

  void _moveWindow(int index, int lastIndex) {
    window = index;
    // Abandon obsolete speculative work after a seek. Required work is bounded
    // by the connection limit and completes normally for concurrent player reads.
    for (final job in jobs.values.toList()) {
      if (!job.demanded &&
          (job.index < index || job.index >= index + owner.connections)) {
        job.cancel();
        jobs.remove(job.index);
      }
    }
    for (
      var i = index;
      i <= min(lastIndex, index + owner.connections - 1);
      i++
    ) {
      if (!cache.containsKey(i)) jobs.putIfAbsent(i, () => _ChunkJob(i));
    }
    // Demand is marked before pumping so seek requests precede read-ahead.
  }

  Future<Uint8List?> _chunk(int index) {
    _checkingAlternatives ??= _checkAlternatives();
    final hit = cache.remove(index);
    if (hit != null) {
      cache[index] = hit;
      _pump();
      return Future.value(hit);
    }
    final job = jobs.putIfAbsent(index, () => _ChunkJob(index))
      ..demanded = true;
    _pump();
    return job.result.future;
  }

  void _pump() {
    owner._pump();
  }

  Future<void> _run(_ChunkJob job) async {
    Uint8List? data;
    // Retry once; failed origins cool down so another validated source can serve it.
    for (var attempt = 0; attempt < 2 && !closed && !job.cancelled; attempt++) {
      try {
        data = await _download(job);
        break;
      } catch (_) {
        // A failing primary may need the pending identity check before retry.
        // Only the error path waits for backups; successful reads never do.
        if (attempt == 0 && !closed && !job.cancelled) {
          await _checkingAlternatives;
        }
      }
    }
    if (data != null && !closed && !job.cancelled) {
      cache[job.index] = data;
      while (cache.length > owner.cacheChunks) {
        cache.remove(cache.keys.first);
      }
    }
    if (!job.result.isCompleted) job.result.complete(data);
    if (identical(jobs[job.index], job)) jobs.remove(job.index);
    owner._active--;
    _pump();
  }

  Future<Uint8List> _download(_ChunkJob job) async {
    final start = _blockStart(job.index);
    final end = min(length - 1, start + _blockSize(job.index) - 1);
    var timedOut = false;
    final timer = Timer(owner.timeout, () {
      timedOut = true;
      job.abortDownload();
    });
    void checkStopped() {
      if (timedOut) throw TimeoutException('Range download', owner.timeout);
      if (closed || job.cancelled) throw const HttpException('Cancelled');
    }

    final origin = _chooseOrigin();
    origin.active++;
    final watch = Stopwatch()..start();
    try {
      final request = await origin.client.getUrl(origin.uri);
      job.request = request;
      checkStopped();
      _headers(request, start, end, origin);
      final response = await request.close();
      try {
        checkStopped();
        if (response.statusCode != 206 ||
            response.headers.value(HttpHeaders.contentRangeHeader) !=
                'bytes $start-$end/$length' ||
            (origin.etag != null &&
                response.headers.value(HttpHeaders.etagHeader) !=
                    origin.etag) ||
            (origin.lastModified != null &&
                origin.etag == null &&
                response.headers.value(HttpHeaders.lastModifiedHeader) !=
                    origin.lastModified)) {
          throw const HttpException(
            'Origin changed or returned an invalid Range',
          );
        }
      } catch (_) {
        // Rejected headers still leave a live response on the pooled client.
        await response.listen(null, onError: (Object _) {}).cancel();
        rethrow;
      }
      final builder = BytesBuilder(copy: false);
      final body = job.body = StreamIterator(response);
      while (await body.moveNext()) {
        checkStopped();
        final part = body.current;
        if (builder.length + part.length > end - start + 1) {
          throw const HttpException('Oversized Range');
        }
        builder.add(part);
      }
      // A cancelled iterator reports EOF; a partial or late body cannot win.
      checkStopped();
      if (builder.length != end - start + 1) {
        throw const HttpException('Truncated Range');
      }
      final measured =
          builder.length * 1000000 / max(1, watch.elapsedMicroseconds);
      origin.speed = origin.speed * 0.4 + measured * 0.6;
      return builder.takeBytes();
    } catch (_) {
      if (!job.cancelled && !closed) {
        origin
          ..speed *= 0.25
          ..retryAfter = DateTime.now().add(const Duration(seconds: 2));
      }
      rethrow;
    } finally {
      origin.active--;
      timer.cancel();
      job
        ..abortDownload()
        ..body = null
        ..request = null;
    }
  }

  void close() {
    closed = true;
    for (final job in jobs.values) {
      job.cancel();
    }
    jobs.clear();
    cache.clear();
    for (final origin in [...origins, ..._pendingOrigins]) {
      origin.close();
    }
    _pendingOrigins.clear();
  }
}
