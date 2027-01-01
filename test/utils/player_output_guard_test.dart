import 'dart:io';
import 'dart:typed_data';

import 'package:PiliPlus/utils/playback/output_guard.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/media_kit.dart';

/// Runs against a real libmpv, which is not available to plain `flutter test`:
///
/// ```text
/// PILI_TEST_LIBMPV=<dir>/libmpv-2.dll flutter test test/utils/player_output_guard_test.dart
/// ```
///
/// Media is generated locally; no video site or audible playback is involved.
void main() {
  final libmpv = Platform.environment['PILI_TEST_LIBMPV'];
  final skip = libmpv == null ? 'PILI_TEST_LIBMPV is not set' : false;
  const missingDevice = 'wasapi/{00000000-0000-0000-0000-000000000000}';

  late Directory dir;
  late String first;
  late String second;

  setUpAll(() async {
    if (libmpv == null) return;
    MediaKit.ensureInitialized(libmpv: libmpv);
    dir = await Directory.systemTemp.createTemp('pili-output-guard-');
    first = '${dir.path}/first.avi';
    second = '${dir.path}/second.avi';
    await File(first).writeAsBytes(_avi(seconds: 20, shade: 0x40));
    await File(second).writeAsBytes(_avi(seconds: 20, shade: 0xB0));
  });

  tearDownAll(() async {
    if (libmpv == null) return;
    try {
      await dir.delete(recursive: true);
    } on FileSystemException {
      // mpv releases the files a few seconds after disposal.
    }
  });

  Future<NativePlayer> create({String ao = 'null'}) async {
    final player = await Player.create(
      configuration: PlayerConfiguration(
        logLevel: MPVLogLevel.v,
        options: {'vid': 'auto', 'vo': 'null', 'ao': ao, 'volume': '0'},
      ),
    );
    player
      ..setProperty('vo', 'null')
      ..setProperty('ao', ao);
    addTearDown(player.dispose);
    return player;
  }

  PlayerOutputGuard attach(NativePlayer player, {bool hasVideo = true}) {
    final guard = PlayerOutputGuard(player, hasVideo: hasVideo);
    final subscriptions = [
      player.stream.position.listen(guard.onPosition),
      player.stream.playing.listen(
        (playing) => playing ? guard.onPlaying() : guard.onPaused(),
      ),
    ];
    addTearDown(() {
      for (final e in subscriptions) {
        e.cancel();
      }
    });
    return guard;
  }

  Future<bool> eventually(
    bool Function() condition, [
    Duration timeout = const Duration(seconds: 6),
  ]) async {
    final watch = Stopwatch()..start();
    while (watch.elapsed < timeout) {
      if (condition()) return true;
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    return condition();
  }

  Future<void> openAndPlay(NativePlayer player, String path) async {
    await player.open(Media(path), play: false);
    await player.play();
  }

  test('the guard publishes a picture size that media_kit missed', () async {
    final player = await create();
    final guard = attach(player)..onOpen();
    await openAndPlay(player, first);
    expect(await eventually(() => player.state.width == 64), isTrue);
    guard.onOpen();
    await openAndPlay(player, second);
    expect(await eventually(() => player.state.width == 64), isTrue);

    final sizes = <(int, int)>[];
    final params = <VideoParams>[];
    final subscriptions = [
      player.stream.size.listen(sizes.add),
      player.stream.videoParams.listen(params.add),
    ];
    // The state left behind when mpv had no change to report.
    player.state
      ..width = 0
      ..height = 0;
    expect(await eventually(() => player.state.width == 64), isTrue);
    expect(player.state.height, 48);
    expect(sizes, [(64, 48)]);
    expect((params.single.dw, params.single.dh), (64, 48));
    for (final e in subscriptions) {
      await e.cancel();
    }
  }, skip: skip);

  test('the guard selects a dropped video track again', () async {
    final player = await create();
    final guard = attach(player)..onOpen();
    await openAndPlay(player, first);
    expect(await eventually(() => player.state.width == 64), isTrue);
    player.setProperty('vid', 'no');
    await Future<void>.delayed(const Duration(milliseconds: 300));
    guard.onOpen();
    player.state
      ..width = 0
      ..height = 0;
    expect(
      await eventually(
        () => player.state.width == 64,
        const Duration(seconds: 8),
      ),
      isTrue,
    );
    expect(player.getProperty('vid'), '1');
  }, skip: skip);
  test('the guard leaves audio-only playback alone', () async {
    final player = await create();
    final guard = attach(player, hasVideo: false);
    guard.onOpen();
    player.setProperty('vid', 'no');
    await openAndPlay(player, first);
    await Future<void>.delayed(const Duration(seconds: 1));
    expect(player.state.width, 0);
    expect(player.getProperty('vid'), 'no');
  }, skip: skip);

  for (final graph in [false, true]) {
    test(
      'sound returns with the audio device (${graph ? 'filter graph' : 'plain track'})',
      () async {
        final player = await create(ao: 'wasapi');
        final guard = attach(player)..onOpen();
        await player.open(
          Media(
            first,
            extras: graph
                ? {'lavfi-complex': '"[aid1] dynaudnorm=g=5:f=250 [ao]"'}
                : null,
          ),
          play: false,
        );
        await player.play();
        bool hasOutput() => player.getProperty('current-ao') == 'wasapi';
        expect(await eventually(hasOutput), isTrue);

        await player.pause();
        player.setProperty('audio-device', missingDevice);
        expect(await eventually(() => !hasOutput()), isTrue);

        // Resume while the headphones are still missing, then reconnect them.
        guard.onAudioDevicesChanged();
        await player.play();
        await Future<void>.delayed(const Duration(milliseconds: 1500));
        expect(hasOutput(), isFalse);
        player.setProperty('audio-device', 'auto');
        expect(
          await eventually(hasOutput, const Duration(seconds: 12)),
          isTrue,
        );

        final position = player.state.position;
        await Future<void>.delayed(const Duration(milliseconds: 500));
        expect(player.state.position, greaterThan(position));
      },
      skip: Platform.isWindows ? skip : 'WASAPI only',
      timeout: const Timeout(Duration(seconds: 60)),
    );
  }

  test(
    'a long pause reopens the Windows output without losing the position',
    () async {
      final player = await create(ao: 'wasapi');
      final reopened = <String>[];
      final log = player.stream.log.listen((e) {
        if (e.prefix == 'ao/wasapi') reopened.add(e.text);
      });
      addTearDown(log.cancel);
      attach(player).onOpen();
      await openAndPlay(player, first);
      await eventually(() => player.state.position > Duration.zero);
      await player.pause();
      await Future<void>.delayed(const Duration(milliseconds: 500));
      reopened.clear();
      await player.play();
      await Future<void>.delayed(const Duration(milliseconds: 500));
      expect(reopened, isEmpty, reason: 'short pauses keep the output');

      await player.pause();
      await Future<void>.delayed(const Duration(milliseconds: 2500));
      reopened.clear();
      final position = player.state.position;
      await player.play();
      await Future<void>.delayed(const Duration(milliseconds: 800));
      expect(reopened, isNotEmpty);
      expect(player.getProperty('current-ao'), 'wasapi');
      expect(
        player.state.position - position,
        greaterThan(const Duration(milliseconds: 400)),
      );
    },
    skip: Platform.isWindows ? skip : 'WASAPI only',
  );

  test('resuming after a device change rebuilds a healthy output', () async {
    final player = await create();
    final guard = attach(player)..onOpen();
    await openAndPlay(player, first);
    await eventually(() => player.state.position > Duration.zero);
    await player.pause();
    guard.onAudioDevicesChanged();
    final position = player.state.position;
    await player.play();
    await Future<void>.delayed(const Duration(milliseconds: 800));
    expect(player.getProperty('current-ao'), 'null');
    expect(player.state.position, greaterThan(position));
  }, skip: skip);
}

/// Uncompressed 64x48 RGB24 video at 10 fps with silent 8 kHz PCM audio.
Uint8List _avi({required int seconds, required int shade}) {
  const width = 64, height = 48, fps = 10, rate = 8000;
  const frameSize = width * height * 3;
  const audioSize = rate ~/ fps * 2;
  final frames = seconds * fps;

  List<int> u32(int v) =>
      (ByteData(4)..setUint32(0, v, Endian.little)).buffer.asUint8List();
  List<int> u16(int v) =>
      (ByteData(2)..setUint16(0, v, Endian.little)).buffer.asUint8List();
  List<int> chunk(String id, List<int> data) => [
    ...id.codeUnits,
    ...u32(data.length),
    ...data,
  ];
  List<int> list(String type, List<int> data) =>
      chunk('LIST', [...type.codeUnits, ...data]);
  List<int> u32s(List<int> values) => [for (final v in values) ...u32(v)];

  final header = list('hdrl', [
    ...chunk(
      'avih',
      u32s([
        1000000 ~/ fps, (frameSize + audioSize) * fps, 0, 0x10, //
        frames, 0, 2, frameSize, width, height, 0, 0, 0, 0,
      ]),
    ),
    ...list('strl', [
      ...chunk('strh', [
        ...'vidsDIB '.codeUnits,
        ...u32s([0, 0, 0, 1, fps, 0, frames, frameSize, 0xFFFFFFFF, 0]),
        ...u32s([0, 0]),
      ]),
      ...chunk('strf', [
        ...u32s([40, width, height]),
        ...u16(1),
        ...u16(24),
        ...u32s([0, frameSize, 0, 0, 0, 0]),
      ]),
    ]),
    ...list('strl', [
      ...chunk('strh', [
        ...'auds'.codeUnits,
        ...u32s([1, 0, 0, 0, 1, rate, 0, seconds * rate, audioSize]),
        ...u32s([0xFFFFFFFF, 2, 0, 0]),
      ]),
      ...chunk('strf', [
        ...u16(1),
        ...u16(1),
        ...u32s([rate, rate * 2]),
        ...u16(2),
        ...u16(16),
      ]),
    ]),
  ]);

  final video = chunk('00db', List.filled(frameSize, shade));
  final audio = chunk('01wb', List.filled(audioSize, 0));
  final movie = BytesBuilder(copy: false);
  for (var i = 0; i < frames; i++) {
    movie
      ..add(video)
      ..add(audio);
  }
  return Uint8List.fromList(
    chunk('RIFF', [
      ...'AVI '.codeUnits,
      ...header,
      ...list('movi', movie.takeBytes()),
    ]),
  );
}
