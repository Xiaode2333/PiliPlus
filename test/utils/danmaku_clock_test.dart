import 'dart:io';

import 'package:PiliPlus/pages/danmaku/danmaku_model.dart';
import 'package:PiliPlus/pages/danmaku/view.dart';
import 'package:PiliPlus/plugin/pl_player/controller.dart';
import 'package:PiliPlus/plugin/pl_player/models/data_status.dart';
import 'package:PiliPlus/plugin/pl_player/models/play_status.dart';
import 'package:PiliPlus/utils/storage.dart';
import 'package:canvas_danmaku/canvas_danmaku.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:hive_ce/hive.dart';

class _Player implements PlPlayerController {
  @override
  int? cid = 1;
  @override
  final dataStatus = DataStatus.loaded.obs;
  @override
  final isBuffering = false.obs;
  @override
  final enableShowDanmaku = false.obs;
  @override
  PlayerStatus playerStatus = PlayerStatus.paused;
  @override
  bool get mergeDanmaku => false;
  @override
  double get playbackSpeed => 1;
  @override
  DanmakuController<DanmakuExtra>? danmakuController;

  final _statusListeners = <ValueChanged<PlayerStatus>>{};

  void setStatus(PlayerStatus status) {
    playerStatus = status;
    for (final listener in _statusListeners) {
      listener(status);
    }
  }

  @override
  void addStatusLister(ValueChanged<PlayerStatus> listener) =>
      _statusListeners.add(listener);
  @override
  void removeStatusLister(ValueChanged<PlayerStatus> listener) =>
      _statusListeners.remove(listener);
  @override
  void addPositionListener(ValueChanged<Duration> listener) {}
  @override
  void removePositionListener(ValueChanged<Duration> listener) {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  late final Directory directory;
  setUpAll(() async {
    directory = await Directory.systemTemp.createTemp('danmaku-clock');
    Hive.init(directory.path);
    GStorage.setting = await Hive.openBox('danmaku_clock_settings');
  });
  tearDownAll(() async {
    await Hive.close();
    await directory.delete(recursive: true);
  });

  testWidgets('clock requires playing, loaded matching CID and no buffering', (
    tester,
  ) async {
    final player = _Player();
    Future<void> showVideo(int cid) => tester.pumpWidget(
      MaterialApp(
        home: PlDanmaku(
          cid: cid,
          playerController: player,
          isPipMode: false,
          isFullScreen: false,
          isFileSource: false,
        ),
      ),
    );
    await showVideo(1);
    final canvas = player.danmakuController!;
    expect(canvas.running, isFalse);

    player.setStatus(PlayerStatus.playing);
    expect(canvas.running, isTrue);
    player.isBuffering.value = true;
    await tester.pump();
    expect(canvas.running, isFalse);

    player.setStatus(PlayerStatus.paused);
    player.isBuffering.value = false;
    await tester.pump();
    expect(canvas.running, isFalse);

    player.setStatus(PlayerStatus.playing);
    player.dataStatus.value = DataStatus.loading;
    await tester.pump();
    expect(canvas.running, isFalse);

    player.cid = 2;
    player.dataStatus.value = DataStatus.loaded;
    await tester.pump();
    expect(canvas.running, isFalse);

    // The same widget state continues with the next video.
    await showVideo(2);
    expect(player.danmakuController, same(canvas));
    expect(canvas.running, isTrue);

    await tester.pumpWidget(const SizedBox.shrink());
    expect(player.danmakuController, isNull);
  });
}
