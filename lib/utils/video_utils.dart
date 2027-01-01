import 'dart:async';

import 'package:PiliPlus/common/constants.dart';
import 'package:PiliPlus/http/browser_ua.dart';
import 'package:PiliPlus/http/constants.dart';
import 'package:PiliPlus/models/common/video/base_quality.dart';
import 'package:PiliPlus/models/common/video/cdn_type.dart';
import 'package:PiliPlus/models/common/video/video_decode_type.dart';
import 'package:PiliPlus/models/video/play/url.dart'
    show AudioItem, VideoItem, FormatItem, PlayUrlModel;
import 'package:PiliPlus/models_new/live/live_room_play_info/codec.dart';
import 'package:PiliPlus/utils/extension/iterable_ext.dart';
import 'package:PiliPlus/utils/storage_pref.dart';
import 'package:PiliPlus/utils/playback/cdn_probe.dart';
import 'package:PiliPlus/utils/playback/cdn_history.dart';
import 'package:PiliPlus/utils/storage.dart';
import 'package:flutter/foundation.dart' show kDebugMode, debugPrint;

(String userAgent, String? referer) playerHeaders(bool grpc) {
  if (grpc) return const (Constants.userAgentApp, null);
  return const (BrowserUa.pc, HttpString.baseUrl);
}

abstract final class VideoUtils {
  static CDNService cdnService = Pref.defaultCDNService;
  static String? liveCdnUrl = Pref.liveCdnUrl;
  static bool disableAudioCDN = Pref.disableAudioCDN;

  static const _proxyTf = 'proxy-tf-all-ws.bilivideo.com';

  static final _mirrorRegex = RegExp(
    r'^https?://(?:upos-\w+-(?!302)\w+|(?:upos|proxy)-tf-[^/]+)\.(?:bilivideo|akamaized)\.(?:com|net)(?::\d{1,5})?/upgcxcode',
  );

  static final _mCdnTfRegex = RegExp(
    r'^https?://(?:(?:(?:\d{1,3}\.){3}\d{1,3}|[^/]+\.mcdn\.bilivideo\.(?:com|cn|net))(?:\:\d{1,5})?/v\d/resource)',
  );

  static bool isAkamaiUrl(String url) =>
      Uri.tryParse(url)?.host == CDNService.akamai.host;

  /// Akamai 节点拒绝开放式 Range 请求（如 bytes=0- 或不带 Range 返回 403），
  /// 需要让 FFmpeg 使用有界分段请求；该选项对同一条目所有轨道生效，
  /// 因此仅在实际使用的轨道全部为 Akamai 地址时启用。
  static bool needsAkamaiBoundedRange(
    String videoSource,
    String? audioSource, {
    bool onlyAudio = false,
  }) {
    final useAudioOnly =
        onlyAudio && audioSource != null && audioSource.isNotEmpty;
    final video = useAudioOnly ? audioSource : videoSource;
    final audio = useAudioOnly ? null : audioSource;
    if (!isAkamaiUrl(video)) return false;
    return audio == null || audio.isEmpty || isAkamaiUrl(audio);
  }

