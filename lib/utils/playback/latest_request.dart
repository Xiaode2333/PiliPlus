import 'dart:async';

/// Invalidates asynchronous work as soon as a newer selection arrives.
class LatestPlaybackRequest {
  int _generation = 0;

  int begin() => ++_generation;

  bool isCurrent(int generation) => generation == _generation;

  Future<void> _tail = Future.value();

  /// Serialize changes to a shared native player. Obsolete queued work never
  /// runs; in-flight work must check [isCurrent] at its asynchronous boundaries.
  Future<void> apply(int generation, Future<void> Function() action) {
    final result = _tail.then((_) async {
      if (isCurrent(generation)) await action();
    });
    _tail = result.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return result;
  }
}
