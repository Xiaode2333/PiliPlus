import 'dart:convert';

import 'package:PiliPlus/grpc/bilibili/community/service/dm/v1.pb.dart';
import 'package:PiliPlus/pages/danmaku/controller.dart';
import 'package:PiliPlus/pages/danmaku/danmaku_model.dart';
import 'package:PiliPlus/pages/danmaku/timeline.dart';
import 'package:PiliPlus/plugin/pl_player/controller.dart';
import 'package:PiliPlus/plugin/pl_player/models/data_status.dart';
import 'package:PiliPlus/plugin/pl_player/models/play_status.dart';
import 'package:PiliPlus/plugin/pl_player/utils/danmaku_options.dart';
import 'package:PiliPlus/utils/danmaku_utils.dart';
import 'package:canvas_danmaku/canvas_danmaku.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';

/// 传入播放器控制器，监听播放进度，加载对应弹幕
class PlDanmaku extends StatefulWidget {
  final int cid;
  final PlPlayerController playerController;
  final bool isPipMode;
  final bool isFullScreen;
  final bool isFileSource;
  final Size size;

  const PlDanmaku({
    super.key,
    required this.cid,
    required this.playerController,
    this.isPipMode = false,
    required this.isFullScreen,
    required this.isFileSource,
    required this.size,
  });

  @override
  State<PlDanmaku> createState() => _PlDanmakuState();

  bool get notFullscreen => !isFullScreen || isPipMode;
}

class _PlDanmakuState extends State<PlDanmaku> {
  PlPlayerController get playerController => widget.playerController;

  late final PlDanmakuController _plDanmakuController;
  DanmakuController<DanmakuExtra>? _controller;
  final _timeline = DanmakuTimeline();
  late final Worker _bufferingWorker;
  late final Worker _dataStatusWorker;

  bool get _hasLoadedMedia =>
      playerController.cid == widget.cid && playerController.dataStatus.loaded;

  bool get _canAdvance =>
      _hasLoadedMedia &&
      playerController.playerStatus.isPlaying &&
      !playerController.isBuffering.value;

  @override
  void initState() {
    super.initState();
    _plDanmakuController = PlDanmakuController(
      widget.cid,
      playerController,
      widget.isFileSource,
    );
    _bufferingWorker = ever(playerController.isBuffering, (_) => _syncClock());
    _dataStatusWorker = ever(playerController.dataStatus, _onMediaChanged);
    _onMediaChanged(playerController.dataStatus.value);
    playerController
      ..addStatusLister(playerListener)
      ..addPositionListener(videoPositionListen);
  }

  @override
  void didUpdateWidget(PlDanmaku oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.notFullscreen != widget.notFullscreen &&
        !DanmakuOptions.sameFontScale) {
      _controller?.updateOption(
        DanmakuOptions.get(
          notFullscreen: widget.notFullscreen,
          speed: playerController.playbackSpeed,
        ),
      );
    }
  }

  void _onMediaChanged(DataStatus status) {
    if (status != DataStatus.loaded || !_hasLoadedMedia) {
      _timeline.reset();
      _controller?.clear();
    }
    if (_hasLoadedMedia && playerController.enableShowDanmaku.value) {
      if (widget.isFileSource) {
        _plDanmakuController.initFileDmIfNeeded();
      } else {
        _plDanmakuController.queryDanmaku(
          DmUtils.calcSegment(playerController.positionInMilliseconds),
        );
      }
    }
    _syncClock();
  }

  void _syncClock() {
    if (_controller case final controller?) {
      final canAdvance = _canAdvance;
      if (controller.running != canAdvance) {
        if (canAdvance) {
          controller.resume();
        } else {
          controller.pause();
        }
      }
    }
  }

  void playerListener(PlayerStatus status) => _syncClock();

  @pragma('vm:notify-debugger-on-exception')
  void videoPositionListen(Duration position) {
    if (_controller == null ||
        !_canAdvance ||
        !playerController.enableShowDanmaku.value ||
        (!playerController.showDanmaku && !widget.isPipMode)) {
      return;
    }

    final window = _timeline.advance(position.inMilliseconds);
    if (window == null) return;
    if (window.discontinuity) _controller?.clear();

    for (
      int bucket = window.first;
      bucket <= window.last;
      bucket += DanmakuTimeline.bucketSize
    ) {
      final currentDanmakuList = _plDanmakuController.getCurrentDanmaku(bucket);
      if (currentDanmakuList == null) continue;
      final blockColorful = DanmakuOptions.blockColorful;
      final danmakuWeight = DanmakuOptions.danmakuWeight;
      for (DanmakuElem e in currentDanmakuList) {
        if (e.weight < danmakuWeight) continue;
        if (e.mode == 7) {
          try {
            _controller!.addDanmaku(
              SpecialDanmakuContentItem.fromList(
                DmUtils.decimalToColor(e.color),
                e.fontsize.toDouble(),
                jsonDecode(e.content.replaceAll('\n', '\\n')),
                extra: VideoDanmaku(
                  id: e.id.toInt(),
                  mid: e.midHash,
                  like: e.likeCount.toInt(),
                ),
              ),
            );
          } catch (_) {}
        } else {
          _controller!.addDanmaku(
            DanmakuContentItem(
              e.content,
              color: blockColorful
                  ? Colors.white
                  : DmUtils.decimalToColor(e.color),
              type: DmUtils.getPosition(e.mode),
              isColorful:
                  playerController.showVipDanmaku &&
                  e.colorful == DmColorfulType.VipGradualColor,
              count: e.count > 1 ? e.count : null,
              selfSend: e.isSelf,
              extra: VideoDanmaku(
                id: e.id.toInt(),
                mid: e.midHash,
                like: e.likeCount.toInt(),
              ),
            ),
          );
        }
      }
    }
  }

  @override
  void dispose() {
    _bufferingWorker.dispose();
    _dataStatusWorker.dispose();
    playerController
      ..removePositionListener(videoPositionListen)
      ..removeStatusLister(playerListener);
    if (identical(playerController.danmakuController, _controller)) {
      playerController.danmakuController = null;
    }
    _plDanmakuController.dispose();
    _controller = null;
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final option = DanmakuOptions.get(
      notFullscreen: widget.notFullscreen,
      speed: playerController.playbackSpeed,
    );
    return Obx(
      () => AnimatedOpacity(
        opacity: playerController.enableShowDanmaku.value
            ? playerController.danmakuOpacity.value
            : 0,
        duration: const Duration(milliseconds: 100),
        child: DanmakuScreen<DanmakuExtra>(
          createdController: (e) {
            playerController.danmakuController = _controller = e;
            _syncClock();
          },
          option: option,
          size: widget.size,
        ),
      ),
    );
  }
}
