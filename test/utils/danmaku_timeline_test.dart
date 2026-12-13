import 'package:PiliPlus/pages/danmaku/timeline.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('fills briefly skipped position buckets without repeating the last', () {
    final timeline = DanmakuTimeline();
    expect(timeline.advance(1090), (
      first: 1000,
      last: 1000,
      discontinuity: false,
    ));
    expect(timeline.advance(1220), (
      first: 1100,
      last: 1200,
      discontinuity: false,
    ));
    expect(timeline.advance(1275), isNull);
    expect(timeline.advance(1330), (
      first: 1300,
      last: 1300,
      discontinuity: false,
    ));
  });

  test('a sparse sample does not clear comments already on screen', () {
    final timeline = DanmakuTimeline()..advance(1090);
    expect(timeline.advance(1390), (
      first: 1300,
      last: 1300,
      discontinuity: false,
    ));
  });

  test('long forward jumps and backward steps only emit the destination', () {
    final timeline = DanmakuTimeline()..advance(1090);
    expect(timeline.advance(8050), (
      first: 8000,
      last: 8000,
      discontinuity: true,
    ));
    expect(timeline.advance(7100), (
      first: 7100,
      last: 7100,
      discontinuity: true,
    ));
  });

  test('a new media generation may start at the same position', () {
    final timeline = DanmakuTimeline()..advance(1090);
    timeline.reset();
    expect(timeline.advance(1090), (
      first: 1000,
      last: 1000,
      discontinuity: false,
    ));
    expect(timeline.advance(1090), isNull);
  });
}
