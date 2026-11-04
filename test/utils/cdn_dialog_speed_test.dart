import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:PiliPlus/models/common/video/base_quality.dart';
import 'package:PiliPlus/models/common/video/cdn_type.dart';
import 'package:PiliPlus/models/video/play/url.dart';
import 'package:PiliPlus/pages/setting/widgets/select_dialog.dart';
import 'package:PiliPlus/utils/storage.dart';
import 'package:PiliPlus/utils/video_utils.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:material_ui/material_ui.dart';

class PendingProbe {
  final RequestOptions options;
  final result = Completer<ResponseBody>();
  PendingProbe(this.options);
}

class ControlledAdapter implements HttpClientAdapter {
  final requests = <PendingProbe>[];
  var active = 0;
  var peak = 0;
  var closed = false;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) {
    final probe = PendingProbe(options);
    requests.add(probe);
    active++;
    if (active > peak) peak = active;
    unawaited(
      cancelFuture?.then((_) {
        if (!probe.result.isCompleted) {
          active--;
          probe.result.completeError(
            DioException.requestCancelled(
              requestOptions: options,
              reason: 'cancelled',
            ),
          );
        }
      }),
    );
    return probe.result.future;
  }

  void finish(PendingProbe probe, {int status = 200}) {
    active--;
    probe.result.complete(
      ResponseBody.fromBytes(
        [1, 2, 3],
        status,
        headers: {
          Headers.contentLengthHeader: ['3'],
        },
      ),
    );
  }

  @override
  void close({bool force = false}) {
    closed = true;
  }
}

void main() {
  late Directory directory;
  setUpAll(() async {
    directory = await Directory.systemTemp.createTemp('piliplus_parallel_cdn_');
    Hive.init(directory.path);
    GStorage.setting = await Hive.openBox('parallel_cdn_settings');
    VideoUtils.cdnService = CDNService.backupUrl;
    VideoUtils.disableAudioCDN = false;
  });
  tearDownAll(() async {
    await Hive.close();
    await directory.delete(recursive: true);
  });

  Future<void> open(WidgetTester tester, ControlledAdapter adapter) async {
    final dio = Dio()..httpClientAdapter = adapter;
    await tester.pumpWidget(
      MaterialApp(
        home: CdnSelectDialog(
          speedTestDio: dio,
          onMeasurement: (_) {},
          sample: VideoItem(
            id: 80,
            quality: VideoQuality.high1080,
            baseUrl: 'https://upos-sz-mirrorcos.bilivideo.com/upgcxcode/01/test.m4s?sig=abc',
          ),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 10));
    expect(find.byType(CdnSelectDialog), findsOneWidget);
  }

  testWidgets(
    'four slots run together, refill immediately, and deduplicate URLs',
    (tester) async {
      final adapter = ControlledAdapter();
      await open(tester, adapter);
      expect(adapter.requests, hasLength(4));
      expect(adapter.active, 4);
      adapter.finish(adapter.requests.first);
      await tester.pump(const Duration(milliseconds: 10));
      await tester.pump(const Duration(milliseconds: 10));
      expect(adapter.requests, hasLength(5));
      expect(adapter.active, 4);
      expect(find.textContaining('MiB/s'), findsWidgets);
      for (var round = 0; round < CDNService.values.length; round++) {
        final pending = adapter.requests
            .where((p) => !p.result.isCompleted)
            .toList();
        if (pending.isEmpty) break;
        for (final probe in pending) {
          adapter.finish(probe);
        }
        await tester.pump(const Duration(milliseconds: 10));
        await tester.pump(const Duration(milliseconds: 10));
      }
      expect(adapter.active, 0);
      expect(adapter.peak, 4);
      final urls = adapter.requests
          .map((p) => p.options.uri.toString())
          .toList();
      expect(urls.toSet(), hasLength(urls.length));
      expect(urls.length, lessThan(CDNService.values.length - 1));
      expect(find.text('等待测速'), findsNothing);
      expect(find.text('测速中…'), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'closing dialog cancels active probes and starts no queued work',
    (tester) async {
      final adapter = ControlledAdapter();
      await open(tester, adapter);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 10));
      expect(adapter.closed, isTrue);
      expect(adapter.active, 0);
      expect(adapter.requests, hasLength(4));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'timeout and HTTP failures release slots without blocking other probes',
    (tester) async {
      final adapter = ControlledAdapter();
      await open(tester, adapter);
      adapter.finish(adapter.requests.first, status: 403);
      await tester.pump(const Duration(milliseconds: 10));
      await tester.pump(const Duration(milliseconds: 10));
      expect(adapter.requests, hasLength(5));
      await tester.pump(const Duration(seconds: 3));
      await tester.pump(const Duration(milliseconds: 10));
      expect(adapter.requests.length, greaterThan(5));
      expect(adapter.active, lessThanOrEqualTo(4));
      expect(find.textContaining('测速超时'), findsWidgets);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 10));
      expect(adapter.active, 0);
      expect(tester.takeException(), isNull);
    },
  );
}
