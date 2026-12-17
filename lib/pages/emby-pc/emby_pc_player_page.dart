import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:window_manager/window_manager.dart';

import '../../widgets/windows_title_bar.dart';
import 'emby_pc_models.dart';
import 'emby_pc_service.dart';

// Android 播放器只调整当前应用窗口亮度，退出播放器后恢复跟随系统亮度。
class _AndroidWindowBrightness {
  static const MethodChannel _channel = MethodChannel(
    'helloworld_flutter/player_brightness',
  );

  static Future<double> getBrightness() async {
    try {
      final brightness = await _channel.invokeMethod<double>('getBrightness');
      return (brightness ?? 0.5).clamp(0.01, 1.0).toDouble();
    } on PlatformException catch (error) {
      debugPrint('读取 Android 窗口亮度失败：$error');
      return 0.5;
    } on MissingPluginException catch (error) {
      debugPrint('Android 窗口亮度通道不可用：$error');
      return 0.5;
    }
  }

  static Future<void> setBrightness(double brightness) async {
    try {
      await _channel.invokeMethod<void>('setBrightness', {
        'brightness': brightness.clamp(0.01, 1.0).toDouble(),
      });
    } on PlatformException catch (error) {
      debugPrint('设置 Android 窗口亮度失败：$error');
    } on MissingPluginException catch (error) {
      debugPrint('Android 窗口亮度通道不可用：$error');
    }
  }

  static Future<void> resetBrightness() async {
    try {
      await _channel.invokeMethod<void>('resetBrightness');
    } on PlatformException catch (error) {
      debugPrint('恢复 Android 系统亮度失败：$error');
    } on MissingPluginException catch (error) {
      debugPrint('Android 窗口亮度通道不可用：$error');
    }
  }
}

// Android 播放器以系统媒体音量为唯一音量来源，避免系统与播放器重复衰减。
class _AndroidSystemVolume {
  static const MethodChannel _channel = MethodChannel(
    'helloworld_flutter/player_volume',
  );
  static ValueChanged<double>? _onVolumeChanged;

  static Future<double> startObserving(
    ValueChanged<double> onVolumeChanged,
  ) async {
    _onVolumeChanged = onVolumeChanged;
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'onVolumeChanged' && call.arguments is num) {
        _onVolumeChanged?.call((call.arguments as num).toDouble());
      }
    });
    try {
      final volume = await _channel.invokeMethod<double>('startObserving');
      return (volume ?? 0).clamp(0.0, 100.0).toDouble();
    } on PlatformException catch (error) {
      debugPrint('监听 Android 媒体音量失败：$error');
      return 0;
    } on MissingPluginException catch (error) {
      debugPrint('Android 媒体音量通道不可用：$error');
      return 0;
    }
  }

  static Future<double?> setVolume(double volume) async {
    try {
      return await _channel.invokeMethod<double>('setVolume', {
        'volume': volume.clamp(0.0, 100.0).toDouble(),
      });
    } on PlatformException catch (error) {
      debugPrint('设置 Android 媒体音量失败：$error');
      return null;
    } on MissingPluginException catch (error) {
      debugPrint('Android 媒体音量通道不可用：$error');
      return null;
    }
  }

  static Future<void> stopObserving() async {
    _onVolumeChanged = null;
    _channel.setMethodCallHandler(null);
    try {
      await _channel.invokeMethod<void>('stopObserving');
    } on PlatformException catch (error) {
      debugPrint('停止监听 Android 媒体音量失败：$error');
    } on MissingPluginException catch (error) {
      debugPrint('Android 媒体音量通道不可用：$error');
    }
  }
}

class EmbyPcPlayerPage extends StatefulWidget {
  final EmbyPcItem item;
  final int startPositionTicks;
  final String? mediaSourceId;

  const EmbyPcPlayerPage({
    super.key,
    required this.item,
    this.startPositionTicks = 0,
    this.mediaSourceId,
  });

  @override
  State<EmbyPcPlayerPage> createState() => _EmbyPcPlayerPageState();
}

