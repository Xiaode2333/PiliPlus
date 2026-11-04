import 'dart:convert';
import 'dart:io';

import 'package:PiliPlus/utils/playback/cdn_history.dart';
import 'package:PiliPlus/utils/playback/cdn_probe.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';

class FakeProbe extends CdnProbe {
  final calls = <(String, Duration, int)>[];
  final failed = <String>{};

  @override
  Future<CdnMeasurement?> measure(
    String url, {
    Duration timeout = const Duration(milliseconds: 1200),
    int sampleBytes = 256 * 1024,
  }) async {
    calls.add((url, timeout, sampleBytes));
    return failed.contains(url)
        ? null
        : CdnMeasurement(url, sampleBytes, const Duration(milliseconds: 10));
  }
}

void main() {
  const old = 'https://fast.example/old.m4s?signature=old';
  const fresh = 'https://fast.example/new.m4s?signature=new%2btwo';
  const other = 'https://slow.example/new.m4s?signature=other';
  late DateTime now;
  late CdnHistory history;
  setUp(() {
    now = DateTime.utc(2026, 11, 4);
    history = CdnHistory(now: () => now)
      ..record(const CdnMeasurement(old, 1000000, Duration(seconds: 1)));
  });

  test(
    'cold restart restores rankings and checks only the new signed URL',
    () async {
      final data = jsonDecode(jsonEncode(history.toData()));
      expect(jsonEncode(data), isNot(contains('signature')));
      expect(jsonEncode(data), isNot(contains('old.m4s')));
      final restarted = CdnHistory(data: data, now: () => now);
      final probe = FakeProbe();
      final selected = await CachedCdnSelector(restarted, probe).select(
        [other, fresh],
        fallback: other,
      );
      expect(selected, fresh);
      expect(probe.calls, [(fresh, const Duration(milliseconds: 350), 16384)]);
    },
  );

  test('ranking survives closing and reopening on-disk storage', () async {
    final directory = await Directory.systemTemp.createTemp(
      'cdn_history_restart_',
    );
    try {
      Hive.init(directory.path);
      var box = await Hive.openBox('history');
      await box.put('rankings', history.toData());
      await box.flush();
      await box.close();
      box = await Hive.openBox('history');
      final restored = CdnHistory(data: box.get('rankings'), now: () => now);
      expect(restored.scores([fresh]), {fresh: 1000000});
      await box.close();
    } finally {
      await Hive.close();
      await directory.delete(recursive: true);
    }
  });

  test('video, audio and proxy routes have independent results', () {
    expect(history.scores([fresh]), {fresh: 1000000});
    expect(history.scores([fresh], isAudio: true), isEmpty);
    expect(history.scores([fresh], proxy: 'PROXY localhost:7890'), isEmpty);
    expect(history.scores(['http://fast.example/new.m4s']), isEmpty);
    expect(history.scores(['https://fast.example:444/new.m4s']), isEmpty);
  });

  test(
    'stale rankings trigger a scan and do not extend themselves forever',
    () async {
      now = now.add(const Duration(minutes: 31));
      final probe = FakeProbe();
      await CachedCdnSelector(
        history,
        probe,
      ).select([other, fresh], fallback: other);
      expect(probe.calls.first.$1, fresh);
      expect(probe.calls.every((call) => call.$3 == 65536), isTrue);
      expect(history.scores([fresh]), isNotEmpty);
      now = now.add(const Duration(hours: 25));
      expect(history.scores([fresh], maxAge: CdnHistory.retention), isEmpty);
    },
  );

  test(
    'failed cached origin is evicted and another source is selected',
    () async {
      final probe = FakeProbe()..failed.add(fresh);
      final selected = await CachedCdnSelector(history, probe).select(
        [fresh, other],
        fallback: other,
      );
      expect(selected, other);
      expect(history.scores([fresh]), isEmpty);
      expect(probe.calls.first.$3, 16384);
      expect(probe.calls.skip(1).every((call) => call.$3 == 65536), isTrue);
    },
  );

  test('all failures preserve the original fallback', () async {
    final probe = FakeProbe()..failed.addAll([fresh, other]);
    expect(
      await CachedCdnSelector(history, probe).select(
        [fresh, other],
        fallback: other,
      ),
      other,
    );
    expect(history.scores([fresh, other]), isEmpty);
  });

  test('corrupt, future and expired cache entries are ignored', () {
    expect(CdnHistory(data: 'broken').scores([fresh]), isEmpty);
    final data = history.toData();
    now = now.subtract(const Duration(seconds: 1));
    expect(CdnHistory(data: data, now: () => now).scores([fresh]), isEmpty);
    final broken = CdnHistory(
      data: {
        'version': 1,
        'entries': {
          'bad': ['invalid', 1],
          'bad2': [double.nan, 1],
          'bad3': [1, 'time'],
        },
      },
    );
    expect(broken.toData()['entries'], isEmpty);
  });

  test('cache remains bounded', () {
    for (var i = 0; i < 200; i++) {
      history.record(
        CdnMeasurement(
          'https://cdn$i.example/new.m4s',
          1,
          const Duration(seconds: 1),
        ),
      );
    }
    expect((history.toData()['entries']! as Map).length, 128);
  });
}
