import 'dart:async';

import 'package:PiliPlus/utils/playback/latest_request.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'late preparation cannot publish after a different video is selected',
    () async {
      final requests = LatestPlaybackRequest();
      final started = Completer<void>();
      final oldPreparation = Completer<void>();
      final opened = <int>[];
      final a = requests.begin();
      final first = requests.apply(a, () async {
        started.complete();
        await oldPreparation.future;
        if (requests.isCurrent(a)) opened.add(1);
      });
      await started.future;

      final b = requests.begin();
      final second = requests.apply(b, () async => opened.add(2));
      final c = requests.begin();
      final third = requests.apply(c, () async => opened.add(3));
      oldPreparation.complete();
      await Future.wait([first, second, third]);
      expect(opened, [3]);
    },
  );

  test('a failed native open does not stop subsequent selections', () async {
    final requests = LatestPlaybackRequest();
    final failure = requests.apply(requests.begin(), () async {
      throw StateError('native open failed');
    });
    await expectLater(failure, throwsStateError);
    var opened = false;
    await requests.apply(requests.begin(), () async => opened = true);
    expect(opened, isTrue);
  });
}