class _EmbyPcPlayerPageState extends State<EmbyPcPlayerPage>
    with WindowListener {
  static const double _defaultVolume = 5.0;
  // 关闭窗口时网络异常不能无限期阻塞返回上一页。
  static const Duration _windowCloseReportTimeout = Duration(seconds: 3);
  // 音量在进程内共享，并从本地偏好恢复，应用重启后保持上次设置。
  static double _sessionVolume = _defaultVolume;
  static double _sessionVolumeBeforeMute = _defaultVolume;
  // 播放偏好键：音量 + 倍速（S5.7）。
  static const _volumePrefsKey = 'emby_pc_player_volume';
  static const _ratePrefsKey = 'emby_pc_player_rate';
  static bool _preferencesLoaded = false;
  // 倍速由播放器页面统一持有，全屏控制层只是订阅者。
  double _playbackRate = 1.0;

  late final Player _player;
  late final VideoController _videoController;
  late final String _playSessionId;
  late final String _mediaSourceId;
  final List<StreamSubscription<dynamic>> _playerSubscriptions = [];
  bool _loading = true;
  bool _buffering = false;
  bool _muted = _sessionVolume <= 0;
  double _volume = _sessionVolume;
  double _volumeBeforeMute = _sessionVolumeBeforeMute;
  // 网速变化频繁，单独用 notifier 承载，避免只有加载层的文字刷新却重建整个页面。
  final ValueNotifier<double?> _networkSpeed = ValueNotifier<double?>(null);
  String _error = '';
  bool _playerReady = false;
  bool _isPlaying = false;
  Duration _position = Duration.zero;
  Duration _duration = Duration.zero;
  double _aspectRatio = 16 / 9;
  // 默认完整显示视频；用户可在控制栏切换铺满或拉伸模式。
  BoxFit _videoFit = BoxFit.contain;
  // 全屏由页面自己维护：不再走 media_kit 全屏路由，只切窗口状态与画面布局参数。
  bool _playerFullscreen = false;
  Timer? _progressTimer;
  Future<void> _playbackReportQueue = Future<void>.value();
  bool _closing = false;
  bool _windowClosing = false;
  bool _allowPop = false;
  // 标题栏在播放中跟随鼠标活动隐藏，避免顶部黑条长期占用画面。
  bool _chromeVisible = true;
  Timer? _chromeTimer;
  // 页面级鼠标移动脉冲：顶栏拖动层等上层区域会挡住控制层自身的 hover，
  // 用稳定自增的计数广播「鼠标动了」，让控制条在任何位置都能被唤出。
  final ValueNotifier<int> _hoverPulse = ValueNotifier<int>(0);
  bool _stopReportQueued = false;
  bool _playerDisposed = false;
  // 外挂字幕来自服务端 PlaybackInfo 的 MediaStreams，由 media_kit 按 URL 按需加载。
  List<EmbyPcMediaStream> _externalSubtitles = const [];
  late final _ThumbnailPreviewController _thumbnailPreviewController;
  // 保持播放器音量控件状态引用稳定，让键盘调节也能唤起同一个音量浮层。
  final GlobalKey<_VolumeControlState> _volumeControlKey =
      GlobalKey<_VolumeControlState>();

  @override
  void initState() {
    super.initState();
    // 每次进入播放器创建独立会话，三类上报都复用该标识。
    _playSessionId =
        '${DateTime.now().microsecondsSinceEpoch}-${widget.item.id}';
    // 详情页选择版本时复用指定源；工作台精简条目则回退到默认媒体条目 ID。
    _mediaSourceId =
        widget.mediaSourceId ??
        widget.item.mediaSources
            .map((source) => source.id)
            .firstWhere((id) => id.isNotEmpty, orElse: () => widget.item.id);
    // Use Emby's known dimensions while the native decoder is still loading.
    if (widget.item.width != null &&
        widget.item.height != null &&
        widget.item.height! > 0) {
      _aspectRatio = widget.item.width! / widget.item.height!;
    }
    _player = Player();
    _videoController = VideoController(_player);
    if (_usesWindowCloseGuard) {
      // Windows 关闭窗口时先保留进程，等待本次播放会话完成停止上报。
      windowManager.addListener(this);
      unawaited(_setWindowCloseGuard(true));
    }
    // 缩略图数据与控制层状态分离，后续可在这里接入其他 Emby 预览来源。
    _thumbnailPreviewController = _ThumbnailPreviewController();
    _listenToPlayerState();
    if (_usesAndroidSystemVolume) {
      unawaited(_initializeAndroidSystemVolume());
    }
    // 先恢复音量/倍速偏好再起播，避免开头几秒用默认值播放。
    unawaited(_bootstrapPlayer());
  }

  Future<void> _bootstrapPlayer() async {
    await _restorePlaybackPreferences();
    if (!mounted || _windowClosing) return;
    await _initializePlayer();
  }

  // 偏好只在进程内读取一次；读失败时保持默认音量与 1.0 倍速。
  Future<void> _restorePlaybackPreferences() async {
    if (_preferencesLoaded) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      final volume = prefs.getDouble(_volumePrefsKey);
      if (volume != null) {
        final safeVolume = volume.clamp(0.0, 100.0).toDouble();
        _sessionVolume = safeVolume;
        _sessionVolumeBeforeMute = safeVolume > 0 ? safeVolume : _defaultVolume;
        _volume = safeVolume;
        _muted = safeVolume <= 0;
      }
      _playbackRate = prefs.getDouble(_ratePrefsKey) ?? 1.0;
    } catch (error) {
      debugPrint('读取播放偏好失败：$error');
    } finally {
      _preferencesLoaded = true;
    }
  }

  Future<void> _savePlayerPreference(String key, double value) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setDouble(key, value);
    } catch (error) {
      // 写偏好失败不影响播放，只是下次启动回到默认值。
      debugPrint('保存播放偏好失败：$error');
    }
  }

  Future<void> _setPlaybackRate(double rate) async {
    if ((_playbackRate - rate).abs() < 0.001) return;
    setState(() => _playbackRate = rate);
    await _player.setRate(rate);
    await _savePlayerPreference(_ratePrefsKey, rate);
  }

  bool get _usesAndroidSystemVolume =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  bool get _usesWindowCloseGuard =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.windows;

  // mpv 的 volume 属性内部按 gain=(v/100)^3 衰减，桌面端直接把 UI 百分比写进去，
  // 会让 0-70 这一段几乎无声。这里先开三次方，使滑条位置与听感近似线性。
  static double _playerVolumeFor(double percent) =>
      100 * math.pow((percent / 100).clamp(0.0, 1.0), 1 / 3).toDouble();

  // 播放器回读 volume 时反向换算，页面内部始终保存 0-100 的用户百分比语义。
  static double _uiPercentFor(double playerVolume) =>
      100 * math.pow((playerVolume / 100).clamp(0.0, 1.0), 3).toDouble();

  Future<void> _setWindowCloseGuard(bool enabled) async {
    try {
      await windowManager.setPreventClose(enabled);
    } catch (error, stackTrace) {
      // 窗口插件异常不能阻断播放器，但需要保留日志说明关闭保护未生效。
      debugPrint('Windows 播放器关闭保护设置失败：$error');
      debugPrintStack(stackTrace: stackTrace);
    }
  }

  @override
  void onWindowClose() {
    unawaited(_closeWindowAfterPlaybackReport());
  }

  // Keep the Flutter controls synchronized with media_kit's event streams.
  void _listenToPlayerState() {
    _playerSubscriptions.add(
      _player.stream.playing.listen((playing) {
        if (!mounted || _windowClosing) return;
        setState(() => _isPlaying = playing);
        // 播放开始后隐藏标题栏，暂停时立即恢复。
        _syncChromeVisibility();
      }),
    );
    _playerSubscriptions.add(
      _player.stream.position.listen((position) {
        if (mounted && !_windowClosing) setState(() => _position = position);
      }),
    );
    _playerSubscriptions.add(
      _player.stream.duration.listen((duration) {
        if (mounted && !_windowClosing) setState(() => _duration = duration);
      }),
    );
    _playerSubscriptions.add(
      _player.stream.buffering.listen((buffering) {
        if (mounted && !_windowClosing) setState(() => _buffering = buffering);
      }),
    );
    // 桌面端音量由播放器事件回写；Android 改由系统媒体音量事件统一同步。
    _playerSubscriptions.add(
      _player.stream.volume.listen((volume) {
        if (!mounted || _windowClosing || _usesAndroidSystemVolume) return;
        // mpv 回读的是原始 volume，先反算回 UI 百分比再同步滑条。
        final safeVolume = _uiPercentFor(volume);
        setState(() {
          // 往返换算有极小浮点误差，差异不足半个单位时保留用户当前值避免抖动。
          final displayed = (_volume - safeVolume).abs() < 0.5
              ? _volume
              : safeVolume;
          _volume = displayed;
          _muted = displayed <= 0;
          if (displayed > 0) _volumeBeforeMute = displayed;
        });
      }),
    );
    _playerSubscriptions.add(
      _player.stream.videoParams.listen((params) {
        final aspect =
            params.aspect ??
            (params.dw != null && params.dh != null && params.dh! > 0
                ? params.dw! / params.dh!
                : null);
        if (mounted && !_windowClosing && aspect != null && aspect > 0) {
          setState(() => _aspectRatio = aspect);
        }
      }),
    );
    _playerSubscriptions.add(
      _player.stream.error.listen((message) {
        if (message.isEmpty || !mounted || _windowClosing) return;
        setState(() {
          _loading = false;
          _playerReady = false;
          _error = '视频加载失败: $message';
        });
      }),
    );
    // 播完立即结算：上报结束位置后服务端会把条目置为已看，列表返回时角标随之变化。
    _playerSubscriptions.add(
      _player.stream.completed.listen((completed) {
        if (!completed || !mounted || _windowClosing) return;
        unawaited(_handlePlaybackCompleted());
      }),
    );
  }

  Future<void> _observeNetworkSpeed() async {
    if (kIsWeb) return;

    try {
      // mpv 的原始输入速率单位为字节/秒，可直接反映当前视频流下载速度。
      await (_player.platform as dynamic).observeProperty(
        'demuxer-cache-state',
        (String value) async {
          if (!mounted || _windowClosing || value.isEmpty) return;
          try {
            final cacheState = jsonDecode(value);
            if (cacheState is! Map<String, dynamic>) return;
            final rawInputRate = cacheState['raw-input-rate'];
            if (rawInputRate is! num) return;

            if (_windowClosing || !mounted) return;
            final speed = math.max(0.0, rawInputRate.toDouble());
            if (_networkSpeed.value == speed) return;
            // 直接更新 notifier：加载/缓冲提示是唯一订阅者，不触发整页重建。
            _networkSpeed.value = speed;
          } catch (_) {
            // 缓存属性短暂不可解析时保留上一次速率，不影响视频播放。
          }
        },
      );
    } catch (_) {
      // 非 mpv 平台不提供该属性时仅隐藏具体速率，保留加载状态提示。
    }
  }

  // 章节和继续播放都换算为 Emby ticks 后从指定位置起播。
  Future<void> _initializePlayer() async {
    try {
      final start = Duration(microseconds: widget.startPositionTicks ~/ 10);
      final hasKnownDuration = widget.item.duration > Duration.zero;
      final startPosition =
          start > Duration.zero &&
              (!hasKnownDuration || start < widget.item.duration)
          ? start
          : null;
      // 详情页条目已带 MediaStreams 时直接用；列表/工作台精简条目再补一次 PlaybackInfo。
      final externalSubtitlesFuture = _loadExternalSubtitles();
      final media = Media(
        EmbyPcService.instance.streamUrl(
          widget.item.id,
          mediaSourceId: widget.mediaSourceId,
        ),
        start: startPosition,
      );
      // Android 只使用系统媒体音量，播放器内部保持满音量以避免重复衰减；
      // 桌面端按 mpv 音量曲线换算后再写入。
      await _player.setVolume(
        _usesAndroidSystemVolume ? 100.0 : _playerVolumeFor(_sessionVolume),
      );
      await _observeNetworkSpeed();
      await _player.open(media);
      if (!mounted || _windowClosing) {
        await _disposePlayer();
        return;
      }
      if (_error.isNotEmpty) return;
      // 倍速必须在 open 之后设置，否则会被新媒体的默认值覆盖。
      if ((_playbackRate - 1.0).abs() > 0.001) {
        await _player.setRate(_playbackRate);
      }
      _progressTimer = Timer.periodic(
        const Duration(seconds: 10),
        (_) => _reportPlayback(EmbyPcPlaybackEvent.progress),
      );
      unawaited(_reportPlayback(EmbyPcPlaybackEvent.started));
      final externalSubtitles = await externalSubtitlesFuture;
      if (!mounted || _windowClosing) return;
      setState(() {
        _loading = false;
        _playerReady = true;
        _externalSubtitles = externalSubtitles;
        _isPlaying = _player.state.playing;
        _position = _player.state.position;
        _duration = _player.state.duration;
      });
      // 预览图独立异步加载，避免 BIF 不可用时阻塞视频起播。
      unawaited(_loadBifPreview());
    } catch (error) {
      if (mounted) {
        setState(() {
          _loading = false;
          _error = '视频加载失败：$error';
        });
      }
    }
  }

  Future<List<EmbyPcMediaStream>> _loadExternalSubtitles() async {
    EmbyPcMediaSource? source;
    for (final candidate in widget.item.mediaSources) {
      if (candidate.id == _mediaSourceId) {
        source = candidate;
        break;
      }
    }
    if (source == null || source.streams.isEmpty) {
      try {
        source = await EmbyPcService.instance.getMediaSourceInfo(
          itemId: widget.item.id,
          mediaSourceId: _mediaSourceId,
        );
      } catch (error) {
        debugPrint('读取外挂字幕信息失败：$error');
        return const [];
      }
    }
    final streams = source?.streams ?? const <EmbyPcMediaStream>[];
    return streams
        .where((stream) => stream.type == 'Subtitle' && stream.isExternal)
        .toList(growable: false);
  }

  Future<void> _loadBifPreview() async {
    final bytes = await EmbyPcService.instance.getBifPreview(widget.item.id);
    if (!mounted || bytes == null) return;

    try {
      final previewData = _BifPreviewData.parse(bytes);
      if (mounted) {
        setState(() => _thumbnailPreviewController.updateData(previewData));
      }
    } catch (_) {
      // BIF 缺失或格式异常只关闭进度预览，不影响当前视频播放。
    }
  }

  // 串行发送播放事件，确保最终进度一定排在停止事件之前到达服务端。
  Future<void> _reportPlayback(
    EmbyPcPlaybackEvent event, {
    String progressEventName = 'TimeUpdate',
    // seek 后播放器状态里的位置可能尚未同步，允许直接使用目标位置上报。
    Duration? positionOverride,
  }) {
    final ticks =
        (positionOverride ?? _player.state.position).inMicroseconds * 10;
    final paused = !_player.state.playing;
    final muted = _muted;
    final volumeLevel = _volume.round().clamp(0, 100).toInt();
    final report = _playbackReportQueue.then(
      (_) => EmbyPcService.instance.reportPlayback(
        itemId: widget.item.id,
        mediaSourceId: _mediaSourceId,
        playSessionId: _playSessionId,
        event: event,
        positionTicks: ticks,
        paused: paused,
        muted: muted,
        volumeLevel: volumeLevel,
        canSeek: _duration > Duration.zero || widget.item.runTimeTicks > 0,
        progressEventName: progressEventName,
        playbackRate: _playbackRate,
      ),
    );
    // 上报失败不打断本地播放，但必须保留状态码或网络异常供诊断。
    _playbackReportQueue = report.then<void>(
      (_) {},
      onError: (Object error, StackTrace stackTrace) {
        debugPrint('Emby 播放状态上报失败：$error');
        debugPrintStack(stackTrace: stackTrace);
      },
    );
    return _playbackReportQueue;
  }

  Future<void> _togglePlay() async {
    if (!_playerReady) return;
    _isPlaying ? await _player.pause() : await _player.play();
    unawaited(
      _reportPlayback(
        EmbyPcPlaybackEvent.progress,
        progressEventName: _player.state.playing ? 'Unpause' : 'Pause',
      ),
    );
  }

  // 跳转后立即补一次进度上报，跨设备续播不必再等 10 秒定时器。
  Future<void> _seekTo(Duration target) async {
    await _player.seek(target);
    if (!mounted || _windowClosing) return;
    unawaited(
      _reportPlayback(EmbyPcPlaybackEvent.progress, positionOverride: target),
    );
  }

  // 播放到结尾：先补最终进度再发停止，服务端据此把条目标记为已看。
  Future<void> _handlePlaybackCompleted() async {
    if (_stopReportQueued) return;
    _stopReportQueued = true;
    _progressTimer?.cancel();
    if (mounted && !_windowClosing) setState(() => _isPlaying = false);
    await _reportPlayback(EmbyPcPlaybackEvent.progress);
    await _reportPlayback(EmbyPcPlaybackEvent.stopped);
  }

  // 播放中 2 秒无鼠标活动就隐藏标题栏；暂停或关闭中始终可见。
  void _syncChromeVisibility() {
    _chromeTimer?.cancel();
    if (!_isPlaying || _closing || _windowClosing) {
      if (!_chromeVisible && mounted) setState(() => _chromeVisible = true);
      return;
    }
    _chromeTimer = Timer(const Duration(seconds: 2), () {
      if (mounted && _isPlaying && !_closing && !_windowClosing) {
        setState(() => _chromeVisible = false);
      }
    });
  }

  // 鼠标在窗口内移动时唤回标题栏并重新计时；全屏不显示标题栏。
  void _revealChrome() {
    if (_playerFullscreen || !_isPlaying || _closing) return;
    if (!_chromeVisible) setState(() => _chromeVisible = true);
    _syncChromeVisibility();
  }

  Future<void> _initializeAndroidSystemVolume() async {
    final volume = await _AndroidSystemVolume.startObserving(
      _synchronizeAndroidSystemVolume,
    );
    if (!mounted) return;
    _synchronizeAndroidSystemVolume(volume);
  }

  void _synchronizeAndroidSystemVolume(double volume) {
    if (!mounted) return;
    final safeVolume = volume.clamp(0.0, 100.0).toDouble();
    setState(() {
      _volume = safeVolume;
      _muted = safeVolume <= 0;
      if (safeVolume > 0) _volumeBeforeMute = safeVolume;
    });
  }

  // 正常返回前等待最后进度和停止事件完成，短时间播放也不再依赖 dispose 异步兜底。
  Future<void> _closePlayer() async {
    if (_closing) return;
    // 退出上报期间唤回标题栏，让返回按钮旁的进度指示可见。
    _chromeTimer?.cancel();
    setState(() {
      _closing = true;
      _chromeVisible = true;
    });
    // 全屏中返回其他页面时先复原窗口，避免标题栏在非播放页继续隐藏。
    await _resetWindowFullscreen();
    await _finishPlaybackReports();
    if (!mounted) return;
    setState(() => _allowPop = true);
    Navigator.of(context).pop(true);
  }

  // 播放器页收到窗口关闭时优先返回上一页，避免销毁整个窗口触发原生纹理同步等待。
  Future<void> _closeWindowAfterPlaybackReport() async {
    if (_windowClosing) return;
    _windowClosing = true;
    if (mounted && !_closing) _closing = true;

    final navigator = mounted ? Navigator.of(context) : null;
    if (navigator != null && navigator.canPop()) {
      // 先排入停止和最终进度上报，路由立即返回，网络或原生资源释放不阻塞界面。
      final reports = _finishPlaybackReports().timeout(
        _windowCloseReportTimeout,
      );
      unawaited(
        reports.catchError((error, stackTrace) {
          debugPrint('Emby 播放停止上报异常，继续返回上一页：$error');
          debugPrintStack(stackTrace: stackTrace);
        }),
      );
      _allowPop = true;
      unawaited(_setWindowCloseGuard(false));
      navigator.pop(true);
      return;
    }
    // 播放器页通常总有上一页；异常情况下只解除保护，避免保留无效的关闭拦截。
    debugPrint('播放器关闭时没有可返回的页面');
    unawaited(_setWindowCloseGuard(false));
  }

  Future<void> _finishPlaybackReports() async {
    _progressTimer?.cancel();
    if (!_playerReady || _stopReportQueued) {
      await _playbackReportQueue;
      return;
    }
    _stopReportQueued = true;
    await _reportPlayback(EmbyPcPlaybackEvent.progress);
    await _reportPlayback(EmbyPcPlaybackEvent.stopped);
  }

  // 页面退出和窗口销毁可能同时触发，播放器释放必须只执行一次。
  Future<void> _disposePlayer() async {
    if (_playerDisposed) return;
    _playerDisposed = true;
    await _player.dispose();
  }

  Future<void> _toggleMute() async {
    if (!_playerReady) return;
    // 取消静音时恢复用户最近一次设置的音量，不强制跳回满音量。
    final targetVolume = _muted ? _volumeBeforeMute : 0.0;
    setState(() {
      if (!_muted && _volume > 0) _volumeBeforeMute = _volume;
      _volume = targetVolume;
      _muted = targetVolume <= 0;
    });
    // 静音状态和最近一次非零音量都在后续视频中继续复用。
    _sessionVolume = targetVolume;
    _sessionVolumeBeforeMute = _volumeBeforeMute;
    if (_usesAndroidSystemVolume) {
      final actualVolume = await _AndroidSystemVolume.setVolume(targetVolume);
      if (actualVolume != null && mounted) {
        _synchronizeAndroidSystemVolume(actualVolume);
      }
    } else {
      await _player.setVolume(_playerVolumeFor(targetVolume));
    }
  }

  Future<void> _setVolume(double volume) async {
    if (!_playerReady) return;
    final safeVolume = volume.clamp(0.0, 100.0).toDouble();
    // 拖动到零时同步显示静音，重新增大音量时恢复对应音量图标。
    setState(() {
      _volume = safeVolume;
      _muted = safeVolume <= 0;
      if (safeVolume > 0) _volumeBeforeMute = safeVolume;
    });
    // 仅记录用户主动设置的音量，不把播放器初始化期间的临时状态写入会话值。
    _sessionVolume = safeVolume;
    if (safeVolume > 0) _sessionVolumeBeforeMute = safeVolume;
    if (_usesAndroidSystemVolume) {
      final actualVolume = await _AndroidSystemVolume.setVolume(safeVolume);
      if (actualVolume != null && mounted) {
        _synchronizeAndroidSystemVolume(actualVolume);
      }
    } else {
      // 桌面端写入前换算到 mpv 音量曲线，页面与会话值仍保存 UI 百分比。
      await _player.setVolume(_playerVolumeFor(safeVolume));
    }
  }

  void _setVideoFit(BoxFit fit) {
    if (_videoFit == fit) return;
    // 画面模式保存在当前播放器页面中，全屏切换不会重建播放器，改动直接生效。
    setState(() => _videoFit = fit);
  }

  // Windows 全屏交给 window_manager 独占窗口样式：它进入全屏会同步外层的
  // WindowsTitleBar 隐藏自绘标题栏，窗口也能真正铺满显示器；
  // media_kit 自带的原生全屏直接改窗口样式，会与 window_manager 抢同一个窗口。
  // 其他平台仍用 media_kit 的系统全屏（Android 的沉浸式由它统一处理）。
  bool get _usesWindowManagerFullscreen =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.windows;

  // 全屏只切换窗口尺寸和页面布局，不再走 media_kit 的全屏路由：
  // 路由会重建一份 Video（重新初始化视频纹理），正是进出全屏时黑屏闪烁的来源。
  Future<void> _setFullscreen(bool value) async {
    if (_playerFullscreen == value) return;
    // 先落下页面与标题栏状态，再改窗口尺寸：下一帧同时拿到新布局和新视口，
    // 标题栏折叠与窗口 resize 合并为一次布局，画面不跳。
    setState(() {
      _playerFullscreen = value;
      // 退出全屏时亮出标题栏，避免刚回到窗口就找不到返回按钮。
      if (!value) _chromeVisible = true;
    });
    if (!_usesWindowManagerFullscreen) {
      if (value) {
        await defaultEnterNativeFullscreen();
      } else {
        await defaultExitNativeFullscreen();
      }
      return;
    }
    WindowsTitleBar.setFullscreen(value);
    try {
      await windowManager.setFullScreen(value);
    } catch (error, stackTrace) {
      debugPrint('切换窗口全屏失败：$error');
      debugPrintStack(stackTrace: stackTrace);
      // 窗口没切成功时回滚界面状态，避免画面与控制层判断不一致。
      if (mounted) setState(() => _playerFullscreen = !value);
      WindowsTitleBar.setFullscreen(!value);
    }
  }

  Future<void> _toggleFullscreen() async {
    // Tooltip 使用 OverlayPortal，窗口尺寸变化前先收起，避免浮层错位。
    Tooltip.dismissAllToolTips();
    await _setFullscreen(!_playerFullscreen);
  }

  // 全屏状态下直接退出播放器不会自动复原窗口，返回前必须收尾。
  Future<void> _resetWindowFullscreen() async {
    if (!_usesWindowManagerFullscreen) return;
    try {
      if (!await windowManager.isFullScreen()) return;
      WindowsTitleBar.setFullscreen(false);
      await windowManager.setFullScreen(false);
    } catch (error, stackTrace) {
      debugPrint('恢复窗口全屏状态失败：$error');
      debugPrintStack(stackTrace: stackTrace);
    }
  }

  @override
  void dispose() {
    _progressTimer?.cancel();
    _chromeTimer?.cancel();
    _hoverPulse.dispose();
    _networkSpeed.dispose();
    // 音量用会话值落盘：滑条拖动过程中不写磁盘，退出时保存一次。
    unawaited(_savePlayerPreference(_volumePrefsKey, _sessionVolume));
    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
      // 播放器离开后不保留窗口级亮度覆盖，重新跟随 Android 系统设置。
      unawaited(_AndroidWindowBrightness.resetBrightness());
      // 音量是用户主动设置的系统状态，仅停止监听，不在退出时回滚。
      unawaited(_AndroidSystemVolume.stopObserving());
    }
    // 非正常移除页面时仍排入停止事件；正常返回路径已在 _closePlayer 中等待完成。
    if (_playerReady && !_stopReportQueued) {
      _stopReportQueued = true;
      unawaited(_reportPlayback(EmbyPcPlaybackEvent.stopped));
    }
    // 异常移除页面（如全屏中直接关闭窗口）同样不能把窗口留在全屏状态。
    unawaited(_resetWindowFullscreen());
    if (_usesWindowCloseGuard) {
      windowManager.removeListener(this);
      unawaited(_setWindowCloseGuard(false));
    }
    for (final subscription in _playerSubscriptions) {
      unawaited(subscription.cancel());
    }
    unawaited(_disposePlayer());
    _thumbnailPreviewController.clear();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return PopScope<bool>(
      canPop: _allowPop,
      // 系统返回、键盘返回和标题栏返回都先经过同一个可等待退出流程。
      onPopInvokedWithResult: (didPop, result) {
        if (didPop) return;
        // 全屏时返回键先退出全屏，与 Esc 行为保持一致。
        if (_playerFullscreen) {
          unawaited(_setFullscreen(false));
          return;
        }
        unawaited(_closePlayer());
      },
      child: MouseRegion(
        // 鼠标在窗口内移动即唤回标题栏，静止 2 秒后自动隐藏。
        onHover: (_) {
          _revealChrome();
          _hoverPulse.value++;
        },
        child: Scaffold(
          backgroundColor: Colors.black,
          // 顶栏浮在画面之上：隐藏时视频不会因为少了一行而重新布局。
          body: Stack(
            fit: StackFit.expand,
            children: [
              _loading
                  ? Center(
                      child: _PlayerLoadingIndicator(
                        statusText: '正在加载',
                        networkSpeed: _networkSpeed,
                      ),
                    )
                  : _error.isNotEmpty
                  ? Center(
                      child: _PlayerMessage(
                        icon: Icons.error_outline,
                        text: _error,
                      ),
                    )
                  : !_playerReady
                  ? const Center(
                      child: _PlayerMessage(
                        icon: Icons.videocam_off_outlined,
                        text: '播放器不可用',
                      ),
                    )
                  : SizedBox.expand(
                      // 播放器视口铺满页面，画面按用户选择的模式布局，控制层始终吸附视口底部。
                      child: Video(
                        controller: _videoController,
                        aspectRatio: _aspectRatio,
                        fit: _videoFit,
                        // 存在剩余黑边时仅将画面轻微上移，控制栏仍固定在播放器底部；
                        // 全屏时控制栏会自动隐藏，画面必须居中，否则底部黑边明显偏大。
                        alignment: _playerFullscreen
                            ? Alignment.center
                            : const Alignment(0, -0.22),
                        // Flutter 字幕上移到控制区上方，避免与进度条和操作按钮重叠；
                        // 全屏没有顶部标题栏，控制栏也更贴近画面，字幕可以下移一些。
                        subtitleViewConfiguration: SubtitleViewConfiguration(
                          padding: EdgeInsets.fromLTRB(
                            24,
                            0,
                            24,
                            _playerFullscreen ? 80 : 104,
                          ),
                        ),
                        // Render the custom controls inside Video as its only
                        // control layer instead of stacking a second outer bar.
                        // 控制层自身占满播放器，再在内部固定到底部，避免 Align 的松约束
                        // 让进度条、预览框在不同窗口比例下出现错位。
                        controls: (_) => _PlayerControls(
                          player: _player,
                          itemId: widget.item.id,
                          mediaSourceId: _mediaSourceId,
                          externalSubtitles: _externalSubtitles,
                          position: _position,
                          duration: _duration,
                          isPlaying: _isPlaying,
                          buffering: _buffering,
                          networkSpeed: _networkSpeed,
                          hoverPulse: _hoverPulse,
                          thumbnailPreviewController:
                              _thumbnailPreviewController,
                          muted: _muted,
                          volume: _volume,
                          videoFit: _videoFit,
                          speed: _playbackRate,
                          isFullscreen: _playerFullscreen,
                          volumeControlKey: _volumeControlKey,
                          onToggleFullscreen: () =>
                              unawaited(_toggleFullscreen()),
                          onTogglePlay: _togglePlay,
                          onToggleMute: _toggleMute,
                          onVideoFitChanged: _setVideoFit,
                          onVolumeChanged: (value) =>
                              unawaited(_setVolume(value)),
                          onSpeedChanged: (rate) =>
                              unawaited(_setPlaybackRate(rate)),
                          // 控制层所有 seek 都经过页面，跳转后立即补一次上报。
                          onSeek: (value) => unawaited(_seekTo(value)),
                        ),
                      ),
                    ),
              if (!_playerFullscreen)
                Positioned(
                  left: 0,
                  right: 0,
                  top: 0,
                  child: _PlayerTopBar(
                    title: widget.item.name,
                    subtitle: _playerSubtitle(widget.item),
                    closing: _closing,
                    visible: _chromeVisible,
                    showWindowButtons:
                        !kIsWeb &&
                        defaultTargetPlatform == TargetPlatform.windows,
                    onBack: () => unawaited(_closePlayer()),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  // 顶栏副标题：类型 · 年份 · 时长，缺省字段自动省略。
  String _playerSubtitle(EmbyPcItem item) {
    final type = switch (item.type) {
      'Movie' => '电影',
      'Series' => '剧集',
      'Episode' => '剧集',
      'Video' => '视频',
      _ => '',
    };
    final parts = <String>[
      if (type.isNotEmpty) type,
      if (item.productionYear != null) '${item.productionYear}',
      if (item.runtimeLabel.isNotEmpty) item.runtimeLabel,
    ];
    return parts.join(' · ');
  }
}

// 播放器自绘顶栏：渐变遮罩 + 返回按钮 + 标题信息 + 窗口按钮，随控制层淡入淡出。
class _PlayerTopBar extends StatelessWidget {
  final String title;
  final String subtitle;
  final bool closing;
  final bool visible;
  final bool showWindowButtons;
  final VoidCallback onBack;

  const _PlayerTopBar({
    required this.title,
    required this.subtitle,
    required this.closing,
    required this.visible,
    required this.showWindowButtons,
    required this.onBack,
  });

  @override
  Widget build(BuildContext context) {
    final narrow = MediaQuery.sizeOf(context).width < 600;
    final row = Padding(
      padding: EdgeInsets.fromLTRB(
        narrow ? 8 : 14,
        8,
        showWindowButtons ? 0 : 14,
        8,
      ),
      child: Row(
        children: [
          _PlayerRoundButton(
            icon: Icons.arrow_back_rounded,
            tooltip: '返回',
            onPressed: closing ? null : onBack,
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontFamily: 'Microsoft YaHei UI',
                    fontSize: narrow ? 13.5 : 15,
                    fontWeight: FontWeight.w600,
                    letterSpacing: 0.3,
                    color: Colors.white,
                    shadows: const [
                      Shadow(color: Color(0x99000000), blurRadius: 8),
                    ],
                  ),
                ),
                if (!narrow) ...[
                  const SizedBox(height: 2),
                  Text(
                    closing
                        ? '正在结束播放…'
                        : (subtitle.isEmpty ? '正在播放' : subtitle),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 11.5,
                      color: Colors.white.withValues(alpha: 0.55),
                    ),
                  ),
                ],
              ],
            ),
          ),
          if (closing) ...[
            const SizedBox(width: 12),
            const SizedBox.square(
              dimension: 16,
              child: CircularProgressIndicator(
                strokeWidth: 2,
                color: Colors.white70,
              ),
            ),
          ],
          if (showWindowButtons)
            WindowsCaptionButtons(
              height: 64,
              foregroundColor: Colors.white70,
              hoverColor: Colors.white.withValues(alpha: 0.12),
            )
          else
            const SizedBox(width: 4),
        ],
      ),
    );

    // 拖动层必须和栏高一起约束在 64 内；否则 Positioned.fill 会把 Stack 撑到整屏，
    // 透明拖拽层覆盖视频后鼠标事件到不了播放器控制层。
    final bar = Container(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [
            Colors.black.withValues(alpha: 0.82),
            Colors.black.withValues(alpha: 0.34),
            Colors.transparent,
          ],
          stops: const [0, 0.62, 1],
        ),
      ),
      // 移动端把状态栏高度让出来，桌面端 SafeArea 为 0，不改变 64 的栏高。
      child: SafeArea(
        bottom: false,
        child: SizedBox(
          height: 64,
          child: showWindowButtons
              // 顶栏空白处可拖动窗口；按钮与标题位于上层，优先响应鼠标事件。
              ? Stack(
                  children: [
                    Positioned.fill(
                      child: WindowsDragArea(child: const SizedBox.expand()),
                    ),
                    Positioned.fill(child: row),
                  ],
                )
              // 非 Windows 没有拖动层，用透明手势吃掉点击，避免空白处误触暂停。
              : GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () {},
                  child: row,
                ),
        ),
      ),
    );

    return IgnorePointer(
      ignoring: !visible,
      child: AnimatedOpacity(
        opacity: visible ? 1 : 0,
        duration: const Duration(milliseconds: 180),
        child: bar,
      ),
    );
  }
}

