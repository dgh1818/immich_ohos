import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:immich_mobile/domain/models/asset/base_asset.model.dart';
import 'package:immich_mobile/domain/models/store.model.dart';
import 'package:immich_mobile/entities/store.entity.dart';
import 'package:immich_mobile/extensions/platform_extensions.dart';
import 'package:immich_mobile/presentation/widgets/asset_viewer/video_viewer_controls.widget.dart';
import 'package:immich_mobile/providers/asset_viewer/asset_viewer.provider.dart';
import 'package:immich_mobile/providers/asset_viewer/is_motion_video_playing.provider.dart';
import 'package:immich_mobile/providers/asset_viewer/video_player_provider.dart';
import 'package:immich_mobile/providers/cast.provider.dart';
import 'package:immich_mobile/providers/infrastructure/asset.provider.dart';
import 'package:immich_mobile/providers/infrastructure/settings.provider.dart';
import 'package:immich_mobile/providers/infrastructure/storage.provider.dart';
import 'package:immich_mobile/services/api.service.dart';
import 'package:logging/logging.dart';
import 'package:native_video_player/native_video_player.dart';

class NativeVideoViewer extends ConsumerStatefulWidget {
  final BaseAsset asset;
  final String? localFilePath;
  final bool isCurrent;
  final Widget image;

  /// Overrides the user's configured loop video setting
  final bool? loopOverride;
  final bool showControls;

  const NativeVideoViewer({
    super.key,
    required this.asset,
    this.localFilePath,
    required this.image,
    this.isCurrent = false,
    this.loopOverride,
    this.showControls = true,
  });

  @override
  ConsumerState<NativeVideoViewer> createState() => NativeVideoViewerState();
}

class NativeVideoViewerState extends ConsumerState<NativeVideoViewer> with WidgetsBindingObserver {
  static final _log = Logger('NativeVideoViewer');

  NativeVideoPlayerController? _controller;
  @visibleForTesting
  late final Future<VideoSource?> videoSource;
  Timer? _loadTimer;
  bool _isVideoReady = false;
  bool _shouldPlayOnForeground = true;
  bool _isDisposing = false;
  bool _showPlayer = false;
  late final VideoPlayerNotifier _notifier;
  late final CastNotifier _castNotifier;

  bool get _canUseRef => mounted && !_isDisposing;

  @override
  void initState() {
    super.initState();
    _notifier = ref.read(videoPlayerProvider(widget.asset.id).notifier);
    _castNotifier = ref.read(castProvider.notifier);
    WidgetsBinding.instance.addObserver(this);
    videoSource = _createSource();
    if (widget.isCurrent) {
      _castNotifier.setCurrentPlaybackAsset(widget.asset);
    }
  }

  @override
  void didUpdateWidget(NativeVideoViewer oldWidget) {
    super.didUpdateWidget(oldWidget);

    if (widget.isCurrent == oldWidget.isCurrent || _controller == null) {
      return;
    }

    if (!widget.isCurrent) {
      _loadTimer?.cancel();
      unawaited(_castNotifier.clearPreparedPlaybackSessionIfCurrent());
      unawaited(_notifier.pause());
      return;
    }

    _castNotifier.setCurrentPlaybackAsset(widget.asset);
    // Prevent unnecessary loading when swiping between assets.
    _loadTimer = Timer(const Duration(milliseconds: 200), _loadVideo);
  }

  @override
  void dispose() {
    _isDisposing = true;
    WidgetsBinding.instance.removeObserver(this);
    _loadTimer?.cancel();
    _removeListeners();
    unawaited(_castNotifier.clearPreparedPlaybackSessionIfCurrent());
    super.dispose();
  }

  @override
  Future<void> didChangeAppLifecycleState(AppLifecycleState state) async {
    switch (state) {
      case AppLifecycleState.resumed:
        if (_shouldPlayOnForeground && widget.isCurrent && _controller != null) {
          final controller = _controller;
          await _castNotifier.preparePlaybackMetadata(widget.asset, isCurrent: true);
          if (!_canUseRef || !widget.isCurrent || _controller != controller) {
            return;
          }
          await _notifier.play();
        }
      case AppLifecycleState.paused:
        _shouldPlayOnForeground = await _controller?.isPlaying() ?? true;
        if (_shouldPlayOnForeground && mounted) {
          await _notifier.pause();
        }
      default:
    }
  }

  void _syncCastPlaybackState() {
    if (!_canUseRef || !widget.isCurrent) {
      return;
    }
    unawaited(_castNotifier.syncPlaybackState(ref.read(videoPlayerProvider(widget.asset.id))));
  }

