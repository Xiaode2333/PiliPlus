import 'dart:async';

import 'package:PiliPlus/http/browser_ua.dart';
import 'package:PiliPlus/http/constants.dart';
import 'package:PiliPlus/http/video.dart';
import 'package:PiliPlus/models/common/video/cdn_type.dart';
import 'package:PiliPlus/models/common/video/base_quality.dart';
import 'package:PiliPlus/models/common/video/video_type.dart';
import 'package:PiliPlus/models/video/play/url.dart';
import 'package:PiliPlus/utils/storage_pref.dart';
import 'package:PiliPlus/utils/video_utils.dart';
import 'package:PiliPlus/utils/playback/cdn_probe.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart' show kDebugMode, visibleForTesting;
import 'package:material_ui/material_ui.dart';

class SelectDialog<T> extends StatelessWidget {
  final T? value;
  final String title;
  final List<(T, String)> values;
  final Widget Function(BuildContext, int)? subtitleBuilder;
  final bool toggleable;

  const SelectDialog({
    super.key,
    this.value,
    required this.values,
    required this.title,
    this.subtitleBuilder,
    this.toggleable = false,
  });

  @override
  Widget build(BuildContext context) {
    final titleMedium = TextTheme.of(context).titleMedium!;
    return AlertDialog(
      clipBehavior: Clip.hardEdge,
      title: Text(title),
      constraints: subtitleBuilder != null
          ? const BoxConstraints.tightFor(width: 320)
          : null,
      contentPadding: const EdgeInsets.symmetric(vertical: 12),
      content: Material(
        type: .transparency,
        child: SingleChildScrollView(
          child: RadioGroup<T>(
            onChanged: (v) => Navigator.of(context).pop(v ?? value),
            groupValue: value,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: List.generate(
                values.length,
                (index) {
                  final item = values[index];
                  return RadioListTile<T>(
                    toggleable: toggleable,
                    dense: true,
                    value: item.$1,
                    title: Text(
                      item.$2,
                      style: titleMedium,
                    ),
                    subtitle: subtitleBuilder?.call(context, index),
                  );
                },
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class CdnSelectDialog extends StatefulWidget {
  final BaseItem? sample;
  @visibleForTesting
  final Dio? speedTestDio;
  @visibleForTesting
  final void Function(CdnMeasurement)? onMeasurement;

  const CdnSelectDialog({
    super.key,
    this.sample,
    this.speedTestDio,
    this.onMeasurement,
  });

  @override
  State<CdnSelectDialog> createState() => _CdnSelectDialogState();
}

class _CdnSelectDialogState extends State<CdnSelectDialog> {
  late final List<ValueNotifier<String?>> _cdnResList;
  late final List<CancelToken?> _tokens;
  late final bool _cdnSpeedTest;
  bool _disposed = false;

  @override
  void initState() {
    super.initState();
    _cdnSpeedTest = Pref.cdnSpeedTest;
    if (_cdnSpeedTest) {
      _dio =
          widget.speedTestDio ??
                Dio(
                  BaseOptions(
                    connectTimeout: const Duration(seconds: 15),
                    receiveTimeout: const Duration(seconds: 15),
                  ),
                )
            ..options.headers = {
              'user-agent': BrowserUa.pc,
              'referer': HttpString.baseUrl,
            };
      final length = CDNService.values.length;
      _cdnResList = List.generate(
        length,
        (_) => ValueNotifier<String?>(null),
      );
      _tokens = List.generate(length, (_) => CancelToken());
      _cdnResList[CDNService.auto.index].value = '优先复用近期测速，过期或失效时重新测速';
      _startSpeedTest();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    if (_cdnSpeedTest) {
      for (final e in _tokens) {
        e?.cancel();
      }
      for (final notifier in _cdnResList) {
        notifier.dispose();
      }
      _dio.close(force: true);
    }
    super.dispose();
  }

  Future<BaseItem> _getSampleUrl() async {
    final result = await VideoHttp.videoUrl(
      cid: 196018899,
      bvid: 'BV1fK4y1t7hj',
      qn: VideoQuality.high1080.code,
      tryLook: false,
      videoType: VideoType.ugc,
    );
    final item = result.dataOrNull?.dash?.video?.first;
    if (item == null) throw Exception('无法获取视频流');
    return item;
  }

  Future<void> _startSpeedTest() async {
    try {
      final videoItem = widget.sample ?? await _getSampleUrl();
      await _testAllCdnServices(videoItem);
    } catch (e) {
      if (kDebugMode) debugPrint('CDN speed test failed: $e');
      if (_disposed || !mounted) return;
      for (final item in CDNService.values) {
        if (item != CDNService.auto) _handleSpeedTestError(e, item.index);
      }
    }
  }

  Future<void> _testAllCdnServices(BaseItem videoItem) async {
    if (_disposed || !mounted) return;
    // Several choices can resolve to the same signed URL. Measure it once and
    // share its result, rather than making identical downloads compete.
    final grouped = <String, List<CDNService>>{};
    for (final item in CDNService.values) {
      if (item == CDNService.auto) continue;
      try {
        final url = VideoUtils.getCdnUrl(
          videoItem.playUrls,
          defaultCDNService: item,
        );
        grouped.putIfAbsent(url, () => []).add(item);
      } catch (e) {
        _handleSpeedTestError(e, item.index);
      }
    }
    final pending = grouped.entries.toList();
    var next = 0;
    Future<void> worker() async {
      while (!_disposed && mounted && next < pending.length) {
        final entry = pending[next++];
        await _testCdnUrl(entry.key, entry.value);
      }
    }

    // Refill each slot as soon as it completes; a stalled CDN cannot block
    // other slots. Existing per-request byte and wall-time limits still apply.
    await Future.wait(
      List.generate(pending.length < 4 ? pending.length : 4, (_) => worker()),
    );
  }

  Future<void> _testCdnUrl(String url, List<CDNService> services) async {
    for (final service in services) {
      _cdnResList[service.index].value = '测速中…';
    }
    try {
      final first = services.first.index;
      await _measureDownloadSpeed(url, first);
      if (_disposed || !mounted) return;
      for (final service in services.skip(1)) {
        _cdnResList[service.index].value = _cdnResList[first].value;
      }
    } catch (e) {
      for (final service in services) {
        _handleSpeedTestError(e, service.index);
      }
    }
  }

  late final Dio _dio;

  Future<void> _measureDownloadSpeed(String url, int index) async {
    const maxSize = 1024 * 1024;
    var downloaded = 0;
    final token = _tokens[index];
    final watch = Stopwatch()..start();
    var timedOut = false;
    final timer = Timer(const Duration(seconds: 3), () {
      timedOut = true;
      token?.cancel();
    });
    try {
      await _dio.get<List<int>>(
        url,
        cancelToken: token,
        options: Options(
          responseType: ResponseType.bytes,
          headers: {'range': 'bytes=0-${maxSize - 1}'},
        ),
        onReceiveProgress: (count, _) {
          downloaded = count;
          if (count >= maxSize) token?.cancel();
        },
      );
    } on DioException catch (error) {
      if (CancelToken.isCancel(error) && downloaded == 0 && timedOut) {
        throw TimeoutException('测速超时');
      }
      if (!CancelToken.isCancel(error) || downloaded == 0) rethrow;
    } finally {
      timer.cancel();
      token?.cancel();
      _tokens[index] = null;
    }
    if (_disposed || !mounted) return;
    if (downloaded == 0) throw TimeoutException('测速超时');
    (widget.onMeasurement ?? VideoUtils.recordCdnMeasurement)(
      CdnMeasurement(url, downloaded, watch.elapsed),
    );
    _updateSpeedResult(index, downloaded, watch.elapsedMicroseconds);
  }

  void _updateSpeedResult(int index, int downloaded, int duration) {
    final speed =
        (downloaded * 1000000 / (duration == 0 ? 1 : duration) / 1048576)
            .toStringAsPrecision(3);
    _cdnResList[index].value = '${speed}MiB/s';
  }

  void _handleSpeedTestError(dynamic error, int index) {
    _tokens
      ..[index]?.cancel()
      ..[index] = null;
    if (kDebugMode) debugPrint('CDN speed test error: $error');
    if (_disposed || !mounted) return;
    final item = _cdnResList[index];
    String message;
    if (error is DioException) {
      final statusCode = error.response?.statusCode;
      if (statusCode != null && 400 <= statusCode && statusCode < 500) {
        message = '此视频可能无法替换为该CDN';
      } else {
        message = error.toString();
      }
    } else {
      message = error.toString();
    }
    if (message.isEmpty) {
      message = '测速失败';
    }
    item.value = message;
  }

  @override
  Widget build(BuildContext context) {
    return SelectDialog<CDNService>(
      title: 'CDN 设置',
      values: CDNService.values.map((i) => (i, i.desc)).toList(),
      value: VideoUtils.cdnService,
      subtitleBuilder: _cdnSpeedTest
          ? (context, index) {
              final item = _cdnResList[index];
              return ValueListenableBuilder(
                valueListenable: item,
                builder: (context, value, _) {
                  return Text(
                    value ?? '等待测速',
                    style: const TextStyle(fontSize: 13),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  );
                },
              );
            }
          : null,
    );
  }
}
