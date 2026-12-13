/// Translates sampled media positions into 100 ms danmaku buckets.
/// Large jumps and backward bucket changes restart at the destination rather
/// than replaying everything between the two positions.
class DanmakuTimeline {
  static const bucketSize = 100;
  static const _maxCatchUp = 250;
  static const _forwardDiscontinuity = 1000;

  int? _previousPosition;

  void reset() => _previousPosition = null;

  ({int first, int last, bool discontinuity})? advance(int position) {
    final previous = _previousPosition;
    _previousPosition = position;
    final bucket = position ~/ bucketSize * bucketSize;
    if (previous == null) {
      return (first: bucket, last: bucket, discontinuity: false);
    }
    final previousBucket = previous ~/ bucketSize * bucketSize;
    if (bucket == previousBucket) return null;

    final delta = position - previous;
    if (delta < 0 || delta > _maxCatchUp) {
      return (
        first: bucket,
        last: bucket,
        discontinuity: delta < 0 || delta >= _forwardDiscontinuity,
      );
    }
    return (
      first: previousBucket + bucketSize,
      last: bucket,
      discontinuity: false,
    );
  }
}