  Future<VideoSource?> _createSource() async {
    if (!_canUseRef) {
      return null;
    }

    final videoAsset = await ref.read(assetServiceProvider).getAsset(widget.asset) ?? widget.asset;
    if (!_canUseRef) {
      return null;
    }

    try {
      final storageRepository = ref.read(storageRepositoryProvider);
      final localFilePath = widget.localFilePath;
      if (localFilePath != null) {
        final file = File(localFilePath);
        // ignore: avoid_slow_async_io
        if (!await file.exists()) {
          throw Exception('No file found for the video');
        }

        return await VideoSource.init(
          path: CurrentPlatform.isAndroid ? file.uri.toString() : file.path,
          type: VideoSourceType.file,
        );
      }

      // Attempt to retrieve LocalAsset, falling back to remote if it cannot be found
      final localAsset = await _localPlaybackAsset(videoAsset);
      if (!_canUseRef) {
        return null;
      }

      // A remote live photo has a separately linked motion asset. Keep that
      // path on the server; otherwise use the locally resolved image or motion file.
      if (localAsset != null && (videoAsset is! RemoteAsset || videoAsset.livePhotoVideoId == null)) {
        final file = localAsset.isMotionPhoto
            ? await storageRepository.getMotionFileForAsset(localAsset)
            : await storageRepository.getFileForAsset(localAsset.id);
        if (!_canUseRef) {
          return null;
        }

        // Pass a file:// URI so Android's Uri.parse doesn't
        // interpret characters like '#' as fragment identifiers.
        if (file != null) {
          return await VideoSource.init(
            path: CurrentPlatform.isAndroid ? file.uri.toString() : file.path,
            type: VideoSourceType.file,
          );
        }

        if (videoAsset is! RemoteAsset) {
          throw Exception('No file found for the video');
        }
        _log.warning('Local file missing for ${videoAsset.name} (${videoAsset.localId}), playing the remote copy');
      }

      final remoteAsset = videoAsset as RemoteAsset;

      final serverEndpoint = Store.get(StoreKey.serverEndpoint);
      if (!context.mounted) {
        return null;
      }

      final isOriginalVideo = ref.read(appConfigProvider).viewer.loadOriginalVideo;
      final String postfixUrl = isOriginalVideo ? 'original' : 'video/playback';
      final String assetId = remoteAsset.livePhotoVideoId ?? remoteAsset.id;
      final String videoUrl = '$serverEndpoint/assets/$assetId/$postfixUrl';

      return await VideoSource.init(
        path: videoUrl,
        type: VideoSourceType.network,
        headers: {
          ...ApiService.getAuthenticatedRequestHeaders(videoUrl),
          if (CurrentPlatform.isOhos) 'X-Immich-Seek-Transport': 'http1',
        },
      );
    } catch (error) {
      _log.severe('Error creating video source for asset ${videoAsset.name}: $error');
      return null;
    }
  }

  Future<LocalAsset?> _localPlaybackAsset(BaseAsset baseAsset) async {
    if (!baseAsset.hasLocal) {
      return null;
    }

    LocalAsset? localAsset;

    if (baseAsset is LocalAsset) {
      localAsset = baseAsset;
    } else {
      final localId = (baseAsset as RemoteAsset).localId;
      localAsset = localId != null ? await ref.read(assetServiceProvider).getLocalAsset(localId) : null;
    }

    if (localAsset == null) {
      _log.severe(
        'Invariant violation: asset ${baseAsset.name} (${baseAsset.localId}) is marked `hasLocal` but local asset could not be retrieved',
      );

      return null;
    }

    // Clients (local) may not correctly recognize a given asset as a motion photo. This allows for a scenario where both remote and local
    // have the same asset (hash), but only the remote properly recognizes it as a motion asset
    // If this scenario occurs, fall back to using the remote asset
    if (baseAsset.isMotionPhoto && !localAsset.isMotionPhoto) {
      // Platform mismatch for motion photo, use remote instead
      _log.warning(
        'Mismatched local and remote motion states on ${baseAsset.name} (${baseAsset.localId}), local = ${localAsset.isMotionPhoto}, remote = ${baseAsset.isMotionPhoto}',
      );

      return null;
    }

    return localAsset;
  }

  Future<void> _onPlaybackReady() async {
    final controller = _controller;
    if (!_canUseRef || !widget.isCurrent || controller == null) {
      return;
    }

    _notifier.onNativePlaybackReady();
    _syncCastPlaybackState();

    // onPlaybackReady may be called multiple times, usually when more data
    // loads. If this is not the first time that the player has become ready, we
    // should not autoplay.
    if (_isVideoReady) {
      return;
    }

    setState(() => _isVideoReady = true);

    if (ref.read(assetViewerProvider).showingDetails) {
      return;
    }

    final autoPlayVideo = ref.read(appConfigProvider).viewer.autoPlayVideo;
    if (autoPlayVideo || widget.asset.isMotionPhoto) {
      await _castNotifier.preparePlaybackMetadata(widget.asset, isCurrent: true);
      if (!_canUseRef || !widget.isCurrent || _controller != controller) {
        return;
      }
      await _notifier.play();
    }
  }

  void _onPlaybackEnded() {
    if (!_canUseRef) {
      return;
    }

    _notifier.onNativePlaybackEnded();

    final loopVideo = ref.read(appConfigProvider).viewer.loopVideo;
    if (_controller?.playbackInfo?.status == PlaybackStatus.stopped && (widget.asset.isMotionPhoto || !loopVideo)) {
      ref.read(isPlayingMotionVideoProvider.notifier).playing = false;
    }
  }

