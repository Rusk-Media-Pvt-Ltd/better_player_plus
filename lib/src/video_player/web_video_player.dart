import 'dart:async';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:math' as math;
import 'dart:ui_web' as ui_web;

import 'package:better_player_plus/src/configuration/better_player_buffering_configuration.dart';
import 'package:better_player_plus/src/video_player/video_player_platform_interface.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_web_plugins/flutter_web_plugins.dart';
import 'package:web/web.dart' as web;

/// Browser playback: one `<video>` element per player, HLS through hls.js
/// (loaded by the host page) unless the browser plays HLS natively (Safari).
class BetterPlayerWeb extends VideoPlayerPlatform {
  static void registerWith(Registrar registrar) {
    VideoPlayerPlatform.instance = BetterPlayerWeb();
  }

  final Map<int, _WebPlayer> _players = {};
  int _nextId = 1;

  @override
  Future<void> init() async {
    for (final player in _players.values) {
      player.dispose();
    }
    _players.clear();
  }

  @override
  Future<int?> create({BetterPlayerBufferingConfiguration? bufferingConfiguration}) async {
    final id = _nextId++;
    final player = _WebPlayer(id);
    ui_web.platformViewRegistry.registerViewFactory(_viewType(id), (int _) => player.newHost());
    _players[id] = player;
    return id;
  }

  @override
  Future<void> dispose(int? textureId) async => _players.remove(textureId)?.dispose();

  @override
  Future<void> setDataSource(int? textureId, DataSource dataSource) async {
    final uri = dataSource.uri;
    if (dataSource.sourceType != DataSourceType.network || uri == null) {
      throw PlatformException(code: 'unsupported', message: 'Web playback supports network sources only');
    }
    _player(textureId)?.load(
      uri,
      key: dataSource.key,
      isHls: dataSource.formatHint == VideoFormat.hls || uri.contains('.m3u8'),
    );
  }

  @override
  Stream<VideoEvent> videoEventsFor(int? textureId) => _player(textureId)?.events ?? const Stream.empty();

  @override
  Future<void> setLooping(int? textureId, bool looping) async => _player(textureId)?.element.loop = looping;

  @override
  Future<void> play(int? textureId) async => _player(textureId)?.play();

  @override
  Future<void> pause(int? textureId) async => _player(textureId)?.pause();

  @override
  Future<void> setVolume(int? textureId, double volume) async {
    final element = _player(textureId)?.element;
    if (element == null) {
      return;
    }
    element
      ..volume = volume.clamp(0.0, 1.0)
      ..muted = volume == 0;
  }

  @override
  Future<void> setSpeed(int? textureId, double speed) async => _player(textureId)?.element.playbackRate = speed;

  @override
  Future<void> seekTo(int? textureId, Duration? position) async {
    if (position == null) {
      return;
    }
    _player(textureId)?.element.currentTime = position.inMilliseconds / 1000;
  }

  @override
  Future<Duration> getPosition(int? textureId) async {
    final seconds = _player(textureId)?.element.currentTime ?? 0;
    return Duration(milliseconds: (seconds * 1000).round());
  }

  @override
  Future<DateTime?> getAbsolutePosition(int? textureId) async => null;

  @override
  Future<void> setTrackParameters(int? textureId, int? width, int? height, int? bitrate) async {}

  @override
  Future<void> setBufferTargets(int? textureId, int minBufferMs, int maxBufferMs) async {}

  @override
  Future<String?> getDiagnostics(int? textureId) async => null;

  @override
  Future<void> preCache(DataSource dataSource, int preCacheSize) async {}

  @override
  Future<void> stopPreCache(String url, String? cacheKey) async {}

  @override
  Future<void> enablePictureInPicture(int? textureId, double? top, double? left, double? width, double? height) async {}

  @override
  Future<void> disablePictureInPicture(int? textureId) async {}

  @override
  Future<bool?> isPictureInPictureEnabled(int? textureId) async => false;

  @override
  Future<void> setAudioTrack(int? textureId, String? name, int? index) async {}

  @override
  Future<void> setMixWithOthers(int? textureId, bool mixWithOthers) async {}

  @override
  Future<void> clearCache() async {}

  @override
  // Keyed by player: a PlatformViewLink creates its view once per element, so
  // without the key a controller swapping in a new player keeps the old,
  // disposed <video> on screen while the new one plays detached.
  Widget buildView(int? textureId) =>
      HtmlElementView(key: ValueKey<int?>(textureId), viewType: _viewType(textureId));

  _WebPlayer? _player(int? id) => _players[id];

  static String _viewType(int? id) => 'better_player_web_$id';
}

