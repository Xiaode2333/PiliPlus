import 'package:PiliPlus/models/common/audio_normalization.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const loudness = AudioNormalization.windowsLoudnessFilter;
  const limiter = 'alimiter=level_in=7.943:limit=1:level=0';

  test('disabling normalization preserves normal and boosted volume', () {
    expect(AudioNormalization.playbackFilters(1, normalize: false), isEmpty);
    expect(AudioNormalization.playbackFilters(2, normalize: false), limiter);
  });

  test('normalization remains active across volume and mute changes', () {
    for (final volume in [0.0, 0.6, 1.0]) {
      expect(
        AudioNormalization.playbackFilters(volume, normalize: true),
        loudness,
      );
    }
    expect(
      AudioNormalization.playbackFilters(2, normalize: true),
      '$loudness,$limiter',
    );
  });
}