  void _onPlaybackPositionChanged() {
    if (!_canUseRef) {
      return;
    }
    _notifier.onNativePositionChanged();
    _syncCastPlaybackState();
  }

  void _onPlaybackStatusChanged() {
    if (!_canUseRef) {
      return;
    }

    final playbackInfo = _controller?.playbackInfo;
    if (playbackInfo?.status == PlaybackStatus.playing) {
      unawaited(_castNotifier.preparePlaybackMetadata(widget.asset, isCurrent: widget.isCurrent));
    }

    _notifier.onNativeStatusChanged();
    _syncCastPlaybackState();
  }

  void _removeListeners() {
    _controller?.onPlaybackPositionChanged.removeListener(_onPlaybackPositionChanged);
    _controller?.onPlaybackStatusChanged.removeListener(_onPlaybackStatusChanged);
    _controller?.onPlaybackReady.removeListener(_onPlaybackReady);
    _controller?.onPlaybackEnded.removeListener(_onPlaybackEnded);
  }

  Future<void> _loadVideo() async {
    final nc = _controller;
    if (nc == null || nc.videoSource != null || !_canUseRef) {
      return;
    }

    final source = await videoSource;
    if (source == null || !_canUseRef || !widget.isCurrent || _controller != nc) {
      return;
    }

    // Grab refs to prevent reading after dispose
    final loopVideo = widget.loopOverride ?? ref.read(appConfigProvider).viewer.loopVideo;
    final localNotifier = _notifier;

    await localNotifier.load(source);
    if (!_canUseRef || !widget.isCurrent || _controller != nc) {
      return;
    }
    await localNotifier.setLoop(!widget.asset.isMotionPhoto && loopVideo);
    if (!_canUseRef || !widget.isCurrent || _controller != nc) {
      return;
    }
    await localNotifier.setVolume(1);
  }

  void _initController(NativeVideoPlayerController nc) {
    if (_controller != null || !_canUseRef || !_showPlayer) {
      return;
    }

    _notifier.attachController(nc);

    nc.onPlaybackPositionChanged.addListener(_onPlaybackPositionChanged);
    nc.onPlaybackStatusChanged.addListener(_onPlaybackStatusChanged);
    nc.onPlaybackReady.addListener(_onPlaybackReady);
    nc.onPlaybackEnded.addListener(_onPlaybackEnded);

    _controller = nc;

    if (widget.isCurrent) {
      _castNotifier.setCurrentPlaybackAsset(widget.asset);
      unawaited(_loadVideo());
    }
  }

  @override
  Widget build(BuildContext context) {
    final isCasting = ref.watch(castProvider.select((c) => c.isCasting));
    final status = ref.watch(videoPlayerProvider(widget.asset.id).select((v) => v.status));
    // https://github.com/flutter/flutter/issues/97499: iOS platform views are only disposed in frames containing platform views, or on
    // the first frame after a platform view disappears. Animating this view away uses those disappearing frames. Instead, forcibly remove
    // the view from the tree when we start a route transition, which has the side effect of properly ordering the `dispose`
    final isRouteActive = ModalRoute.of(context)?.isActive ?? true;
    _showPlayer = !isCasting && isRouteActive;
    if (!_showPlayer && _controller != null) {
      _loadTimer?.cancel();
      _removeListeners();
      _controller = null;
      _isVideoReady = false;
    }

    final videoInfo = _controller?.videoInfo;
    final width = widget.asset.width;
    final height = widget.asset.height;
    final aspectRatio = videoInfo != null && videoInfo.width > 0 && videoInfo.height > 0
        ? videoInfo.width / videoInfo.height
        : width != null && height != null && width > 0 && height > 0
        ? width / height
        : 1.0;

    return Stack(
      children: [
        IgnorePointer(
          child: Stack(
            children: [
              // SizedBox.expand gives the placeholder tight full-screen
              // constraints: in loose Center constraints the Image renders at
              // its intrinsic size, and a video's server preview is only
              // 1080p, so it would not fill the screen.
              if (!_isVideoReady || widget.asset.isMotionPhoto || !_showPlayer)
                Center(child: SizedBox.expand(child: widget.image)),
              if (_showPlayer) ...[
                Visibility.maintain(
                  visible: _isVideoReady,
                  child: Center(
                    child: AspectRatio(
                      aspectRatio: aspectRatio,
                      child: NativeVideoPlayerView(onViewReady: _initController),
                    ),
                  ),
                ),
                Center(
                  child: AnimatedOpacity(
                    opacity: status == VideoPlaybackStatus.buffering ? 1.0 : 0.0,
                    duration: const Duration(milliseconds: 400),
                    child: const CircularProgressIndicator(),
                  ),
                ),
              ],
            ],
          ),
        ),
        if (widget.showControls && isRouteActive) const Center(child: VideoViewerControls()),
      ],
    );
  }
}
