import 'dart:async' show unawaited;
import 'dart:io' show Platform;

import 'package:flutter/foundation.dart' show debugPrint, kDebugMode;
import 'package:media_kit/media_kit.dart';

/// The curl backend of the bundled Windows libmpv cannot import the system root
/// certificates inside the Flutter process, so every direct HTTPS stream fails.
/// FFmpeg is what the other platforms use, and `stream-lavf-o` needs it too.
Map<String, String> get platformPlayerOptions =>
    Platform.isWindows ? const {'curl-enabled': 'no'} : const {};

/// Repairs two states in which mpv keeps playing but one output is missing.
///
/// **Picture.** media_kit resets its size to 0x0 on every open and waits for a
/// `video-out-params` change. mpv only reports actual changes: if it enters the
/// next file without closing the video output first, a video with identical
/// parameters produces no event and the UI keeps hiding a picture that is being
/// rendered. libmpv does this when the previous item is slow to unload.
///
/// **Sound.** When an audio device cannot be opened (Bluetooth headphones
/// disconnecting or still reconnecting), mpv deselects the audio track and
/// never selects it again for that file.
class PlayerOutputGuard {
  PlayerOutputGuard(this._player, {this.hasVideo = true});

  final NativePlayer _player;
  final bool hasVideo;

  static const _probeInterval = Duration(milliseconds: 100);
  static const _audioInterval = Duration(seconds: 1);
  static const _maxAudioBackoff = Duration(seconds: 10);
  static const _missingVideoTimeout = Duration(seconds: 4);
  static const _staleAudioPause = Duration(seconds: 2);

  final _clock = Stopwatch()..start();
  Duration _nextVideoProbe = Duration.zero;
  Duration _nextAudioProbe = Duration.zero;
  Duration _audioBackoff = _audioInterval;
  Duration? _videoMissingSince;
  Duration? _lastPosition;
  bool _videoReselected = false;
  bool _audioDevicesChanged = false;
  Duration? _pausedAt;

  /// Call when a new source is about to be opened.
  void onOpen() {
    _nextVideoProbe = _nextAudioProbe = Duration.zero;
    _audioBackoff = _audioInterval;
    _videoMissingSince = null;
    _lastPosition = null;
    _videoReselected = false;
    _audioDevicesChanged = false;
    _pausedAt = null;
  }

  /// The set of audio devices changed. An output that was paused meanwhile may
  /// belong to a route that no longer exists, so it is rebuilt on resume.
  void onAudioDevicesChanged() {
    if (_player.disposed) return;
    if (!_player.state.playing) _audioDevicesChanged = true;
    _nextAudioProbe = Duration.zero;
    _audioBackoff = _audioInterval;
  }

  void onPaused() => _pausedAt ??= _clock.elapsed;

  void onPlaying() {
    if (_player.disposed) return;
    // Windows has no device events here, and a disconnected endpoint does not
    // always report an error. Reopening the default device takes a few
    // milliseconds, so do it whenever there was time to switch headphones.
    final pausedAt = _pausedAt;
    _pausedAt = null;
    final stale =
        Platform.isWindows &&
        pausedAt != null &&
        _clock.elapsed - pausedAt >= _staleAudioPause;
    if (_audioDevicesChanged || stale) {
      _audioDevicesChanged = false;
      // A no-op if the output is already gone; the probe below handles that.
      unawaited(_player.command(const ['ao-reload']));
    }
    // Resuming must not wait for a backoff accumulated before the pause.
    _nextAudioProbe = Duration.zero;
    _audioBackoff = _audioInterval;
  }

  /// [expectVideo] is false while the user listens to the audio only.
  void onPosition(Duration position, {bool expectVideo = true}) {
    if (_player.disposed) return;
    final advanced = _lastPosition != null && position > _lastPosition!;
    _lastPosition = position;
    if (hasVideo && expectVideo) _checkVideo(advanced);
    if (advanced && _player.state.playing) _checkAudio();
  }