// 播放器内的玻璃圆钮：顶栏与底部控制层共用，含实心主操作样式。
class _PlayerRoundButton extends StatefulWidget {
  final IconData icon;
  final String tooltip;
  final VoidCallback? onPressed;
  final bool filled;
  final double size;

  const _PlayerRoundButton({
    required this.icon,
    required this.tooltip,
    required this.onPressed,
    this.filled = false,
    this.size = 38,
  });

  @override
  State<_PlayerRoundButton> createState() => _PlayerRoundButtonState();
}

class _PlayerRoundButtonState extends State<_PlayerRoundButton> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final enabled = widget.onPressed != null;
    final background = widget.filled
        ? Colors.white.withValues(alpha: _hovered ? 1 : 0.92)
        : Colors.white.withValues(alpha: _hovered ? 0.18 : 0.10);
    final foreground = widget.filled ? const Color(0xFF12151A) : Colors.white;
    return Tooltip(
      message: widget.tooltip,
      child: MouseRegion(
        cursor: enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() => _hovered = false),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: widget.onPressed,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 140),
            width: widget.size,
            height: widget.size,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: enabled ? background : background.withValues(alpha: 0.4),
              shape: BoxShape.circle,
              border: widget.filled
                  ? null
                  : Border.all(color: Colors.white.withValues(alpha: 0.16)),
            ),
            child: Icon(
              widget.icon,
              size: widget.size * 0.55,
              color: enabled ? foreground : foreground.withValues(alpha: 0.4),
            ),
          ),
        ),
      ),
    );
  }
}

