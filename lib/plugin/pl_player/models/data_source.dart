import 'package:PiliPlus/utils/playback/startup_trace.dart';
import 'package:PiliPlus/utils/playback/cdn_probe.dart';
import 'package:PiliPlus/utils/path_utils.dart';
import 'package:path/path.dart' as path;

sealed class DataSource {
  final String videoSource;
  final String? audioSource;

  DataSource({
    required this.videoSource,
    required this.audioSource,
  });
}

class NetworkSource extends DataSource {
  final PlaybackStartupTrace? startupTrace;
  final CdnMediaSample? videoSample;
  final CdnMediaSample? audioSample;
  final Map<String, double> videoOrigins;
  final Map<String, double> audioOrigins;

  NetworkSource({
    required super.videoSource,
    required super.audioSource,
    this.startupTrace,
    this.videoSample,
    this.audioSample,
    this.videoOrigins = const {},
    this.audioOrigins = const {},
  });
}

class FileSource extends DataSource {
  final String dir;
  final bool isMp4;

  FileSource({
    required this.dir,
    required this.isMp4,
    required bool hasDashAudio,
    required String typeTag,
  }) : super(
         videoSource: path.join(
           dir,
           typeTag,
           isMp4 ? PathUtils.videoNameType1 : PathUtils.videoNameType2,
         ),
         audioSource: isMp4 || !hasDashAudio
             ? null
             : path.join(dir, typeTag, PathUtils.audioNameType2),
       );
}