  static String getCdnUrl(
    Iterable<String> urls, {
    CDNService? defaultCDNService,
    bool isAudio = false,
  }) {
    defaultCDNService ??= cdnService;
    // Synchronous callers (downloads, casting, URL inspection) retain a usable
    // fallback. Playback explicitly awaits resolveCdnUrl before opening media.
    if (defaultCDNService == CDNService.auto) {
      defaultCDNService = CDNService.backupUrl;
    }

    if (defaultCDNService == CDNService.baseUrl) {
      return urls.first;
    }

    if (defaultCDNService == CDNService.akamai &&
        !(isAudio && disableAudioCDN)) {
      // Akamai URLs have their own signature (e.g. hdnts). Replacing another
      // CDN's host preserves the wrong signature and results in HTTP 403.
      // Keep the API-provided URL intact, including its encoded query string.
      return urls.firstWhere(
        (url) => Uri.tryParse(url)?.host == CDNService.akamai.host,
        orElse: () => urls.first,
      );
    }

    String? mcdnTf;
    String? mcdnUpgcxcode;

    String last = '';
    for (final url in urls) {
      last = url;
      if (_mirrorRegex.hasMatch(url)) {
        final uri = Uri.parse(url);
        if (uri.queryParameters['os'] == 'mcdn') {
          // upos-sz-mirrorcoso1.bilivideo.com os=mcdn
          mcdnUpgcxcode = url;
        } else {
          if (defaultCDNService == CDNService.backupUrl ||
              (isAudio && disableAudioCDN)) {
            // Keep the signed host, but normalize an explicit port
            // (e.g. :4483) to 443.
            return uri.hasPort ? uri.replace(port: 443).toString() : url;
          }
          return uri
              .replace(host: defaultCDNService.host, port: 443)
              .toString();
        }
      }

      if (_mCdnTfRegex.hasMatch(url)) {
        mcdnTf = url;
        continue;
      }

      // upos-\w*-302.* & bcache & mcdn host but upgcxcode path
      if (url.contains('/upgcxcode/')) {
        mcdnUpgcxcode = url;
        continue;
      }

      // may be deprecated
      if (url.contains('szbdyd.com')) {
        final uri = Uri.parse(url);
        final hostname =
            uri.queryParameters['xy_usource'] ?? defaultCDNService.host;
        return uri
            .replace(scheme: 'https', host: hostname, port: 443)
            .toString();
      }

      if (kDebugMode) {
        debugPrint('unknown cdn type: $url');
      }
    }

    return mcdnUpgcxcode == null
        ? mcdnTf == null
              ? last
              : Uri(
                  scheme: 'https',
                  host: _proxyTf,
                  queryParameters: {'url': mcdnTf},
                ).toString()
        : Uri.parse(mcdnUpgcxcode)
              .replace(
                host: defaultCDNService.host ?? CDNService.ali.host,
                port: 443,
              )
              .toString();
  }

  static const _historyKey = 'playbackCdnHistoryV1';
  static final _startupSamples = <String, CdnMediaSample>{};
  static CdnMediaSample? takeCdnSample(String? url) =>
      _startupSamples.remove(url);
  static CdnHistory? _history;
  static CdnHistory get _cdnHistory => _history ??= CdnHistory(
    data: GStorage.localCache.get(_historyKey),
  );

  static void _saveCdnHistory() {
    // Hive updates its in-memory value immediately; disk I/O stays off the
    // playback startup path. A cache write failure must not stop a video.
    unawaited(
      GStorage.localCache.put(_historyKey, _cdnHistory.toData()).catchError(
        (Object error) {
          if (kDebugMode) debugPrint('CDN history write failed: $error');
        },
      ),
    );
  }

  static void recordCdnMeasurement(CdnMeasurement result) {
    _cdnHistory.record(result, proxy: playbackProxy);
    _saveCdnHistory();
  }

  static Map<String, double> measuredCdnOrigins(
    Iterable<String> urls, {
    bool isAudio = false,
  }) => _cdnHistory.scores(
    _cdnCandidates(urls.toList(), isAudio: isAudio),
    isAudio: isAudio,
    proxy: playbackProxy,
  );

  static Set<String> _cdnCandidates(
    List<String> source, {
    bool isAudio = false,
  }) => {
    ...source,
    for (final service in CDNService.values)
      if (service != CDNService.auto)
        getCdnUrl(source, defaultCDNService: service, isAudio: isAudio),
  };

  static String? get playbackProxy {
    final port = int.tryParse(Pref.systemProxyPort);
    return Pref.enableSystemProxy &&
            Pref.systemProxyHost.isNotEmpty &&
            port != null &&
            port > 0 &&
            port <= 65535
        ? 'PROXY ${Pref.systemProxyHost}:$port'
        : null;
  }