class _BifPreviewFrame {
  final int timestampMs;
  final int offset;
  final int nextOffset;

  const _BifPreviewFrame({
    required this.timestampMs,
    required this.offset,
    required this.nextOffset,
  });
}

class _BifPreviewData {
  final Uint8List bytes;
  final List<_BifPreviewFrame> frames;

  const _BifPreviewData({required this.bytes, required this.frames});

  // BIF 使用小端序索引，每个索引项保存时间戳和对应 JPEG 的起始偏移。
  factory _BifPreviewData.parse(Uint8List bytes) {
    const headerLength = 64;
    const indexEntryLength = 8;
    if (bytes.length < headerLength + indexEntryLength * 2) {
      throw const FormatException('BIF preview file is too small');
    }
    if (bytes[1] != 0x42 || bytes[2] != 0x49 || bytes[3] != 0x46) {
      throw const FormatException('Invalid BIF preview header');
    }

    final view = ByteData.sublistView(bytes);
    final maxFrameCount = math.max(
      0,
      ((bytes.length - headerLength) ~/ indexEntryLength) - 1,
    );
    // 标准 BIF 布局：偏移 8 是版本号(固定 0)、偏移 12 是帧数、偏移 16 是帧间隔(ms)；
    // 服务端早期版本把帧数写在偏移 8，读到 0 或越界时按旧布局回退。
    var declaredFrameCount = view.getUint32(8, Endian.little);
    if (declaredFrameCount == 0 || declaredFrameCount > maxFrameCount) {
      declaredFrameCount = view.getUint32(12, Endian.little);
    }
    final frameCount = math.min(declaredFrameCount, maxFrameCount);
    final frames = <_BifPreviewFrame>[];

    for (var index = 0; index < frameCount; index += 1) {
      final entryOffset = headerLength + index * indexEntryLength;
      final nextEntryOffset = entryOffset + indexEntryLength;
      final timestamp = view.getUint32(entryOffset, Endian.little);
      final offset = view.getUint32(entryOffset + 4, Endian.little);
      final nextOffset = view.getUint32(nextEntryOffset + 4, Endian.little);
      if (timestamp == 0xffffffff ||
          offset >= nextOffset ||
          nextOffset > bytes.length) {
        continue;
      }
      frames.add(
        _BifPreviewFrame(
          // 索引里的时间戳已经是毫秒，不能再乘帧间隔，否则只有首帧会被命中。
          timestampMs: timestamp,
          offset: offset,
          nextOffset: nextOffset,
        ),
      );
    }

    if (frames.isEmpty) {
      throw const FormatException('BIF preview has no valid frames');
    }
    return _BifPreviewData(bytes: bytes, frames: List.unmodifiable(frames));
  }

  // 二分查找不晚于目标时间的最近一帧，保证拖动时无需顺序扫描全部索引。
  int findFrameIndex(int targetMs) {
    var low = 0;
    var high = frames.length - 1;
    var result = 0;
    while (low <= high) {
      final middle = (low + high) ~/ 2;
      if (frames[middle].timestampMs <= targetMs) {
        result = middle;
        low = middle + 1;
      } else {
        high = middle - 1;
      }
    }
    return result;
  }

  Uint8List frameBytes(int index) {
    final frame = frames[index];
    return Uint8List.sublistView(bytes, frame.offset, frame.nextOffset);
  }
}

class _ThumbnailPreviewFrame {
  final int index;
  final Uint8List imageBytes;

  const _ThumbnailPreviewFrame({required this.index, required this.imageBytes});
}

class _ThumbnailPreviewController {
  final Map<int, Uint8List> _frameCache = {};
  _BifPreviewData? _previewData;
  int _revision = 0;

  bool get isAvailable => _previewData != null;

  int get revision => _revision;

  // 当前先使用已加载的 BIF；以后接入 Trickplay 时仍由该控制器统一提供图片。
  void updateData(_BifPreviewData previewData) {
    _previewData = previewData;
    _frameCache.clear();
    _revision += 1;
  }

  _ThumbnailPreviewFrame? getThumbnailAt(Duration position) {
    final previewData = _previewData;
    if (previewData == null) return null;

    final index = previewData.findFrameIndex(position.inMilliseconds);
    // 同一缩略帧复用字节视图，避免播放器频繁刷新时重复解析图片。
    final imageBytes = _frameCache.putIfAbsent(
      index,
      () => previewData.frameBytes(index),
    );
    return _ThumbnailPreviewFrame(index: index, imageBytes: imageBytes);
  }

  void clear() {
    _previewData = null;
    _frameCache.clear();
    _revision += 1;
  }
}

class _PlayerControls extends StatefulWidget {
  final Player player;
  final String itemId;
  final String mediaSourceId;
  final List<EmbyPcMediaStream> externalSubtitles;
  final Duration position;
  final Duration duration;
  final bool isPlaying;
  final bool buffering;
  final ValueListenable<double?> networkSpeed;
  // 页面级鼠标移动脉冲：控制层自身的 hover 被上层覆盖时依靠它唤回控制栏。
  final ValueListenable<int> hoverPulse;
  final _ThumbnailPreviewController thumbnailPreviewController;
  final bool muted;
  final double volume;
  final BoxFit videoFit;
  // 倍速由页面统一持有，控制层只负责展示与回传选择。
  final double speed;
  // 全屏状态由页面持有：不再依赖 media_kit 的全屏路由，只作为展示与回调。
  final bool isFullscreen;
  final GlobalKey<_VolumeControlState> volumeControlKey;
  final VoidCallback onToggleFullscreen;
  final VoidCallback onTogglePlay;
  final VoidCallback onToggleMute;
  final ValueChanged<BoxFit> onVideoFitChanged;
  final ValueChanged<double> onVolumeChanged;
  final ValueChanged<double> onSpeedChanged;
  // 所有 seek 统一走页面回调，便于在跳转后立即补一次进度上报。
  final ValueChanged<Duration> onSeek;

  const _PlayerControls({
    required this.player,
    required this.itemId,
    required this.mediaSourceId,
    required this.externalSubtitles,
    required this.position,
    required this.duration,
    required this.isPlaying,
    required this.buffering,
    required this.networkSpeed,
    required this.hoverPulse,
    required this.thumbnailPreviewController,
    required this.muted,
    required this.volume,
    required this.videoFit,
    required this.speed,
    required this.isFullscreen,
    required this.volumeControlKey,
    required this.onToggleFullscreen,
    required this.onTogglePlay,
    required this.onToggleMute,
    required this.onVideoFitChanged,
    required this.onVolumeChanged,
    required this.onSpeedChanged,
    required this.onSeek,
  });

  @override
  State<_PlayerControls> createState() => _PlayerControlsState();
}

class _PlayerControlsState extends State<_PlayerControls> {
  // 方向键使用播放器中常见的 5 秒步长，避免 10 秒跳转过于突兀。
  static const _keyboardSeekStep = Duration(seconds: 5);
  static const _keyboardRewindStep = Duration(seconds: -5);
  // 每次方向键调整 5 个音量单位，与桌面端音量操作保持一致。
  static const _keyboardVolumeStep = 5.0;
  // 播放中一段时间无操作后隐藏工具栏，避免长期遮挡画面。
  static const _controlsAutoHideDelay = Duration(seconds: 2);

  Timer? _controlsHideTimer;
  bool _controlsVisible = true;
  // 音轨/字幕轨来自 media_kit 的轨道事件，控制层自己订阅，页面无需转发。
  final List<StreamSubscription<dynamic>> _trackSubscriptions = [];
  Tracks? _tracks;
  Track? _currentTrack;

  @override
  void initState() {
    super.initState();
    _tracks = player.state.tracks;
    _currentTrack = player.state.track;
    _trackSubscriptions.add(
      player.stream.tracks.listen((tracks) {
        if (mounted) setState(() => _tracks = tracks);
      }),
    );
    _trackSubscriptions.add(
      player.stream.track.listen((track) {
        if (mounted) setState(() => _currentTrack = track);
      }),
    );
    widget.hoverPulse.addListener(_handleHoverPulse);
  }

  Player get player => widget.player;
  Duration get position => widget.position;
  Duration get duration => widget.duration;
  bool get isPlaying => widget.isPlaying;
  bool get buffering => widget.buffering;
  ValueListenable<double?> get networkSpeed => widget.networkSpeed;
  _ThumbnailPreviewController get thumbnailPreviewController =>
      widget.thumbnailPreviewController;
  bool get muted => widget.muted;
  double get volume => widget.volume;
  BoxFit get videoFit => widget.videoFit;
  double get speed => widget.speed;
  bool get isFullscreen => widget.isFullscreen;
  GlobalKey<_VolumeControlState> get volumeControlKey =>
      widget.volumeControlKey;
  VoidCallback get onTogglePlay => widget.onTogglePlay;
  VoidCallback get onToggleMute => widget.onToggleMute;
  VoidCallback get onToggleFullscreen => widget.onToggleFullscreen;
  ValueChanged<BoxFit> get onVideoFitChanged => widget.onVideoFitChanged;
  ValueChanged<double> get onVolumeChanged => widget.onVolumeChanged;
  ValueChanged<Duration> get onSeek => widget.onSeek;

  bool get _usesAndroidTouchGestures =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  bool get _usesAndroidFullscreenControls =>
      _usesAndroidTouchGestures && isFullscreen;

  // 桌面端播放中同样自动隐藏控制层，让画面完整可见；暂停时保持可见便于操作。
  bool get _usesDesktopAutoHideControls {
    if (kIsWeb) return false;
    return defaultTargetPlatform == TargetPlatform.windows ||
        defaultTargetPlatform == TargetPlatform.macOS ||
        defaultTargetPlatform == TargetPlatform.linux;
  }