class _WebPlayer {
  _WebPlayer(int id)
      : element = web.HTMLVideoElement()
          ..id = 'better_player_web_$id'
          ..playsInline = true
          ..autoplay = false
          ..controls = false
          // Block, not the default inline: Flutter sizes a platform view 1x1
          // and scales it up, and an inline <video> sits on the host's text
          // baseline — ~13px down in WebKit, which the scale turns into
          // thousands of pixels off screen (black video on iPhone).
          ..style.display = 'block'
          ..style.width = '100%'
          ..style.height = '100%'
          ..style.border = 'none'
          ..style.objectFit = 'contain'
          ..style.pointerEvents = 'none' {
    _listen('loadedmetadata', (_) => _maybeInitialized(requireSize: true));
    // WebKit with hls.js (iPhone) reports the frame size only after
    // `loadedmetadata`; `resize` brings it.
    _listen('resize', (_) => _maybeInitialized(requireSize: true));
    _listen('ended', (_) {
      _wantsPlaying = false;
      _emit(VideoEventType.completed);
    });
    _listen('pause', (_) => _resumeAfterRelocation());
    _listen('waiting', (_) => _emit(VideoEventType.bufferingStart));
    _listen('playing', (_) => _emit(VideoEventType.bufferingEnd));
    _listen('canplay', (_) {
      // A stream with no picture (audio only) never gets a size.
      _maybeInitialized(requireSize: false);
      _emit(VideoEventType.bufferingEnd);
    });
    _listen('progress', (_) => _onProgress());
    // WebKit fires no `progress` for MSE (hls.js) media: buffered ranges reach
    // the app only this way there, and the pool's warm-up of the neighbouring
    // videos waits on them.
    _listen('timeupdate', (_) => _onProgress(onlyIfGrown: true));
    _listen('error', (_) => _onError(element.error?.message ?? 'Media error ${element.error?.code}'));
  }

  final web.HTMLVideoElement element;

  /// One container per platform view built for this player. Two screens can
  /// show the same player at once (a page and a hidden copy of its player,
  /// a feed under a pushed route); a <video> can sit in one place only, so it
  /// lives in whichever container Flutter is painting — see [_placeElement].
  final List<web.HTMLDivElement> _hosts = [];

  /// Containers that have been in the page; one that has left it again
  /// belongs to a disposed view.
  final Set<web.HTMLDivElement> _attachedHosts = {};
  int? _placeFrame;

  final StreamController<VideoEvent> _events = StreamController<VideoEvent>.broadcast();
  final List<(String, JSFunction)> _listeners = [];
  _Hls? _hls;
  bool _initialized = false;
  bool _disposed = false;
  String _key = '';

  /// What the app last asked for. The element's own `paused` is not that: a
  /// controller shared by two screens (a feed under a pushed player) gets one
  /// platform view per screen, the single <video> moves into the newest one,
  /// and the browser pauses a media element whenever it leaves the document.
  bool _wantsPlaying = false;

  Stream<VideoEvent> get events => _events.stream;

  void load(String uri, {required String key, required bool isHls}) {
    _key = key;
    _detachHls();
    _initialized = false;
    final generation = ++_loadGeneration;
    // The page may fetch hls.js after its first frame (off the boot path);
    // a load that arrives before it lands waits for it.
    final script = isHls && !_Hls.available ? _hlsScriptReady() : null;
    if (script == null) {
      _load(uri, isHls: isHls);
      return;
    }
    script.then((_) {
      if (!_disposed && generation == _loadGeneration) {
        _load(uri, isHls: isHls);
      }
    });
  }

  int _loadGeneration = 0;

  // The broadband start (below) would open a 3G session on a 720p segment that
  // takes seconds; where the browser measures the link (Chromium), start from
  // that instead.
  static int _startEstimate() {
    const broadband = 5000000;
    final connection = web.window.navigator.getProperty<JSObject?>('connection'.toJS);
    final downlink = connection?.getProperty<JSNumber?>('downlink'.toJS)?.toDartDouble;
    if (downlink == null || downlink <= 0) {
      return broadband;
    }
    return (downlink * 1000000 * 0.8).round().clamp(300000, broadband);
  }

  /// Index of the smallest rung whose long side covers the screen's long side
  /// in CSS px (720p on a phone, 1080p on a laptop); -1 leaves ABR uncapped.
  static int _screenCap(List<_HlsLevel> levels) {
    final screen = web.window.screen;
    final need = math.max(screen.width, screen.height);
    var cap = -1;
    var capSide = 1 << 30;
    for (var i = 0; i < levels.length; i++) {
      final side = math.max(levels[i].width, levels[i].height);
      if (side >= need && side < capSide) {
        cap = i;
        capSide = side;
      }
    }
    return cap;
  }

  static Future<void>? _hlsScriptReady() {
    final ready = globalContext['alrightHlsReady'];
    return ready.isA<JSPromise>() ? (ready! as JSPromise).toDart : null;
  }

