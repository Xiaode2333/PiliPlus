// Renders real videos through media_kit and the app's own video widget, switches
// between them the way the player does, and reads the pixels back.
//
//   flutter build windows --debug --no-pub -t tool/video_switch_probe.dart
//   piliplus.exe <media dir> <report file> [rounds] [hw|sw]
//
// The media directory needs `<name>_v.m4s` and `<name>_s.m4s` pairs.
// ignore_for_file: avoid_print
import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:ui' as ui;

import 'package:PiliPlus/plugin/pl_player/widgets/simple_video_texture.dart';
import 'package:PiliPlus/utils/playback/output_guard.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

final _mounted = ValueNotifier(false);
final _boundary = GlobalKey();
VideoController? _controller;

Future<void> main(List<String> args) async {
  WidgetsFlutterBinding.ensureInitialized();
  MediaKit.ensureInitialized();
  runApp(
    ColoredBox(
      color: const Color(0xFF000000),
      child: RepaintBoundary(
        key: _boundary,
        child: ValueListenableBuilder(
          valueListenable: _mounted,
          builder: (_, mounted, _) => mounted && _controller != null
              ? FittedBox(child: simpleVideo(controller: _controller!))
              : const SizedBox.expand(),
        ),
      ),
    ),
  );
  final report = File(args[1])..writeAsStringSync('');
  void log(String text) =>
      report.writeAsStringSync('$text\n', mode: FileMode.append, flush: true);
  try {
    await _run(
      Directory(args[0]),
      log,
      rounds: args.length > 2 ? int.parse(args[2]) : 60,
      hardware: args.length < 4 || args[3] != 'sw',
      guarded: args.length < 5 || args[4] != 'noguard',
    );
  } catch (e, s) {
    log('ERROR $e\n$s');
  }
  exit(0);
}

Future<void> _run(
  Directory media,
  void Function(String) log, {
  required int rounds,
  required bool hardware,
  required bool guarded,
}) async {
  final names = [
    for (final f in media.listSync().whereType<File>())
      if (f.path.endsWith('_v.m4s'))
        f.uri.pathSegments.last.replaceAll('_v.m4s', ''),
  ]..sort();
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  final random = Random(7);
  server.listen((request) async {
    try {
      final file = File('${media.path}/${request.uri.pathSegments.last}');
      final length = file.lengthSync();
      final range = RegExp(
        r'bytes=(\d+)-(\d*)',
      ).firstMatch(request.headers.value('range') ?? 'bytes=0-')!;
      final start = int.parse(range[1]!);
      final end = range[2]!.isEmpty ? length - 1 : int.parse(range[2]!);
      await Future<void>.delayed(Duration(milliseconds: random.nextInt(40)));
      request.response
        ..statusCode = HttpStatus.partialContent
        ..headers.set('content-range', 'bytes $start-$end/$length')
        ..contentLength = end - start + 1;
      await request.response.addStream(file.openRead(start, end + 1));
      await request.response.close();
    } catch (_) {}
  });

  log('start ${names.join(',')}');
  final player = await Player.create(
    configuration: PlayerConfiguration(
      logLevel: MPVLogLevel.error,
      options: {'video-sync': 'display-resample', 'volume': '0'},
    ),
  );
  player.setProperty('ao', 'null');
  _controller = await VideoController.create(
    player,
    configuration: VideoControllerConfiguration(
      enableHardwareAcceleration: hardware,
      androidAttachSurfaceAfterVideoParameters: false,
      hwdec: hardware ? 'auto' : null,
    ),
  );
  log('texture ${_controller!.id.value}');
  final guard = PlayerOutputGuard(player);
  if (guarded) {
    player.stream.position.listen(guard.onPosition);
    player.stream.playing.listen((e) => e ? guard.onPlaying() : null);
  }
  player.stream.log.listen((e) => log('mpv ${e.level} ${e.prefix}: ${e.text}'));

  var black = 0;
  for (var i = 0; i < rounds; i++) {
    final name = names[random.nextInt(names.length)];
    String url(String kind) =>
        'http://127.0.0.1:${server.port}/${name}_$kind.m4s?$i';
    final video = url('v'), audio = url('s');
    // Same order as onChangeEpisode -> onReset -> setDataSource -> onInit.
    unawaited(player.pause());
    _mounted.value = false;
    await Future<void>.delayed(Duration(milliseconds: random.nextInt(120)));
    if (guarded) guard.onOpen();
    await player.open(
      Media(
        'edl://!no_chapters;%${video.length}%$video;'
        '!new_stream;!no_chapters;%${audio.length}%$audio',
        extras: const {'cache-pause-initial': 'no'},
      ),
      play: false,
    );
    unawaited(player.play());
    _mounted.value = true;
    log('$i $name opened');

    final watch = Stopwatch()..start();
    while (watch.elapsedMilliseconds < 4000 &&
        player.state.position < const Duration(milliseconds: 300)) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    log('$i position ${player.state.position.inMilliseconds}');
    var level = await _brightness();
    while (level < 16 && watch.elapsedMilliseconds < 7000) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
      level = await _brightness();
    }
    final visible = level >= 16;
    if (!visible) black++;
    final rect = _controller!.rect.value;
    log(
      '$i $name visible=$visible level=$level after=${watch.elapsedMilliseconds}ms '
      'pos=${player.state.position.inMilliseconds} '
      'state=${player.state.width}x${player.state.height} '
      'vo=${player.getProperty('video-out-params/dw')}x'
      '${player.getProperty('video-out-params/dh')} '
      'rect=${rect?.width}x${rect?.height} vid=${player.getProperty('vid')} '
      'hwdec=${player.getProperty('hwdec-current')}',
    );
    // Half of the time let the video finish, as autoplay does.
    if (i.isEven) {
      await player.seek(player.state.duration - const Duration(seconds: 1));
      final end = Stopwatch()..start();
      while (!player.state.completed && end.elapsedMilliseconds < 3000) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    }
  }
  log('RESULT black=$black rounds=$rounds hardware=$hardware guarded=$guarded');
}

/// Maximum channel value over a coarse grid of the rendered boundary.
Future<int> _brightness() async {
  final object =
      _boundary.currentContext!.findRenderObject()! as RenderRepaintBoundary;
  await WidgetsBinding.instance.endOfFrame;
  final image = await object.toImage(pixelRatio: 0.25);
  final data = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
  image.dispose();
  var level = 0;
  final bytes = data!.buffer.asUint8List();
  for (var i = 0; i < bytes.length; i += 4 * 7) {
    level = max(level, max(bytes[i], max(bytes[i + 1], bytes[i + 2])));
  }
  return level;
}