  bool get _autoHideControls =>
      _usesAndroidFullscreenControls ||
      (_usesDesktopAutoHideControls && isPlaying);

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _synchronizeControlsVisibility();
  }

  @override
  void didUpdateWidget(covariant _PlayerControls oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.hoverPulse != widget.hoverPulse) {
      oldWidget.hoverPulse.removeListener(_handleHoverPulse);
      widget.hoverPulse.addListener(_handleHoverPulse);
    }
    if (oldWidget.isFullscreen != isFullscreen) {
      // 切换全屏时先亮出工具栏，避免刚进全屏就只剩画面、找不到退出按钮。
      _controlsVisible = true;
      _synchronizeControlsVisibility();
      return;
    }
    if (!_autoHideControls || !isPlaying) {
      _controlsHideTimer?.cancel();
      _controlsVisible = true;
    } else if (!oldWidget.isPlaying) {
      // 从暂停恢复播放时先保留工具栏，随后重新开始自动隐藏计时。
      _controlsVisible = true;
      _scheduleControlsHide();
    }
  }

  void _synchronizeControlsVisibility() {
    if (_autoHideControls && isPlaying) {
      _scheduleControlsHide();
    } else {
      _controlsHideTimer?.cancel();
      _controlsVisible = true;
    }
  }

  void _scheduleControlsHide() {
    _controlsHideTimer?.cancel();
    if (!_autoHideControls || !isPlaying) return;
    _controlsHideTimer = Timer(_controlsAutoHideDelay, () {
      if (!mounted || !_autoHideControls || !isPlaying) return;
      setState(() => _controlsVisible = false);
    });
  }

  // 页面级鼠标移动：指针落在顶栏或拖动层上时控制层自身收不到 hover，这里补齐。
  void _handleHoverPulse() => _revealControls();

  // 指针移动时重新显示控制层并重置计时；鼠标静止 2 秒后再次隐藏。
  void _revealControls() {
    if (!_autoHideControls) return;
    if (!_controlsVisible) setState(() => _controlsVisible = true);
    _scheduleControlsHide();
  }

  void _handleSurfaceTap() {
    if (!_autoHideControls) {
      onTogglePlay();
      return;
    }
    if (!isPlaying) return;
    if (_controlsVisible) {
      _controlsHideTimer?.cancel();
      setState(() => _controlsVisible = false);
    } else {
      setState(() => _controlsVisible = true);
      _scheduleControlsHide();
    }
  }

  void _handleControlsPointerDown(PointerDownEvent event) {
    if (_autoHideControls) _controlsHideTimer?.cancel();
  }

  void _handleControlsPointerEnd(PointerEvent event) {
    if (_autoHideControls) _scheduleControlsHide();
  }

  void _handleVideoFitMenuOpened() {
    // 菜单显示期间保持底部工具栏可见，避免用户选择模式时工具栏先行隐藏。
    if (_autoHideControls) _controlsHideTimer?.cancel();
  }

  void _handleVideoFitMenuCanceled() {
    if (_autoHideControls) _scheduleControlsHide();
  }

  void _handleVideoFitSelected(BoxFit fit) {
    onVideoFitChanged(fit);
    if (_autoHideControls) _scheduleControlsHide();
  }

  String _videoFitLabel(BoxFit fit) {
    if (fit == BoxFit.cover) return '铺满屏幕';
    if (fit == BoxFit.fill) return '拉伸铺满';
    return '适应屏幕';
  }

  PopupMenuItem<BoxFit> _videoFitMenuItem({
    required BoxFit fit,
    required String label,
    required String description,
  }) {
    final selected = videoFit == fit;
    return PopupMenuItem<BoxFit>(
      value: fit,
      height: 58,
      child: Row(
        children: [
          SizedBox(
            width: 24,
            child: selected
                ? const Icon(Icons.check_rounded, color: Colors.white, size: 20)
                : null,
          ),
          const SizedBox(width: 10),
          Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(label, style: const TextStyle(color: Colors.white)),
              Text(
                description,
                style: const TextStyle(color: Colors.white60, fontSize: 12),
              ),
            ],
          ),
        ],
      ),
    );
  }

  // 播放器菜单固定使用深色底 (0xFF202020)，不能沿用全局主题的 onSurface 文字色，
  // 否则在亮色主题下文字与勾选图标是深色，落在深色菜单上几乎看不见。
  PopupMenuItem<T> _playerMenuItem<T>({
    required T value,
    required String label,
    bool selected = false,
  }) {
    return PopupMenuItem<T>(
      value: value,
      child: Row(
        children: [
          SizedBox(
            width: 24,
            child: selected
                ? const Icon(Icons.check_rounded, color: Colors.white, size: 20)
                : null,
          ),
          const SizedBox(width: 10),
          Flexible(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(color: Colors.white),
            ),
          ),
        ],
      ),
    );
  }

  // 播放器菜单允许比默认 280 更宽，长字幕/音轨标题无需过早截断；窄屏下不超出屏幕。
  BoxConstraints _playerMenuConstraints() {
    final screenWidth = MediaQuery.sizeOf(context).width;
    return BoxConstraints(
      minWidth: 112,
      maxWidth: screenWidth.clamp(112, 360).toDouble(),
    );
  }

  @override
  void dispose() {
    _controlsHideTimer?.cancel();
    widget.hoverPulse.removeListener(_handleHoverPulse);
    for (final subscription in _trackSubscriptions) {
      unawaited(subscription.cancel());
    }
    super.dispose();
  }

  // Esc 只用于退出全屏；非全屏时按键照常交给上层处理。
  void _handleEscape() {
    if (isFullscreen) onToggleFullscreen();
  }

  void _seekBy(Duration delta) {
    final currentPosition = player.state.position;
    final mediaDuration = player.state.duration;
    var targetPosition = currentPosition + delta;
    if (targetPosition < Duration.zero) {
      targetPosition = Duration.zero;
    } else if (mediaDuration > Duration.zero &&
        targetPosition > mediaDuration) {
      targetPosition = mediaDuration;
    }
    onSeek(targetPosition);
  }

  void _adjustVolume(double delta) {
    // 通过页面回调修改音量，确保键盘、滑块和静音状态使用同一份状态。
    final targetVolume = (volume + delta).clamp(0.0, 100.0).toDouble();
    onVolumeChanged(targetVolume);
    // 键盘调节后显示现有音量条，连续按键时由音量控件重新计算隐藏时间。
    volumeControlKey.currentState?.showForKeyboardAdjustment();
  }

  @override
  Widget build(BuildContext context) {
    final usesAndroidFullscreenControls = _usesAndroidFullscreenControls;
    // 桌面端播放中同样按自动隐藏状态决定控制层可见性。
    final controlsVisible =
        !_autoHideControls || _controlsVisible || !isPlaying;
    final pausedIndicator = Container(
      width: 72,
      height: 72,
      decoration: BoxDecoration(
        // 半透明白色按钮兼顾不同亮度视频画面的可读性。
        color: const Color(0x2EFFFFFF),
        shape: BoxShape.circle,
        border: Border.all(color: const Color(0xB3FFFFFF)),
        boxShadow: const [
          BoxShadow(
            color: Colors.black38,
            blurRadius: 24,
            offset: Offset(0, 8),
          ),
        ],
      ),
      child: const Icon(
        Icons.play_arrow_rounded,
        color: Colors.white,
        size: 46,
      ),
    );
    final playbackStateIndicator = Center(
      child: AnimatedSwitcher(
        duration: const Duration(milliseconds: 180),
        switchInCurve: Curves.easeOut,
        switchOutCurve: Curves.easeIn,
        child: isPlaying || buffering
            ? const SizedBox.shrink(key: ValueKey('playing'))
            : usesAndroidFullscreenControls
            ? Semantics(
                key: const ValueKey('paused'),
                button: true,
                label: '播放',
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: onTogglePlay,
                  child: pausedIndicator,
                ),
              )
            : KeyedSubtree(
                key: const ValueKey('paused'),
                child: pausedIndicator,
              ),
      ),
    );

    return CallbackShortcuts(
      bindings: {
        // 桌面端播放快捷键仅响应首次按下，避免长按造成播放状态或全屏状态反复切换。
        const SingleActivator(LogicalKeyboardKey.space, includeRepeats: false):
            onTogglePlay,
        const SingleActivator(LogicalKeyboardKey.enter, includeRepeats: false):
            onToggleFullscreen,
        // 同时支持桌面键盘的数字键盘回车键切换全屏。
        const SingleActivator(
          LogicalKeyboardKey.numpadEnter,
          includeRepeats: false,
        ): onToggleFullscreen,
        // 全屏时 Esc 直接退出全屏；菜单打开时由菜单优先响应。
        const SingleActivator(LogicalKeyboardKey.escape, includeRepeats: false):
            _handleEscape,
        // 自定义控制层接管默认控制层的方向键交互。
        const SingleActivator(LogicalKeyboardKey.arrowLeft): () =>
            _seekBy(_keyboardRewindStep),
        const SingleActivator(LogicalKeyboardKey.arrowRight): () =>
            _seekBy(_keyboardSeekStep),
        const SingleActivator(LogicalKeyboardKey.arrowUp): () =>
            _adjustVolume(_keyboardVolumeStep),
        const SingleActivator(LogicalKeyboardKey.arrowDown): () =>
            _adjustVolume(-_keyboardVolumeStep),
      },
      child: Focus(
        autofocus: true,
        // 鼠标移动即唤回控制层；控制层隐藏期间一并隐藏系统光标。
        child: MouseRegion(
          cursor: controlsVisible
              ? SystemMouseCursors.click
              : SystemMouseCursors.none,
          onHover: (_) => _revealControls(),
          child: Stack(
            fit: StackFit.expand,
            children: [
              // 安卓全屏单击画面只切换工具栏；其他平台继续沿用单击播放或暂停。
              Positioned.fill(
                child: Semantics(
                  button: true,
                  label: usesAndroidFullscreenControls
                      ? (controlsVisible ? '隐藏播放控制' : '显示播放控制')
                      : (isPlaying ? '暂停' : '播放'),
                  child: _usesAndroidTouchGestures
                      ? _AndroidPlayerGestureLayer(
                          player: player,
                          volume: volume,
                          onTap: _handleSurfaceTap,
                          onVolumeChanged: onVolumeChanged,
                          child: playbackStateIndicator,
                        )
                      : MouseRegion(
                          // 控制层隐藏时连同光标一起隐藏，避免画面上残留箭头。
                          cursor: controlsVisible
                              ? SystemMouseCursors.click
                              : SystemMouseCursors.none,
                          child: GestureDetector(
                            behavior: HitTestBehavior.opaque,
                            onTap: onTogglePlay,
                            child: playbackStateIndicator,
                          ),
                        ),
                ),
              ),
              Positioned.fill(
                child: IgnorePointer(
                  child: AnimatedSwitcher(
                    duration: const Duration(milliseconds: 180),
                    switchInCurve: Curves.easeOut,
                    switchOutCurve: Curves.easeIn,
                    // 两种状态的组件类型已经不同；不使用固定 Key，避免缓冲状态快速反复时
                    // 新旧动画子项在 AnimatedSwitcher 的 Stack 中产生重复 Key。
                    child: buffering
                        ? Center(
                            child: _PlayerLoadingIndicator(
                              statusText: '正在缓冲',
                              networkSpeed: networkSpeed,
                            ),
                          )
                        : const SizedBox.shrink(),
                  ),
                ),
              ),
              // 渐变跟随工具栏淡入淡出，但始终不拦截视频区域的鼠标与触摸事件。
              Positioned(
                left: 0,
                right: 0,
                bottom: 0,
                height: 160,
                child: IgnorePointer(
                  child: AnimatedOpacity(
                    opacity: controlsVisible ? 1 : 0,
                    duration: const Duration(milliseconds: 180),
                    child: const DecoratedBox(
                      decoration: BoxDecoration(
                        gradient: LinearGradient(
                          begin: Alignment.topCenter,
                          end: Alignment.bottomCenter,
                          colors: [Colors.transparent, Color(0xD9000000)],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
              Positioned(
                left: 0,
                right: 0,
                bottom: 0,
                child: IgnorePointer(
                  ignoring: !controlsVisible,
                  child: AnimatedOpacity(
                    opacity: controlsVisible ? 1 : 0,
                    duration: const Duration(milliseconds: 180),
                    child: Listener(
                      // 整个控制栏矩形都拦截点击，避免透明间距将事件透传给视频播放区域。
                      behavior: HitTestBehavior.opaque,
                      // 操作按钮或拖动进度条期间暂停倒计时，松手后重新计时。
                      onPointerDown: _handleControlsPointerDown,
                      onPointerUp: _handleControlsPointerEnd,
                      onPointerCancel: _handleControlsPointerEnd,
                      child: SafeArea(
                        top: false,
                        minimum: const EdgeInsets.only(bottom: 8),
                        child: LayoutBuilder(
                          builder: (context, constraints) {
                            final compact = constraints.maxWidth < 520;
                            final showTotalTime = constraints.maxWidth >= 380;
                            final timeTextWidget = Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Text(
                                  _formatDuration(position),
                                  style: const TextStyle(
                                    color: Colors.white,
                                    fontSize: 12.5,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                                if (showTotalTime)
                                  Text(
                                    ' / ${_formatDuration(duration)}',
                                    style: TextStyle(
                                      color: Colors.white.withValues(
                                        alpha: 0.55,
                                      ),
                                      fontSize: 11.5,
                                    ),
                                  ),
                              ],
                            );
                            return Padding(
                              padding: EdgeInsets.fromLTRB(
                                compact ? 8 : 16,
                                0,
                                compact ? 8 : 16,
                                2,
                              ),
                              // 控制层收进一块玻璃面板，画面亮暗复杂时文字和图标依然清晰。
                              child: Container(
                                padding: EdgeInsets.fromLTRB(
                                  compact ? 10 : 14,
                                  4,
                                  compact ? 10 : 14,
                                  compact ? 4 : 6,
                                ),
                                decoration: BoxDecoration(
                                  color: Colors.black.withValues(alpha: 0.42),
                                  borderRadius: BorderRadius.circular(
                                    compact ? 14 : 18,
                                  ),
                                  border: Border.all(
                                    color: Colors.white.withValues(alpha: 0.08),
                                  ),
                                  boxShadow: [
                                    BoxShadow(
                                      color: Colors.black.withValues(
                                        alpha: 0.28,
                                      ),
                                      blurRadius: 20,
                                      offset: const Offset(0, 8),
                                    ),
                                  ],
                                ),
                                child: Column(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    const SizedBox(height: 4),
                                    _PreviewTimelineBar(
                                      position: position,
                                      duration: duration,
                                      thumbnailController:
                                          thumbnailPreviewController,
                                      onSeek: onSeek,
                                    ),
                                    const SizedBox(height: 2),
                                    Row(
                                      children: [
                                        // 主操作使用实心白色圆钮，播放/暂停一眼可辨。
                                        _PlayerRoundButton(
                                          icon: isPlaying
                                              ? Icons.pause_rounded
                                              : Icons.play_arrow_rounded,
                                          tooltip: isPlaying ? '暂停' : '播放',
                                          filled: true,
                                          size: compact ? 36 : 40,
                                          onPressed: onTogglePlay,
                                        ),
                                        SizedBox(width: compact ? 10 : 12),
                                        // 时间区域独占剩余空间，右侧操作区因此始终贴住窗口右边；
                                        // 窄屏下用 FittedBox 等比缩小，长时长不会把时间文本撑出右溢出。
                                        Expanded(
                                          child: Padding(
                                            padding: EdgeInsets.only(
                                              right: compact ? 4 : 8,
                                            ),
                                            child: Align(
                                              alignment: Alignment.centerLeft,
                                              child: FittedBox(
                                                fit: BoxFit.scaleDown,
                                                alignment: Alignment.centerLeft,
                                                child: timeTextWidget,
                                              ),
                                            ),
                                          ),
                                        ),
                                        // 右侧操作区保持贴右；竖向音量层不参与控制栏宽度分配。
                                        Row(
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            // 字幕轨/音轨按容器轨道与扫描到的外挂字幕动态出现，字幕在前。
                                            if ((_tracks?.subtitle.length ??
                                                       0) +
                                                    widget
                                                        .externalSubtitles
                                                        .length >
                                                0)
                                              _menuSlot(
                                                compact: compact,
                                                child: _buildSubtitleMenu(
                                                  _tracks?.subtitle ?? const [],
                                                  compact: compact,
                                                ),
                                              ),
                                            if ((_tracks?.audio.length ?? 0) >
                                                1)
                                              _menuSlot(
                                                compact: compact,
                                                child: _buildAudioMenu(
                                                  _tracks!.audio,
                                                  compact: compact,
                                                ),
                                              ),
                                            _menuSlot(
                                              compact: compact,
                                              child: _buildSpeedMenu(
                                                compact: compact,
                                              ),
                                            ),
                                            // 使用简洁的调节图标区分画面模式菜单与旁边的全屏按钮。
                                            _menuSlot(
                                              compact: compact,
                                              child: PopupMenuButton<BoxFit>(
                                                tooltip:
                                                    '画面模式：${_videoFitLabel(videoFit)}',
                                                color: const Color(0xFF202020),
                                                padding: compact
                                                    ? EdgeInsets.zero
                                                    : const EdgeInsets.all(8),
                                                iconSize: compact ? 18 : 20,
                                                icon: const Icon(
                                                  Icons.tune_rounded,
                                                  color: Colors.white,
                                                ),
                                                onOpened:
                                                    _handleVideoFitMenuOpened,
                                                onCanceled:
                                                    _handleVideoFitMenuCanceled,
                                                onSelected:
                                                    _handleVideoFitSelected,
                                                itemBuilder: (context) => [
                                                  _videoFitMenuItem(
                                                    fit: BoxFit.contain,
                                                    label: '适应屏幕',
                                                    description: '完整显示，不裁剪',
                                                  ),
                                                  _videoFitMenuItem(
                                                    fit: BoxFit.cover,
                                                    label: '铺满屏幕',
                                                    description: '等比铺满，可能裁剪',
                                                  ),
                                                  _videoFitMenuItem(
                                                    fit: BoxFit.fill,
                                                    label: '拉伸铺满',
                                                    description: '填满画面，可能变形',
                                                  ),
                                                ],
                                              ),
                                            ),
                                            _VolumeControl(
                                              key: volumeControlKey,
                                              volume: volume,
                                              muted: muted,
                                              compact: compact,
                                              onToggleMute: onToggleMute,
                                              onVolumeChanged: onVolumeChanged,
                                            ),
                                            // 全屏由页面切换窗口状态，不再重建播放器路由。
                                            _PlayerRoundButton(
                                              icon: isFullscreen
                                                  ? Icons
                                                        .fullscreen_exit_rounded
                                                  : Icons.fullscreen_rounded,
                                              tooltip: isFullscreen
                                                  ? '退出全屏 (Esc)'
                                                  : '全屏',
                                              size: compact ? 32 : 36,
                                              onPressed: onToggleFullscreen,
                                            ),
                                          ],
                                        ),
                                      ],
                                    ),
                                  ],
                                ),
                              ),
                            );
                          },
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  String _formatDuration(Duration value) {
    final hours = value.inHours;
    final minutes = value.inMinutes.remainder(60).toString().padLeft(2, '0');
    final seconds = value.inSeconds.remainder(60).toString().padLeft(2, '0');
    return hours > 0 ? '$hours:$minutes:$seconds' : '$minutes:$seconds';
  }

  // ---- 倍速与轨道切换（S5.7）----

  // 窄屏下把右侧菜单压进固定槽位并去掉内边距，给时间文本多留出宽度。
  Widget _menuSlot({required bool compact, required Widget child}) =>
      compact ? SizedBox(width: 32, height: 36, child: child) : child;

  String _formatRate(double rate) {
    final text = rate == rate.roundToDouble()
        ? rate.toStringAsFixed(0)
        : rate.toStringAsFixed(2).replaceFirst(RegExp(r'0+$'), '');
    return '$text×';
  }

  // 轨道标题优先用容器提供的 title，其次语言，最后才退化到 id。
  String _trackLabel(String id, String? title, String? language) {
    final label = (title ?? '').trim();
    final lang = (language ?? '').trim();
    if (label.isNotEmpty && lang.isNotEmpty && label != lang) {
      return '$label ($lang)';
    }
    if (label.isNotEmpty) return label;
    if (lang.isNotEmpty) return lang;
    return id;
  }

  Widget _buildSpeedMenu({required bool compact}) {
    const rates = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0];
    return PopupMenuButton<double>(
      tooltip: '倍速 ${_formatRate(speed)}',
      color: const Color(0xFF202020),
      padding: compact ? EdgeInsets.zero : const EdgeInsets.all(8),
      iconSize: compact ? 18 : 20,
      icon: const Icon(Icons.speed_rounded, color: Colors.white),
      onSelected: (rate) => widget.onSpeedChanged(rate),
      itemBuilder: (context) => [
        for (final rate in rates)
          _playerMenuItem<double>(
            value: rate,
            label: _formatRate(rate),
            selected: (speed - rate).abs() < 0.01,
          ),
      ],
    );
  }

  Widget _buildAudioMenu(List<AudioTrack> tracks, {required bool compact}) {
    return PopupMenuButton<String>(
      tooltip: '音轨',
      color: const Color(0xFF202020),
      constraints: _playerMenuConstraints(),
      padding: compact ? EdgeInsets.zero : const EdgeInsets.all(8),
      iconSize: compact ? 18 : 20,
      icon: const Icon(Icons.audiotrack_rounded, color: Colors.white),
      onSelected: (id) {
        for (final track in tracks) {
          if (track.id == id) {
            unawaited(player.setAudioTrack(track));
            return;
          }
        }
      },
      itemBuilder: (context) => [
        for (final track in tracks)
          _playerMenuItem<String>(
            value: track.id,
            label: _trackLabel(track.id, track.title, track.language),
            selected: track.id == _currentTrack?.audio.id,
          ),
      ],
    );
  }

  // 外挂字幕统一加后缀，既与内嵌字幕区分，也避免与 mpv 加载后的轨道标题重名。
  String _externalSubtitleLabel(EmbyPcMediaStream stream) {
    final title = stream.title.trim();
    final language = stream.language.trim();
    final base = title.isNotEmpty
        ? title
        : (language.isNotEmpty ? language : '字幕');
    final codec = stream.codec.trim();
    final suffix = codec.isEmpty ? '外挂' : '外挂 ${codec.toUpperCase()}';
    return '$base（$suffix）';
  }

  Widget _buildSubtitleMenu(List<SubtitleTrack> tracks, {required bool compact}) {
    final external = widget.externalSubtitles;
    final externalLabels = {
      for (final stream in external) _externalSubtitleLabel(stream),
    };
    // mpv 加载外挂字幕后会把它也追加进 track-list，这里按标题过滤避免菜单重复。
    final visibleTracks = tracks
        .where((track) => !externalLabels.contains((track.title ?? '').trim()))
        .toList();
    final currentSubtitle = _currentTrack?.subtitle;
    final subtitlesOff = currentSubtitle?.id == 'no';
    final currentExternalTitle = (currentSubtitle?.title ?? '').trim();
    return PopupMenuButton<String>(
      tooltip: '字幕',
      color: const Color(0xFF202020),
      constraints: _playerMenuConstraints(),
      padding: compact ? EdgeInsets.zero : const EdgeInsets.all(8),
      iconSize: compact ? 18 : 20,
      icon: Icon(
        subtitlesOff ? Icons.subtitles_off_rounded : Icons.subtitles_rounded,
        color: Colors.white,
      ),
      onSelected: (id) {
        if (id == 'no') {
          unawaited(player.setSubtitleTrack(SubtitleTrack.no()));
          return;
        }
        if (id.startsWith('external:')) {
          final index = int.tryParse(id.substring('external:'.length));
          for (final stream in external) {
            if (stream.index != index) continue;
            final label = _externalSubtitleLabel(stream);
            unawaited(
              player.setSubtitleTrack(
                SubtitleTrack.uri(
                  EmbyPcService.instance.subtitleUrl(
                    widget.itemId,
                    mediaSourceId: widget.mediaSourceId,
                    index: stream.index,
                    format: stream.codec,
                  ),
                  title: label,
                  language: stream.language.trim().isEmpty
                      ? null
                      : stream.language.trim(),
                ),
              ),
            );
            return;
          }
          return;
        }
        for (final track in tracks) {
          if (track.id == id) {
            unawaited(player.setSubtitleTrack(track));
            return;
          }
        }
      },
      itemBuilder: (context) => [
        _playerMenuItem<String>(
          value: 'no',
          label: '关闭字幕',
          selected: subtitlesOff,
        ),
        for (final track in visibleTracks)
          _playerMenuItem<String>(
            value: track.id,
            label: _trackLabel(track.id, track.title, track.language),
            selected: track.id == currentSubtitle?.id,
          ),
        for (final stream in external)
          _playerMenuItem<String>(
            value: 'external:${stream.index}',
            label: _externalSubtitleLabel(stream),
            selected: currentExternalTitle == _externalSubtitleLabel(stream),
          ),
      ],
    );
  }
}

enum _AndroidPlayerGestureMode { pending, seek, brightness, volume }

class _AndroidPlayerGestureLayer extends StatefulWidget {
  final Player player;
  final double volume;
  final VoidCallback onTap;
  final ValueChanged<double> onVolumeChanged;
  final Widget child;

  const _AndroidPlayerGestureLayer({
    required this.player,
    required this.volume,
    required this.onTap,
    required this.onVolumeChanged,
    required this.child,
  });

  @override
  State<_AndroidPlayerGestureLayer> createState() =>
      _AndroidPlayerGestureLayerState();
}

class _AndroidPlayerGestureLayerState
    extends State<_AndroidPlayerGestureLayer> {
  static const double _directionLockDistance = 10;
  static const Duration _maximumSeekRange = Duration(minutes: 5);

  _AndroidPlayerGestureMode? _mode;
  Offset _dragOffset = Offset.zero;
  bool _startedOnLeft = false;
  double _brightness = 0.5;
  double _startBrightness = 0.5;
  double _startVolume = 0;
  double _displayValue = 0;
  Duration _startPosition = Duration.zero;
  Duration _seekPosition = Duration.zero;
  Timer? _feedbackTimer;
  bool _feedbackVisible = false;

  @override
  void initState() {
    super.initState();
    unawaited(_loadBrightness());
  }

  Future<void> _loadBrightness() async {
    final brightness = await _AndroidWindowBrightness.getBrightness();
    if (!mounted) return;
    _brightness = brightness;
  }

  void _handlePanStart(DragStartDetails details) {
    final width = context.size?.width ?? 0;
    _feedbackTimer?.cancel();
    _mode = _AndroidPlayerGestureMode.pending;
    _dragOffset = Offset.zero;
    _startedOnLeft = details.localPosition.dx < width / 2;
    _startBrightness = _brightness;
    _startVolume = widget.volume;
    _displayValue = _startedOnLeft ? _startBrightness * 100 : _startVolume;
    _startPosition = widget.player.state.position;
    _seekPosition = _startPosition;
    _feedbackVisible = false;
  }

  void _handlePanUpdate(DragUpdateDetails details) {
    final size = context.size;
    if (size == null || size.width <= 0 || size.height <= 0) return;

    _dragOffset += details.delta;
    if (_mode == _AndroidPlayerGestureMode.pending) {
      final horizontalDistance = _dragOffset.dx.abs();
      final verticalDistance = _dragOffset.dy.abs();
      if (math.max(horizontalDistance, verticalDistance) <
          _directionLockDistance) {
        return;
      }
      _mode = horizontalDistance >= verticalDistance
          ? _AndroidPlayerGestureMode.seek
          : (_startedOnLeft
                ? _AndroidPlayerGestureMode.brightness
                : _AndroidPlayerGestureMode.volume);
    }

    switch (_mode!) {
      case _AndroidPlayerGestureMode.seek:
        _updateSeek(size.width);
        break;
      case _AndroidPlayerGestureMode.brightness:
        _updateBrightness(size.height);
        break;
      case _AndroidPlayerGestureMode.volume:
        _updateVolume(size.height);
        break;
      case _AndroidPlayerGestureMode.pending:
        return;
    }
  }

  void _updateSeek(double width) {
    final duration = widget.player.state.duration;
    if (duration <= Duration.zero) return;
    // 横跨整个屏幕最多调整五分钟，长视频也能保持可控的拖动精度。
    final seekRange = duration < _maximumSeekRange
        ? duration
        : _maximumSeekRange;
    final deltaMilliseconds = seekRange.inMilliseconds * _dragOffset.dx / width;
    final targetMilliseconds =
        (_startPosition.inMilliseconds + deltaMilliseconds.round())
            .clamp(0, duration.inMilliseconds)
            .toInt();
    setState(() {
      _seekPosition = Duration(milliseconds: targetMilliseconds);
      _feedbackVisible = true;
    });
  }

  void _updateBrightness(double height) {
    final brightness = (_startBrightness - _dragOffset.dy / height)
        .clamp(0.01, 1.0)
        .toDouble();
    if ((brightness - _brightness).abs() < 0.005) return;
    setState(() {
      _brightness = brightness;
      _displayValue = brightness * 100;
      _feedbackVisible = true;
    });
    unawaited(_AndroidWindowBrightness.setBrightness(brightness));
  }

  void _updateVolume(double height) {
    final volume = (_startVolume - _dragOffset.dy / height * 100)
        .clamp(0.0, 100.0)
        .toDouble();
    if ((volume - _displayValue).abs() < 0.5 && _feedbackVisible) return;
    setState(() {
      _displayValue = volume;
      _feedbackVisible = true;
    });
    widget.onVolumeChanged(volume);
  }

  void _handlePanEnd(DragEndDetails details) {
    if (_mode == _AndroidPlayerGestureMode.seek && _feedbackVisible) {
      unawaited(widget.player.seek(_seekPosition));
    }
    _scheduleFeedbackHide();
  }

  void _handlePanCancel() {
    _scheduleFeedbackHide();
  }

  void _scheduleFeedbackHide() {
    _feedbackTimer?.cancel();
    _feedbackTimer = Timer(const Duration(milliseconds: 450), () {
      if (mounted) setState(() => _feedbackVisible = false);
    });
  }

  @override
  void dispose() {
    _feedbackTimer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: widget.onTap,
      onPanStart: _handlePanStart,
      onPanUpdate: _handlePanUpdate,
      onPanEnd: _handlePanEnd,
      onPanCancel: _handlePanCancel,
      child: Stack(
        fit: StackFit.expand,
        children: [
          widget.child,
          IgnorePointer(
            child: AnimatedOpacity(
              opacity: _feedbackVisible ? 1 : 0,
              duration: const Duration(milliseconds: 120),
              child: Center(child: _buildFeedback()),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildFeedback() {
    final mode = _mode;
    final IconData icon;
    final String text;
    switch (mode) {
      case _AndroidPlayerGestureMode.seek:
        icon = _seekPosition >= _startPosition
            ? Icons.fast_forward_rounded
            : Icons.fast_rewind_rounded;
        text =
            '${_formatDuration(_seekPosition)} / '
            '${_formatDuration(widget.player.state.duration)}';
        break;
      case _AndroidPlayerGestureMode.brightness:
        icon = Icons.brightness_6_rounded;
        text = '${_displayValue.round()}%';
        break;
      case _AndroidPlayerGestureMode.volume:
        icon = _displayValue <= 0
            ? Icons.volume_off_rounded
            : Icons.volume_up_rounded;
        text = '${_displayValue.round()}%';
        break;
      case _AndroidPlayerGestureMode.pending:
      case null:
        icon = Icons.touch_app_rounded;
        text = '';
        break;
    }

    return Container(
      constraints: const BoxConstraints(minWidth: 116, minHeight: 88),
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      decoration: BoxDecoration(
        color: const Color(0xCC000000),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, color: Colors.white, size: 32),
          const SizedBox(height: 8),
          Text(
            text,
            maxLines: 1,
            style: const TextStyle(color: Colors.white, fontSize: 14),
          ),
        ],
      ),
    );
  }

  String _formatDuration(Duration value) {
    final hours = value.inHours;
    final minutes = value.inMinutes.remainder(60).toString().padLeft(2, '0');
    final seconds = value.inSeconds.remainder(60).toString().padLeft(2, '0');
    return hours > 0 ? '$hours:$minutes:$seconds' : '$minutes:$seconds';
  }
}

class _PlayerLoadingIndicator extends StatelessWidget {
  final String statusText;
  final ValueListenable<double?> networkSpeed;

  const _PlayerLoadingIndicator({
    required this.statusText,
    required this.networkSpeed,
  });

  @override
  Widget build(BuildContext context) {
    // 只有这块文字随网速刷新，播放器页面自身不再因为速率变化重建。
    return ValueListenableBuilder<double?>(
      valueListenable: networkSpeed,
      builder: (context, speed, _) => _buildContent(speed),
    );
  }

  Widget _buildContent(double? bytesPerSecond) {
    final speedText = _formatNetworkSpeed(bytesPerSecond);
    return Semantics(
      container: true,
      liveRegion: true,
      label: '$statusText，当前网速 $speedText',
      child: ExcludeSemantics(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const SizedBox(
              width: 32,
              height: 32,
              child: CircularProgressIndicator(
                strokeWidth: 2.5,
                color: Colors.white,
              ),
            ),
            const SizedBox(height: 14),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
              decoration: BoxDecoration(
                color: const Color(0xA6000000),
                borderRadius: BorderRadius.circular(4),
                border: Border.all(color: Colors.white12),
              ),
              child: Text(
                '$statusText  ·  $speedText',
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 13,
                  fontWeight: FontWeight.w500,
                  shadows: [Shadow(color: Colors.black87, blurRadius: 6)],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  // 使用二进制进位并控制小数位，兼顾低速可读性与高速数值稳定性。
  String _formatNetworkSpeed(double? bytesPerSecond) {
    if (bytesPerSecond == null) return '-- KB/s';
    if (bytesPerSecond <= 0) return '0 KB/s';

    const kilobyte = 1024.0;
    const megabyte = kilobyte * 1024;
    const gigabyte = megabyte * 1024;
    if (bytesPerSecond >= gigabyte) {
      return '${(bytesPerSecond / gigabyte).toStringAsFixed(1)} GB/s';
    }
    if (bytesPerSecond >= megabyte) {
      final speed = bytesPerSecond / megabyte;
      return '${speed.toStringAsFixed(speed < 10 ? 1 : 0)} MB/s';
    }
    final speed = bytesPerSecond / kilobyte;
    return '${speed.toStringAsFixed(speed < 10 ? 1 : 0)} KB/s';
  }
}

class _VolumeControl extends StatefulWidget {
  final double volume;
  final bool muted;
  final bool compact;
  final VoidCallback onToggleMute;
  final ValueChanged<double> onVolumeChanged;

  const _VolumeControl({
    super.key,
    required this.volume,
    required this.muted,
    required this.compact,
    required this.onToggleMute,
    required this.onVolumeChanged,
  });

  @override
  State<_VolumeControl> createState() => _VolumeControlState();
}

class _VolumeControlState extends State<_VolumeControl> {
  final LayerLink _volumeLayerLink = LayerLink();
  OverlayEntry? _volumeOverlayEntry;
  Timer? _hideTimer;
  bool _overlayRefreshScheduled = false;
  bool _pointerInsideVolumeArea = false;

  IconData get _volumeIcon {
    if (widget.muted || widget.volume <= 0) return Icons.volume_off_rounded;
    if (widget.volume < 50) return Icons.volume_down_rounded;
    return Icons.volume_up_rounded;
  }

  void _showVolumeSlider() {
    _hideTimer?.cancel();
    if (_volumeOverlayEntry != null) return;

    // 使用普通 OverlayEntry 避免全屏切换期间 OverlayPortal 缓存旧窗口尺寸。
    final entry = OverlayEntry(builder: _buildVolumeOverlay);
    _volumeOverlayEntry = entry;
    Overlay.of(context).insert(entry);
  }

  void showForKeyboardAdjustment() {
    _showVolumeSlider();
    _hideTimer?.cancel();
    // 连续按上下键时重新计时，最后一次操作后为用户保留足够的读数时间。
    _hideTimer = Timer(const Duration(milliseconds: 1200), () {
      if (mounted && !_pointerInsideVolumeArea) _hideVolumeSlider();
    });
  }

  void _handlePointerEnter() {
    _pointerInsideVolumeArea = true;
    _showVolumeSlider();
  }

  void _handlePointerExit() {
    _pointerInsideVolumeArea = false;
    _scheduleHideVolumeSlider();
  }

  void _scheduleHideVolumeSlider() {
    _hideTimer?.cancel();
    // 给鼠标从按钮移动到上方浮层预留少量时间，避免经过间隙时闪退。
    _hideTimer = Timer(const Duration(milliseconds: 160), () {
      if (mounted) _hideVolumeSlider();
    });
  }

  void _hideVolumeSlider() {
    final entry = _volumeOverlayEntry;
    if (entry == null) return;
    _volumeOverlayEntry = null;
    entry.remove();
    entry.dispose();
  }

  void _scheduleVolumeOverlayRefresh() {
    if (_overlayRefreshScheduled || _volumeOverlayEntry == null) return;
    _overlayRefreshScheduled = true;
    // didUpdateWidget 位于 build 阶段，延迟刷新可避免此时直接标记 Overlay 为脏。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _overlayRefreshScheduled = false;
      final entry = _volumeOverlayEntry;
      if (!mounted || entry == null) return;
      entry.markNeedsBuild();
    });
  }

  @override
  void didUpdateWidget(covariant _VolumeControl oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 音量或紧凑布局变化时，同步刷新独立 Overlay 中的滑条内容。
    _scheduleVolumeOverlayRefresh();
  }

  @override
  void dispose() {
    _hideTimer?.cancel();
    _hideVolumeSlider();
    super.dispose();
  }

  Widget _buildVolumeOverlay(BuildContext context) {
    final popupHeight = widget.compact ? 116.0 : 132.0;
    final volumeValue = (widget.muted ? 0.0 : widget.volume)
        .clamp(0.0, 100.0)
        .toDouble();
    return UnconstrainedBox(
      alignment: Alignment.topLeft,
      // 解除 Overlay 的全屏紧约束，让音量浮层保持自身尺寸。
      child: CompositedTransformFollower(
        link: _volumeLayerLink,
        showWhenUnlinked: false,
        targetAnchor: Alignment.topCenter,
        followerAnchor: Alignment.bottomCenter,
        offset: const Offset(0, -4),
        child: MouseRegion(
          onEnter: (_) => _handlePointerEnter(),
          onExit: (_) => _handlePointerExit(),
          child: Material(
            color: Colors.transparent,
            child: Container(
              width: 44,
              height: popupHeight,
              padding: const EdgeInsets.symmetric(vertical: 8),
              decoration: BoxDecoration(
                color: const Color(0xEB111111),
                borderRadius: BorderRadius.circular(22),
                border: Border.all(color: Colors.white12),
                boxShadow: const [
                  BoxShadow(
                    color: Colors.black54,
                    blurRadius: 16,
                    offset: Offset(0, 6),
                  ),
                ],
              ),
              // 旋转横向 Slider，使音量从下到上递增并保留原生拖动手感。
              child: RotatedBox(
                quarterTurns: 3,
                child: SliderTheme(
                  data: SliderTheme.of(context).copyWith(
                    trackHeight: 2.5,
                    activeTrackColor: Colors.white,
                    inactiveTrackColor: Colors.white24,
                    thumbColor: Colors.white,
                    thumbShape: const RoundSliderThumbShape(
                      enabledThumbRadius: 4.5,
                      elevation: 0,
                      pressedElevation: 0,
                    ),
                    overlayShape: SliderComponentShape.noOverlay,
                  ),
                  child: Slider(
                    value: volumeValue,
                    max: 100,
                    onChanged: widget.onVolumeChanged,
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return CompositedTransformTarget(
      link: _volumeLayerLink,
      child: MouseRegion(
        onEnter: (_) => _handlePointerEnter(),
        onExit: (_) => _handlePointerExit(),
        child: Semantics(
          button: true,
          label: widget.muted ? '取消静音' : '静音',
          child: IconButton(
            color: Colors.white,
            padding: EdgeInsets.zero,
            visualDensity: VisualDensity.compact,
            constraints: BoxConstraints.tightFor(
              width: widget.compact ? 32 : 40,
              height: widget.compact ? 36 : 40,
            ),
            iconSize: widget.compact ? 20 : 24,
            onPressed: widget.onToggleMute,
            icon: Icon(_volumeIcon),
          ),
        ),
      ),
    );
  }
}

class _PreviewTimelineBar extends StatefulWidget {
  final Duration position;
  final Duration duration;
  final ValueChanged<Duration> onSeek;
  final _ThumbnailPreviewController thumbnailController;

  const _PreviewTimelineBar({
    required this.position,
    required this.duration,
    required this.onSeek,
    required this.thumbnailController,
  });

  @override
  State<_PreviewTimelineBar> createState() => _PreviewTimelineBarState();
}

class _PreviewTimelineBarState extends State<_PreviewTimelineBar> {
  // 无涟漪的小尺寸滑块只需为圆点半径预留空间，使轨道接近铺满窗口。
  static const _sliderHorizontalInset = 4.5;

  bool _previewVisible = false;
  double _previewRatio = 0;
  int _activeFrameIndex = -1;
  Uint8List? _activeFrameBytes;
  late int _controllerRevision;
  // 拖动期间只更新预览图与滑块位置，松手后才真正跳转；否则播放器会在拖动过程中
  // 反复 seek 并重新加载，画面与音频跟随手指不断跳变。
  double? _dragValue;
  // 松手后播放器位置尚未追上目标前，滑块继续显示目标位置，避免回跳一帧旧进度。
  Duration? _pendingSeek;
  Timer? _pendingSeekTimer;

  // 拖动中或跳转落地前的临时显示位置（毫秒），为空时跟随真实播放进度。
  double? get _pendingMilliseconds =>
      _dragValue ?? _pendingSeek?.inMilliseconds.toDouble();

  // Web 与桌面端使用 hover，移动端继续由 Slider 的拖动回调触发预览。
  bool get _supportsHoverPreview {
    if (kIsWeb) return true;
    return defaultTargetPlatform == TargetPlatform.windows ||
        defaultTargetPlatform == TargetPlatform.macOS ||
        defaultTargetPlatform == TargetPlatform.linux;
  }

  @override
  void initState() {
    super.initState();
    _controllerRevision = widget.thumbnailController.revision;
  }

  @override
  void didUpdateWidget(covariant _PreviewTimelineBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_controllerRevision != widget.thumbnailController.revision) {
      _controllerRevision = widget.thumbnailController.revision;
      _previewVisible = false;
      _activeFrameIndex = -1;
      _activeFrameBytes = null;
    }
    _synchronizePendingSeek();
  }

  // 播放器位置追上目标位置后结束临时显示值，滑块重新跟随真实播放进度。
  void _synchronizePendingSeek() {
    final pending = _pendingSeek;
    if (pending == null) return;
    if ((widget.position - pending).abs() > const Duration(seconds: 1)) return;
    // didUpdateWidget 之后紧接 build，这里只重置字段即可，无需再调用 setState。
    _pendingSeekTimer?.cancel();
    _pendingSeekTimer = null;
    _pendingSeek = null;
    _dragValue = null;
  }

  // 松手时提交跳转：先记住目标位置，等播放器位置事件到达后再恢复跟随。
  void _commitSeek(Duration target) {
    _pendingSeek = target;
    _dragValue = target.inMilliseconds.toDouble();
    _pendingSeekTimer?.cancel();
    // 兜底：seek 未产生可识别的位置事件时，短暂等待后恢复跟随真实进度。
    _pendingSeekTimer = Timer(const Duration(seconds: 1), () {
      if (!mounted || _pendingSeek == null) return;
      setState(() {
        _pendingSeek = null;
        _dragValue = null;
      });
    });
    widget.onSeek(target);
  }

  void _showPreview(double ratio) {
    if (!widget.thumbnailController.isAvailable ||
        widget.duration <= Duration.zero) {
      return;
    }

    final safeRatio = ratio.clamp(0.0, 1.0).toDouble();
    final previewPosition = Duration(
      milliseconds: (widget.duration.inMilliseconds * safeRatio).round(),
    );
    final preview = widget.thumbnailController.getThumbnailAt(previewPosition);
    if (preview == null) return;

    setState(() {
      _previewVisible = true;
      _previewRatio = safeRatio;
      _activeFrameIndex = preview.index;
      _activeFrameBytes = preview.imageBytes;
    });
  }

  void _hidePreview() {
    if (_previewVisible) setState(() => _previewVisible = false);
  }

  @override
  void dispose() {
    _pendingSeekTimer?.cancel();
    super.dispose();
  }

  double _pointerRatio(double localX, double width) {
    final inset = width > _sliderHorizontalInset * 2
        ? _sliderHorizontalInset
        : 0.0;
    final trackWidth = math.max(1.0, width - inset * 2);
    return ((localX - inset) / trackWidth).clamp(0.0, 1.0).toDouble();
  }

  double _previewLeft(double width, double previewWidth) {
    final inset = width > _sliderHorizontalInset * 2
        ? _sliderHorizontalInset
        : 0.0;
    final trackWidth = math.max(0.0, width - inset * 2);
    final center = inset + trackWidth * _previewRatio;
    return (center - previewWidth / 2)
        .clamp(0.0, math.max(0.0, width - previewWidth))
        .toDouble();
  }

  @override
  Widget build(BuildContext context) {
    final max = widget.duration.inMilliseconds
        .toDouble()
        .clamp(1, double.infinity)
        .toDouble();
    // 拖动与跳转落地期间使用临时位置，其余时间跟随真实播放进度。
    final current =
        (_pendingMilliseconds ?? widget.position.inMilliseconds.toDouble())
            .clamp(0, max)
            .toDouble();
    return SizedBox(
      height: 34,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final width = constraints.maxWidth;
          final previewWidth = math.min(220.0, width);
          final previewPosition = Duration(
            milliseconds: (widget.duration.inMilliseconds * _previewRatio)
                .round(),
          );
          return MouseRegion(
            onHover: _supportsHoverPreview
                ? (event) =>
                      _showPreview(_pointerRatio(event.localPosition.dx, width))
                : null,
            onExit: _supportsHoverPreview ? (_) => _hidePreview() : null,
            child: Stack(
              clipBehavior: Clip.none,
              alignment: Alignment.center,
              children: [
                SliderTheme(
                  data: SliderTheme.of(context).copyWith(
                    // 细轨道、小圆点和低对比未播放区，保持克制的桌面播放器观感。
                    trackHeight: 2.5,
                    activeTrackColor: Colors.white,
                    inactiveTrackColor: Colors.white30,
                    disabledActiveTrackColor: Colors.white38,
                    disabledInactiveTrackColor: Colors.white12,
                    thumbColor: Colors.white,
                    thumbShape: const RoundSliderThumbShape(
                      enabledThumbRadius: 4.5,
                      disabledThumbRadius: 0,
                      elevation: 0,
                      pressedElevation: 0,
                    ),
                    overlayShape: SliderComponentShape.noOverlay,
                  ),
                  child: Slider(
                    value: current,
                    max: max,
                    onChangeStart: widget.duration > Duration.zero
                        ? (value) => _showPreview(value / max)
                        : null,
                    // 按住拖动时只滚动预览图并移动滑块，正在播放的画面保持原进度。
                    onChanged: widget.duration > Duration.zero
                        ? (value) {
                            if (_dragValue != value) {
                              setState(() => _dragValue = value);
                            }
                            _showPreview(value / max);
                          }
                        : null,
                    // 松手后才按最终落点跳转，播放器只 seek 一次。
                    onChangeEnd: widget.duration > Duration.zero
                        ? (value) {
                            _hidePreview();
                            _commitSeek(Duration(milliseconds: value.round()));
                          }
                        : null,
                  ),
                ),
                if (_previewVisible &&
                    _activeFrameBytes != null &&
                    previewWidth > 0)
                  Positioned(
                    left: _previewLeft(width, previewWidth),
                    bottom: 38,
                    child: IgnorePointer(
                      child: _ProgressPreview(
                        width: previewWidth,
                        imageBytes: _activeFrameBytes!,
                        timeText: _formatDuration(previewPosition),
                        frameIndex: _activeFrameIndex,
                      ),
                    ),
                  ),
              ],
            ),
          );
        },
      ),
    );
  }

  String _formatDuration(Duration value) {
    final hours = value.inHours;
    final minutes = value.inMinutes.remainder(60).toString().padLeft(2, '0');
    final seconds = value.inSeconds.remainder(60).toString().padLeft(2, '0');
    return hours > 0 ? '$hours:$minutes:$seconds' : '$minutes:$seconds';
  }
}

class _ProgressPreview extends StatelessWidget {
  final double width;
  final Uint8List imageBytes;
  final String timeText;
  final int frameIndex;

  const _ProgressPreview({
    required this.width,
    required this.imageBytes,
    required this.timeText,
    required this.frameIndex,
  });

  @override
  Widget build(BuildContext context) => Container(
    width: width,
    decoration: BoxDecoration(
      color: const Color(0xE6000000),
      borderRadius: BorderRadius.circular(6),
      border: Border.all(color: Colors.white24),
      boxShadow: const [
        BoxShadow(color: Colors.black54, blurRadius: 18, offset: Offset(0, 8)),
      ],
    ),
    child: ClipRRect(
      borderRadius: BorderRadius.circular(5),
      child: Stack(
        alignment: Alignment.bottomCenter,
        children: [
          AspectRatio(
            aspectRatio: 16 / 9,
            child: Image.memory(
              imageBytes,
              key: ValueKey(frameIndex),
              fit: BoxFit.cover,
              gaplessPlayback: true,
              errorBuilder: (_, _, _) => const ColoredBox(
                color: Color(0xFF111111),
                child: Center(
                  child: Icon(
                    Icons.broken_image_outlined,
                    color: Colors.white38,
                  ),
                ),
              ),
            ),
          ),
          Positioned(
            left: 0,
            right: 0,
            bottom: 0,
            child: Container(
              padding: const EdgeInsets.fromLTRB(8, 24, 8, 8),
              decoration: const BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [Colors.transparent, Colors.black87],
                ),
              ),
              child: Text(
                timeText,
                textAlign: TextAlign.center,
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 14,
                  fontWeight: FontWeight.w500,
                ),
              ),
            ),
          ),
        ],
      ),
    ),
  );
}

class _PlayerMessage extends StatelessWidget {
  final IconData icon;
  final String text;

  const _PlayerMessage({required this.icon, required this.text});

  @override
  Widget build(BuildContext context) => Column(
    mainAxisSize: MainAxisSize.min,
    children: [
      Icon(icon, color: Colors.white54, size: 48),
      const SizedBox(height: 12),
      Text(text, style: const TextStyle(color: Colors.white70)),
    ],
  );
}