  void _load(String uri, {required bool isHls}) {
    // Warmed before any view exists: give it a place in the document now.
    if (!element.isConnected) {
      _parkingLot.append(element);
    }
    // hls.js wherever MSE exists, iOS included: there each native HLS element
    // is its own AVPlayer, and the pool's preloaded ones made iOS drop media.
    // Chrome now also claims native HLS, without the start-level control.
    final useHlsJs = isHls && _Hls.available && _Hls.isSupported();
    if (isHls && !useHlsJs && element.canPlayType('application/vnd.apple.mpegurl').isEmpty) {
      _onError('HLS is not supported in this browser');
      return;
    }
    if (useHlsJs) {
      // CSS size, not device pixels: a 3x phone otherwise caps at 1080p for a
      // 430 px wide player. Buffers both ways are bounded: several pooled
      // players buffer at once, and an iPhone pays for it in GC pauses.
      final hls = _Hls(_HlsConfig(
        capLevelToPlayerSize: true,
        ignoreDevicePixelRatio: true,
        backBufferLength: 10,
        maxBufferLength: 20,
        maxMaxBufferLength: 30,
        abrEwmaDefaultEstimate: _startEstimate(),
      ));
      hls
        // The player-size cap does nothing for a preloading player not laid
        // out yet, so those fetched 1080p on phones; the screen bounds all.
        ..on('hlsManifestParsed', ((JSAny _, _HlsManifestData data) {
          hls.autoLevelCapping = _screenCap(data.levels.toDart);
        }).toJS)
        ..on('hlsError', ((JSAny _, _HlsErrorData data) {
          if (data.fatal) {
            _onError('HLS ${data.type}: ${data.details}');
          }
        }).toJS)
        ..loadSource(uri)
        ..attachMedia(element);
      _hls = hls;
    } else {
      element.src = uri;
    }
  }

  /// A new container for a platform view of this player.
  web.HTMLDivElement newHost() {
    final host = web.HTMLDivElement()
      ..style.width = '100%'
      ..style.height = '100%';
    _hosts.add(host);
    _placeElement();
    return host;
  }

  // Flutter keeps every platform view's element in the page but slots only the
  // ones it paints this frame: a container whose view has an assigned slot is
  // on screen. The <video> follows the newest such container, checked each
  // frame while the player lives; containers of disposed views leave the page
  // and are dropped.
  void _placeElement() {
    _placeFrame = null;
    if (_disposed) {
      return;
    }
    for (final host in _hosts) {
      if (host.isConnected) {
        _attachedHosts.add(host);
      }
    }
    _hosts.removeWhere((h) => !h.isConnected && _attachedHosts.remove(h));
    web.HTMLDivElement? target;
    for (final host in _hosts.reversed) {
      if (host.isConnected && host.parentElement?.assignedSlot != null) {
        target = host;
        break;
      }
    }
    if (target != null && element.parentElement != target) {
      target.append(element);
      // A play() asked for while parked starts now that it is on screen.
      _resumeAfterRelocation();
    } else if (target == null && !element.isConnected) {
      _parkingLot.append(element);
    }
    _placeFrame = web.window.requestAnimationFrame(((JSNumber _) => _placeElement()).toJS);
  }

  // A player with no view on screen yet (the pool's warm next/previous) waits
  // here, in the document: WebKit opens no MediaSource for a detached <video>,
  // so on iPhone the warm-up buffered nothing and every swipe started cold.
  static web.HTMLDivElement get _parkingLot {
    final lot = _lot ??= web.HTMLDivElement()
      ..setAttribute('aria-hidden', 'true')
      ..style.position = 'fixed'
      ..style.left = '0'
      ..style.top = '0'
      ..style.width = '1px'
      ..style.height = '1px'
      ..style.overflow = 'hidden'
      ..style.opacity = '0'
      ..style.pointerEvents = 'none';
    if (!lot.isConnected) {
      web.document.body?.append(lot);
    }
    return lot;
  }

  static web.HTMLDivElement? _lot;

  void pause() {
    _wantsPlaying = false;
    element.pause();
  }

  // Resumes once the element is back in the document; a pause the app asked
  // for, or the end of the stream, clears [_wantsPlaying] first.
  void _resumeAfterRelocation() {
    if (_disposed || !_wantsPlaying || element.ended || !element.paused || _isParked) {
      return;
    }
    if (!element.isConnected) {
      web.window.requestAnimationFrame(((JSNumber _) => _resumeAfterRelocation()).toJS);
      return;
    }
    unawaited(play().catchError((Object _) {}));
  }

  // iOS pauses a playing video that is not visible; playing one from the
  // parking lot made the resume-on-pause path re-issue play(), which blocks
  // the main thread ~1 s on iPhone. It plays once it reaches its view.
  bool get _isParked => element.parentElement == _lot;