  void _checkVideo(bool advanced) {
    final state = _player.state;
    if (state.width > 0 && state.height > 0) {
      _videoMissingSince = null;
      return;
    }
    final now = _clock.elapsed;
    if (now < _nextVideoProbe) return;
    _nextVideoProbe = now + _probeInterval;
    if (_syncVideoParams()) {
      _videoMissingSince = null;
      return;
    }

    // No frame reached the video output at all: select the track again once.
    final id = _firstTrack(state.tracks.video.map((e) => e.id));
    if (id == null || !advanced || !state.playing || _videoReselected) return;
    final since = _videoMissingSince ??= now;
    if (now - since < _missingVideoTimeout) return;
    _videoReselected = true;
    if (kDebugMode) debugPrint('PlayerOutputGuard: reselect video track $id');
    _player
      ..setProperty('file-local-options/vid', 'no')
      ..setProperty('file-local-options/vid', id);
  }

  /// Publishes the parameters that media_kit missed, in its own event order.
  bool _syncVideoParams() {
    String? text(String name) {
      final value = _player.getProperty('video-out-params/$name');
      return value.isEmpty ? null : value;
    }

    int? integer(String name) => int.tryParse(text(name) ?? '');
    double? real(String name) => double.tryParse(text(name) ?? '');

    final dw = integer('dw');
    final dh = integer('dh');
    if (dw == null || dh == null || dw <= 0 || dh <= 0) return false;
    final rotate = integer('rotate') ?? 0;
    final params = VideoParams(
      pixelformat: text('pixelformat'),
      hwPixelformat: text('hw-pixelformat'),
      w: integer('w'),
      h: integer('h'),
      dw: dw,
      dh: dh,
      aspect: real('aspect'),
      par: real('par'),
      colormatrix: text('colormatrix'),
      colorlevels: text('colorlevels'),
      primaries: text('primaries'),
      gamma: text('gamma'),
      sigPeak: real('sig-peak'),
      light: text('light'),
      chromaLocation: text('chroma-location'),
      rotate: rotate,
      stereoIn: text('stereo-in'),
      averageBpp: integer('average-bpp'),
      alpha: text('alpha'),
    );
    final (width, height) = rotate % 180 == 0 ? (dw, dh) : (dh, dw);
    _player.state
      ..videoParams = params
      ..width = width
      ..height = height;
    // ignore: invalid_use_of_protected_member
    final paramsController = _player.videoParamsController;
    // ignore: invalid_use_of_protected_member
    final sizeController = _player.sizeController;
    if (!paramsController.isClosed) paramsController.add(params);
    if (!sizeController.isClosed) sizeController.add((width, height));
    return true;
  }

  void _checkAudio() {
    final now = _clock.elapsed;
    if (now < _nextAudioProbe) return;
    final id = _firstTrack(_player.state.tracks.audio.map((e) => e.id));
    if (id == null || _player.getProperty('current-ao').isNotEmpty) {
      _audioBackoff = _audioInterval;
      _nextAudioProbe = now + _audioInterval;
      return;
    }

    if (kDebugMode) debugPrint('PlayerOutputGuard: restore audio track $id');
    // With a filter graph the track stays selected and only rebuilding the
    // graph opens the device again; otherwise the track itself was dropped.
    final graph = _player.getProperty('lavfi-complex');
    if (graph.isEmpty) {
      // `auto` does not select anything at runtime, an explicit id does.
      _player.setProperty('file-local-options/aid', id);
    } else {
      _player
        ..setProperty('file-local-options/lavfi-complex', '')
        ..setProperty('file-local-options/lavfi-complex', graph);
    }
    _nextAudioProbe = now + _audioBackoff;
    final doubled = _audioBackoff * 2;
    _audioBackoff = doubled > _maxAudioBackoff ? _maxAudioBackoff : doubled;
  }

  static String? _firstTrack(Iterable<String> ids) {
    for (final id in ids) {
      if (id != 'auto' && id != 'no') return id;
    }
    return null;
  }
}