  static Future<String> resolveCdnUrl(
    Iterable<String> urls, {
    bool isAudio = false,
  }) async {
    final source = urls.toList();
    final fallback = getCdnUrl(source, isAudio: isAudio);
    if (cdnService != CDNService.auto || (isAudio && disableAudioCDN)) {
      return fallback;
    }
    // Keep signed API alternatives byte-for-byte. Generated mirrors use the
    // existing replacement rules; Akamai is never fabricated from another host.
    final candidates = _cdnCandidates(source, isAudio: isAudio);
    final proxy = playbackProxy;
    final selector = CachedCdnSelector(
      _cdnHistory,
      CdnProbe(
        headers: {'user-agent': BrowserUa.pc, 'referer': HttpString.baseUrl},
        proxy: proxy,
      ),
    );
    final selected = await selector.select(
      candidates,
      fallback: fallback,
      isAudio: isAudio,
      proxy: proxy,
    );
    if (selector.selectedMeasurement?.sample case final sample?) {
      _startupSamples[selected] = sample;
      while (_startupSamples.length > 8) {
        _startupSamples.remove(_startupSamples.keys.first);
      }
    }
    _saveCdnHistory();
    return selected;
  }

  static String getLiveCdnUrl(CodecItem e, {int index = 0}) {
    final urlInfo = e.urlInfo.getOrFirst(index);
    return (liveCdnUrl ?? urlInfo.host) + e.baseUrl + urlInfo.extra;
  }

  static VideoDecodeFormatType selectCodec(
    Iterable<String> codecs,
    List<VideoDecodeFormatType> preferCodecs,
  ) {
    if (preferCodecs.isNotEmpty) {
      int bestIndex = preferCodecs.length;
      for (final e in codecs) {
        for (int i = 0; i < bestIndex; i++) {
          if (preferCodecs[i].codes.any(e.startsWith)) {
            bestIndex = i;
            if (bestIndex == 0) {
              return preferCodecs[0];
            }
            break;
          }
        }
      }
      if (bestIndex < preferCodecs.length) {
        return preferCodecs[bestIndex];
      }
    }
    return VideoDecodeFormatType.fromString(codecs.first);
  }

  static int? missingPreferredVideoQuality(PlayUrlModel data, int preferred) {
    final accepted = data.acceptQuality;
    final videos = data.dash?.video;
    if (accepted == null ||
        accepted.isEmpty ||
        videos == null ||
        videos.isEmpty) {
      return null;
    }
    final desired = accepted.findTargetMedia((value) => value, preferred);
    return videos.any((video) => video.id == desired) ? null : desired;
  }

  static int _findAvailableVideoQuality(
    List<VideoItem> videoList,
    List<int>? acceptQuality,
    int preferQuality,
  ) {
    final highestVideoQa = videoList.first.id;
    if (preferQuality >= highestVideoQa) {
      return highestVideoQa;
    }

    if (acceptQuality != null && acceptQuality.isNotEmpty) {
      return acceptQuality.findTargetMedia((e) => e, preferQuality);
    }

    return videoList.findTargetMedia((e) => e.id, preferQuality).quality.code;
  }

  static (
    int targetQuality,
    FormatItem targetFormat,
    VideoDecodeFormatType targetDecode,
    VideoItem targetVideo,
  )
  findTargetVideo(
    List<VideoItem> videoList,
    int preferQuality,
    List<int>? acceptQuality,
    List<FormatItem> supportFormats,
    List<VideoDecodeFormatType> preferCodecs,
  ) {
    assert(videoList.isNotEmpty);

    final targetQuality = _findAvailableVideoQuality(
      videoList,
      acceptQuality,
      preferQuality,
    );

    final targetFormat = supportFormats.firstWhere(
      (e) => e.quality == targetQuality,
      orElse: () => supportFormats.first,
    );

    final targetDecode = VideoUtils.selectCodec(
      targetFormat.codecs!,
      preferCodecs,
    );

    final targetQaVideoList = videoList
        .where((e) => e.id == targetQuality)
        .toList();

    final targetVideo = targetQaVideoList.firstWhere(
      (e) => targetDecode.codes.any(e.codecs!.startsWith),
      orElse: () => targetQaVideoList.first,
    );

    return (targetVideo.id, targetFormat, targetDecode, targetVideo);
  }

  static AudioItem findTargetAudio(
    List<AudioItem> audioList,
    int preferQuality,
  ) {
    assert(audioList.isNotEmpty);

    final preferredRank = AudioQuality.fromCode(preferQuality).rank;
    return audioList.findTargetMedia(
      (audio) => AudioQuality.fromCode(audio.id).rank,
      preferredRank,
    );
  }
}