  Future<void> play() async {
    _wantsPlaying = true;
    if (_isParked) {
      return;
    }
    try {
      await element.play().toDart;
    } catch (e) {
      final error = e as JSObject?;
      final name = error != null && error.isA<web.DOMException>() ? (error as web.DOMException).name : null;
      // A pause() that lands while play() is still pending rejects it; that is
      // the app changing its mind, not a failure.
      if (name == 'AbortError') {
        return;
      }
      if (name != 'NotAllowedError') {
        rethrow;
      }
      // Browsers block unmuted autoplay without a user gesture; muted playback
      // is always allowed. Only if the app still wants it: a pause that
      // arrived meanwhile (an ad break starting) must not be overridden.
      if (!_wantsPlaying || _disposed) {
        return;
      }
      element.muted = true;
      await element.play().toDart;
    }
  }

  void dispose() {
    _disposed = true;
    _wantsPlaying = false;
    final frame = _placeFrame;
    if (frame != null) {
      web.window.cancelAnimationFrame(frame);
    }
    _hosts.clear();
    _attachedHosts.clear();
    _detachHls();
    element.pause();
    for (final (type, fn) in _listeners) {
      element.removeEventListener(type, fn);
    }
    _listeners.clear();
    element
      ..removeAttribute('src')
      ..load()
      ..remove();
    _events.close();
  }

  /// Reports the player ready once, with the frame size the layout fits the
  /// video by: a size of 0 would lay the video out in a 1x1 square (black
  /// side bars instead of filling the card). [requireSize]: wait for the
  /// size; false (on `canplay`) gives up waiting.
  void _maybeInitialized({required bool requireSize}) {
    if (_initialized) {
      return;
    }
    if (requireSize && (element.videoWidth == 0 || element.videoHeight == 0)) {
      return;
    }
    _initialized = true;
    final seconds = element.duration;
    _events.add(VideoEvent(
      eventType: VideoEventType.initialized,
      key: _key,
      duration: Duration(milliseconds: seconds.isFinite ? (seconds * 1000).round() : 0),
      size: Size(element.videoWidth.toDouble(), element.videoHeight.toDouble()),
    ));
  }

  double _reportedBufferEnd = -1;

  void _onProgress({bool onlyIfGrown = false}) {
    final ranges = element.buffered;
    final end = ranges.length == 0 ? 0.0 : ranges.end(ranges.length - 1);
    if (_events.isClosed || (onlyIfGrown && end == _reportedBufferEnd)) {
      return;
    }
    _reportedBufferEnd = end;
    _events.add(VideoEvent(
      eventType: VideoEventType.bufferingUpdate,
      key: _key,
      buffered: [
        for (var i = 0; i < ranges.length; i++)
          DurationRange(
            Duration(milliseconds: (ranges.start(i) * 1000).round()),
            Duration(milliseconds: (ranges.end(i) * 1000).round()),
          ),
      ],
    ));
  }

  void _onError(String message) {
    if (_events.isClosed) {
      return;
    }
    _events.addError(PlatformException(code: 'VideoError', message: message));
  }

  void _emit(VideoEventType type) {
    if (!_events.isClosed) {
      _events.add(VideoEvent(eventType: type, key: _key));
    }
  }

  void _listen(String type, void Function(web.Event) handler) {
    final fn = handler.toJS;
    element.addEventListener(type, fn);
    _listeners.add((type, fn));
  }

  void _detachHls() {
    _hls?.destroy();
    _hls = null;
  }
}

@JS('Hls')
extension type _Hls._(JSObject _) implements JSObject {
  external _Hls([_HlsConfig? config]);

  static bool get available => globalContext.has('Hls');

  external static bool isSupported();
  external void loadSource(String url);
  external void attachMedia(web.HTMLMediaElement media);
  external void destroy();
  external void on(String event, JSFunction callback);
  external int get autoLevelCapping;
  external set autoLevelCapping(int index);
}

// hls.js starts every stream from its 500 kbps default estimate, i.e. the
// lowest rung, and climbs only after several segments, so short vertical clips
// play out blurry. Start from a broadband estimate and let the element's
// rendered size cap the rung instead.
extension type _HlsConfig._(JSObject _) implements JSObject {
  external factory _HlsConfig({
    bool capLevelToPlayerSize,
    bool ignoreDevicePixelRatio,
    int backBufferLength,
    int maxBufferLength,
    int maxMaxBufferLength,
    int abrEwmaDefaultEstimate,
  });
}

extension type _HlsManifestData._(JSObject _) implements JSObject {
  external JSArray<_HlsLevel> get levels;
}

extension type _HlsLevel._(JSObject _) implements JSObject {
  external int get width;
  external int get height;
}

extension type _HlsErrorData._(JSObject _) implements JSObject {
  external bool get fatal;
  external String get type;
  external String get details;
}
