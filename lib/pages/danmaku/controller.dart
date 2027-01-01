import 'dart:collection';
import 'dart:io' show File;

import 'package:PiliPlus/grpc/bilibili/community/service/dm/v1.pb.dart';
import 'package:PiliPlus/grpc/dm.dart';
import 'package:PiliPlus/http/loading_state.dart';
import 'package:PiliPlus/plugin/pl_player/controller.dart';
import 'package:PiliPlus/plugin/pl_player/models/data_source.dart';
import 'package:PiliPlus/utils/accounts.dart';
import 'package:PiliPlus/utils/danmaku_utils.dart';
import 'package:PiliPlus/utils/path_utils.dart';
import 'package:PiliPlus/utils/utils.dart';
import 'package:path/path.dart' as path;

class PlDanmakuController {
  PlDanmakuController(
    this._cid,
    this._plPlayerController,
    this._isFileSource,
  ) : _mergeDanmaku = _plPlayerController.mergeDanmaku;

  final bool _mergeDanmaku;
  final bool _isFileSource;
  late final _isLogin = Accounts.main.isLogin;
  final PlPlayerController _plPlayerController;

  late int _cid;
  late final Set<int> _requestedSeg = HashSet();
  late final Set<int> _prefetchedSeg = HashSet();
  bool _disposed = false;
  late final Map<int, List<DanmakuElem>> _dmSegMap = HashMap();

  void dispose() {
    _disposed = true;
    _dmSegMap.clear();
    _requestedSeg.clear();
    _prefetchedSeg.clear();
  }

  void reset(int cid) {
    _cid = cid;
    _dmSegMap.clear();
    _requestedSeg.clear();
    _prefetchedSeg.clear();
    _fileDmLoaded = false;
  }

  Future<void> queryDanmaku(int segmentIndex) async {
    if (_disposed || _isFileSource || !_requestedSeg.add(segmentIndex)) return;

    // This controller is reused across videos; drop replies for an older one.
    final cid = _cid;
    try {
      final res = await DmGrpc.dmSegMobile(
        cid: cid,
        segmentIndex: segmentIndex + 1,
      );
      if (_disposed || cid != _cid) return;

      if (res case Success(:final response)) {
        if (response.state == 1) {
          _plPlayerController.dmState.add(cid);
        }
        handleDanmaku(response.elems);
      } else {
        _requestedSeg.remove(segmentIndex);
      }
    } catch (e, s) {
      if (_disposed || cid != _cid) return;
      _requestedSeg.remove(segmentIndex);
      Utils.reportError(e, s);
    }
  }

  void handleDanmaku(List<DanmakuElem> elems) {
    if (elems.isEmpty) return;
    final uniques = HashMap<String, DanmakuElem>();

    final filters = _plPlayerController.filters;
    final shouldFilter = filters.count != 0;
    for (final element in elems) {
      if (_isLogin) {
        element.isSelf = element.midHash == _plPlayerController.midHash;
      }

      if (!element.isSelf) {
        if (_mergeDanmaku) {
          final elem = uniques[element.content];
          if (elem == null) {
            uniques[element.content] = element..count = 1;
          } else {
            elem.count++;
            continue;
          }
        }

        if (shouldFilter && filters.remove(element)) {
          continue;
        }
      }

      final int pos = element.progress ~/ 100; //每0.1秒存储一次
      (_dmSegMap[pos] ??= []).add(element);
    }
  }

  List<DanmakuElem>? getCurrentDanmaku(int progress) {
    if (_isFileSource) {
      initFileDmIfNeeded();
    } else {
      final int segmentIndex = DmUtils.calcSegment(progress);
      if (!_requestedSeg.contains(segmentIndex)) {
        queryDanmaku(segmentIndex);
      }
      final nextSegmentStart = (segmentIndex + 1) * DmUtils.segLength;
      if (nextSegmentStart <= _plPlayerController.durationInMilliseconds &&
          nextSegmentStart - progress <= 5000 &&
          _prefetchedSeg.add(segmentIndex + 1)) {
        queryDanmaku(segmentIndex + 1);
      }
    }
    return _dmSegMap[progress ~/ 100];
  }

  bool _fileDmLoaded = false;

  void initFileDmIfNeeded() {
    if (_disposed || _fileDmLoaded) return;
    _fileDmLoaded = true;
    _initFileDm();
  }

  @pragma('vm:notify-debugger-on-exception')
  Future<void> _initFileDm() async {
    final cid = _cid;
    try {
      final file = File(
        path.join(
          (_plPlayerController.dataSource as FileSource).dir,
          PathUtils.danmakuName,
        ),
      );
      if (!file.existsSync()) return;
      final bytes = await file.readAsBytes();
      if (_disposed || cid != _cid || bytes.isEmpty) return;
      final elem = DmSegMobileReply.fromBuffer(bytes).elems;
      handleDanmaku(elem);
    } catch (e, s) {
      Utils.reportError(e, s);
    }
  }
}
