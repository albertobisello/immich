import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' show Rect;

import 'package:flutter/services.dart' show MethodChannel;
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:immich_mobile/domain/models/asset/base_asset.model.dart';
import 'package:immich_mobile/domain/models/store.model.dart';
import 'package:immich_mobile/entities/store.entity.dart';
import 'package:immich_mobile/infrastructure/repositories/storage.repository.dart';
import 'package:immich_mobile/models/cast/cast_manager_state.dart';
import 'package:immich_mobile/models/sessions/session_create_response.model.dart';
import 'package:immich_mobile/providers/infrastructure/storage.provider.dart';
import 'package:immich_mobile/repositories/asset_api.repository.dart';
import 'package:immich_mobile/repositories/dlna.repository.dart';
import 'package:immich_mobile/repositories/dlna_proxy.repository.dart';
import 'package:immich_mobile/repositories/sessions_api.repository.dart';
import 'package:immich_mobile/utils/cast_crop.dart';
import 'package:immich_mobile/utils/image_url_builder.dart';
import 'package:logging/logging.dart';
// ignore: import_rule_openapi, we are only using the AssetMediaSize enum
import 'package:openapi/api.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

final dlnaServiceProvider = Provider(
  (ref) => DlnaService(
    ref.watch(dlnaRepositoryProvider),
    ref.watch(dlnaProxyRepositoryProvider),
    ref.watch(sessionsAPIRepositoryProvider),
    ref.watch(assetApiRepositoryProvider),
    ref.watch(storageRepositoryProvider),
  ),
);

/// Casts photos and videos to UPnP/DLNA media renderers, such as LG webOS TVs.
///
/// The TV downloads the media from a small relay on the phone ([DlnaProxyRepository]),
/// so it works even when the server is only reachable through the phone's VPN. When the
/// photo or video is still stored on the phone, the local file is served and the server
/// isn't used at all.
class DlnaService {
  static const _keepAliveChannel = MethodChannel('immich/cast_keep_alive');

  final DlnaRepository _dlnaRepository;
  final DlnaProxyRepository _dlnaProxyRepository;
  final SessionsAPIRepository _sessionsApiService;
  final AssetApiRepository _assetApiRepository;
  final StorageRepository _storageRepository;

  final _log = Logger('DlnaService');

  DlnaDevice? _device;
  SessionCreateResponse? _sessionKey;
  String? currentAssetId;
  bool _isVideo = false;
  Timer? _pollingTimer;
  bool _polling = false;
  int _loadGeneration = 0;

  // Zoom mirroring for photos
  BaseAsset? _currentAsset;
  ({String url, String metadata})? _fullImage;
  Future<Uint8List> Function()? _sourceLoader;
  ({String assetId, Uint8List bytes})? _sourceCache;
  int _cropGeneration = 0;
  bool _showingCrop = false;

  void Function(bool)? onConnectionState;
  void Function(Duration)? onCurrentTime;
  void Function(Duration)? onDuration;
  void Function(String)? onReceiverName;
  void Function(CastState)? onCastState;

  DlnaService(
    this._dlnaRepository,
    this._dlnaProxyRepository,
    this._sessionsApiService,
    this._assetApiRepository,
    this._storageRepository,
  );

  bool get isConnected => _device != null;

  Future<List<(String, CastDestinationType, dynamic)>> getDevices() async {
    await _keepAliveChannel
        .invokeMethod<void>('multicastAcquire')
        .catchError((Object error) => _log.fine('Multicast lock unavailable', error));
    try {
      final results = await Future.wait([
        _dlnaRepository.listDestinations(extraHosts: [...manualHosts, ..._knownTvs]),
        _nativeSearch().then(_dlnaRepository.devicesAt),
      ]);
      final byUdn = <String, DlnaDevice>{};
      for (final device in results.expand((devices) => devices)) {
        byUdn.putIfAbsent(device.udn, () => device);
      }
      return byUdn.values.map(_toDestination).toList(growable: false);
    } finally {
      unawaited(
        _keepAliveChannel
            .invokeMethod<void>('multicastRelease')
            .catchError((Object error) => _log.fine('Multicast lock unavailable', error)),
      );
    }
  }

  /// Android search bound to the Wi-Fi network, which also works with a VPN (e.g. Tailscale) on
  Future<List<String>> _nativeSearch() async {
    try {
      final locations = await _keepAliveChannel.invokeListMethod<String>('ssdpSearch', {
        'timeoutMs': 3000,
        'targets': const ['urn:schemas-upnp-org:device:MediaRenderer:1', 'urn:schemas-upnp-org:service:AVTransport:1'],
      });
      return locations ?? const [];
    } catch (error) {
      _log.fine('Native SSDP search unavailable', error);
      return const [];
    }
  }

  /// TVs used before: their description URL is fetched directly and their address gets a direct
  /// search, so they show up even when the network drops the multicast discovery packets
  List<String> get _knownTvs =>
      (Store.tryGet(StoreKey.castKnownDevices) ?? '').split(',').where((h) => h.isNotEmpty).toList();

  Future<void> _rememberTv(DlnaDevice device) async {
    final location = device.location.toString();
    final host = device.location.host;
    final known = _knownTvs.where((entry) => entry != location && entry != host && !entry.contains('//$host:'));
    // newest first, a few TVs at most so stale entries don't slow down the search
    final updated = [location, host, ...known].take(6);
    try {
      await Store.put(StoreKey.castKnownDevices, updated.join(','));
    } catch (error) {
      _log.fine('Failed to remember DLNA TV', error);
    }
  }

  (String, CastDestinationType, dynamic) _toDestination(DlnaDevice device) =>
      (device.name, CastDestinationType.dlna, device);

  /// Addresses of TVs added by hand, for networks where multicast discovery doesn't work
  List<String> get manualHosts =>
      (Store.tryGet(StoreKey.castManualDevices) ?? '').split(',').where((h) => h.isNotEmpty).toList();

  /// Looks for a renderer at [host] (IP address, hostname or description URL) and remembers it if found
  Future<List<(String, CastDestinationType, dynamic)>> addManualDevice(String host) async {
    final trimmed = host.trim();
    if (trimmed.isEmpty) {
      return const [];
    }

    final devices = await _dlnaRepository.listDestinations(extraHosts: [trimmed], timeout: const Duration(seconds: 2));
    final targetHost = Uri.tryParse(trimmed)?.host;
    final matching = devices
        .where((d) => d.location.host == trimmed || d.location.toString() == trimmed || d.location.host == targetHost)
        .toList();

    if (matching.isNotEmpty) {
      final hosts = {...manualHosts, trimmed};
      await Store.put(StoreKey.castManualDevices, hosts.join(','));
    }
    return matching.map(_toDestination).toList(growable: false);
  }

  Future<void> connect(DlnaDevice device) async {
    // DLNA has no session: the renderer is "connected" as soon as it is selected
    onReceiverName?.call(device.name);
    _device = device;
    onCastState?.call(CastState.idle);
    onConnectionState?.call(true);
    _keepAwake(true);
    unawaited(_rememberTv(device));
  }

  /// The TV downloads the media from this phone, so the phone must not sleep or throttle Wi-Fi
  void _keepAwake(bool enable) {
    unawaited(
      _keepAliveChannel
          .invokeMethod<void>(enable ? 'acquire' : 'release')
          .catchError((Object error) => _log.fine('Cast keep-alive unavailable', error)),
    );
    unawaited(enable ? WakelockPlus.enable() : WakelockPlus.disable());
  }

  Future<void> disconnect() async {
    final device = _device;
    _stopPolling();
    _device = null;
    currentAssetId = null;
    _currentAsset = null;
    _sourceCache = null;
    onReceiverName?.call("");
    onConnectionState?.call(false);
    _keepAwake(false);

    if (device != null) {
      try {
        await _dlnaRepository.sendAction(device, 'Stop');
      } catch (error) {
        _log.fine('Failed to stop DLNA renderer on disconnect', error);
      }
    }
    await _dlnaProxyRepository.stop();
  }

  bool _isSessionValid() {
    final expiresAt = _sessionKey?.expiresAt;
    if (expiresAt == null) {
      return false;
    }
    final bufferedExpiration = DateTime.parse(expiresAt).subtract(const Duration(minutes: 1));
    return bufferedExpiration.isAfter(DateTime.now());
  }

  Future<void> loadMedia(BaseAsset asset, bool reload) async {
    final device = _device;
    if (device == null) {
      return;
    } else if (asset.id == currentAssetId && !reload) {
      return;
    }

    final generation = ++_loadGeneration;
    _cropGeneration++;
    currentAssetId = asset.id;
    _currentAsset = asset;
    _fullImage = null;
    _sourceLoader = null;
    _showingCrop = false;
    _isVideo = asset.isVideo;
    _stopPolling();
    onCastState?.call(CastState.buffering);
    onCurrentTime?.call(Duration.zero);
    // the TV reports the duration only once it starts playing, use the known one to enable seeking right away
    onDuration?.call(asset.isVideo ? asset.duration : Duration.zero);

    try {
      final dlnaFeatures = asset.isVideo ? _videoFeatures : _imageFeatures;
      final published =
          await _publishLocal(asset, device, dlnaFeatures) ?? await _publishRemote(asset, device, dlnaFeatures);
      if (generation != _loadGeneration || _device != device) {
        return;
      }

      final url = published.url;
      _log.info('Casting ${asset.id} (${published.mimeType}, ${published.source}) to ${device.name} via $url');
      final metadata = _buildDidlMetadata(asset, url, published.mimeType, dlnaFeatures);
      if (!asset.isVideo) {
        _fullImage = (url: url, metadata: metadata);
        _sourceLoader = published.loadSource;
      }

      await _setUri(device, url, metadata);

      if (generation != _loadGeneration) {
        return;
      }

      // poll even if Play fails: LG TVs start on their own after SetAVTransportURI and then
      // refuse Play while still loading (error 701), which used to leave the phone's controls frozen
      _position = Duration.zero;
      _lastReportedPosition = null;
      _startPolling();
      // the phone's video player releases the screen wakelock when it hands over to the TV
      _keepAwake(true);
      try {
        await _dlnaRepository.sendAction(device, 'Play', {'Speed': '1'});
      } on DlnaSoapException catch (error) {
        _log.info('DLNA Play refused, the TV may already be starting', error);
      }
    } catch (error, stackTrace) {
      _log.warning('Failed to cast asset ${asset.id} via DLNA', error, stackTrace);
      if (generation == _loadGeneration) {
        currentAssetId = null;
        onCastState?.call(CastState.idle);
      }
    }
  }

  /// Serves the copy stored on the phone, if there is one the TV can show
  Future<_Published?> _publishLocal(BaseAsset asset, DlnaDevice device, String dlnaFeatures) async {
    final localId = asset.localId;
    if (localId == null) {
      return null;
    }
    final File? file;
    try {
      file = await _storageRepository.getFileForAsset(localId);
    } catch (error) {
      _log.fine('Local file for ${asset.id} unavailable', error);
      return null;
    }
    if (file == null) {
      return null;
    }

    final mimeType = _mimeTypeFor(file.path, asset.isVideo);
    final host = device.location.host;
    if (asset.isVideo || _tvImageTypes.contains(mimeType)) {
      final url = await _dlnaProxyRepository.publishFile(
        file: file,
        mimeType: mimeType,
        dlnaFeatures: dlnaFeatures,
        isVideo: asset.isVideo,
        rendererHost: host,
      );
      return _Published(url, mimeType, 'phone', file.readAsBytes);
    }

    // a format the TV can't show (HEIC, WebP, DNG...): use the server's JPEG if there is one,
    // otherwise convert it on the phone
    if (asset.remoteId != null) {
      return null;
    }
    final source = await file.readAsBytes();
    final jpeg = await renderCastCrop(source, const Rect.fromLTRB(0, 0, 1, 1));
    final url = await _dlnaProxyRepository.publishBytes(
      bytes: jpeg,
      mimeType: 'image/jpeg',
      dlnaFeatures: dlnaFeatures,
      rendererHost: host,
    );
    return _Published(url, 'image/jpeg', 'phone, converted from $mimeType', () async => source);
  }

  /// Relays the media from the Immich server
  Future<_Published> _publishRemote(BaseAsset asset, DlnaDevice device, String dlnaFeatures) async {
    final remoteId = asset.remoteId;
    if (remoteId == null) {
      throw StateError('Asset ${asset.id} is neither on the phone nor on the server');
    }
    if (!_isSessionValid()) {
      // TVs don't refresh tokens, so make it last for a long movie
      _sessionKey = await _sessionsApiService.createSession(
        "Cast",
        "DLNA",
        duration: const Duration(hours: 3).inSeconds,
      );
    }

    final media = await _resolveMedia(remoteId, asset.isVideo);
    final url = await _dlnaProxyRepository.publish(
      upstream: Uri.parse(media.url),
      mimeType: media.mimeType,
      dlnaFeatures: dlnaFeatures,
      isVideo: asset.isVideo,
      rendererHost: device.location.host,
    );
    return _Published(url, media.mimeType, 'server', () => _dlnaProxyRepository.fetchBytes(Uri.parse(media.url)));
  }

  static String _mimeTypeFor(String path, bool isVideo) {
    final dot = path.lastIndexOf('.');
    final extension = dot < 0 ? '' : path.substring(dot + 1).toLowerCase();
    return switch (extension) {
      'jpg' || 'jpeg' => 'image/jpeg',
      'png' => 'image/png',
      'heic' || 'heif' => 'image/heic',
      'webp' => 'image/webp',
      'gif' => 'image/gif',
      'avif' => 'image/avif',
      'dng' => 'image/x-adobe-dng',
      'mp4' || 'm4v' => 'video/mp4',
      'mov' => 'video/quicktime',
      '3gp' => 'video/3gpp',
      'webm' => 'video/webm',
      'mkv' => 'video/x-matroska',
      _ => isVideo ? 'video/mp4' : 'application/octet-stream',
    };
  }

  Future<void> _setUri(DlnaDevice device, String url, String metadata) async {
    try {
      await _dlnaRepository.sendAction(device, 'SetAVTransportURI', {
        'CurrentURI': url,
        'CurrentURIMetaData': metadata,
      });
    } on DlnaSoapException {
      // Some renderers (LG included) refuse a new URI while playing, stop and retry
      await _dlnaRepository.sendAction(device, 'Stop');
      await _dlnaRepository.sendAction(device, 'SetAVTransportURI', {
        'CurrentURI': url,
        'CurrentURIMetaData': metadata,
      });
    }
  }

  /// Mirrors the phone's zoom on the TV: DLNA renderers can't zoom, so the visible part of the
  /// photo is cropped on the phone and sent as a new image. A null [crop] restores the whole photo.
  Future<void> showCrop(String assetId, Rect? crop) async {
    final device = _device;
    final asset = _currentAsset;
    final fullImage = _fullImage;
    final sourceLoader = _sourceLoader;
    if (device == null || asset == null || asset.id != assetId || fullImage == null || sourceLoader == null) {
      return;
    }

    final generation = ++_cropGeneration;
    final loadGeneration = _loadGeneration;
    bool stale() => generation != _cropGeneration || loadGeneration != _loadGeneration || _device != device;

    try {
      if (crop == null) {
        if (_showingCrop) {
          _showingCrop = false;
          await _setUri(device, fullImage.url, fullImage.metadata);
          if (!stale()) {
            await _dlnaRepository.sendAction(device, 'Play', {'Speed': '1'});
          }
        }
        return;
      }

      final cached = _sourceCache;
      final Uint8List source;
      if (cached != null && cached.assetId == asset.id) {
        source = cached.bytes;
      } else {
        source = await sourceLoader();
        _sourceCache = (assetId: asset.id, bytes: source);
      }
      if (stale()) {
        return;
      }

      final jpeg = await renderCastCrop(source, crop);
      if (stale()) {
        return;
      }

      final url = await _dlnaProxyRepository.publishBytes(
        bytes: jpeg,
        mimeType: 'image/jpeg',
        dlnaFeatures: _imageFeatures,
        rendererHost: device.location.host,
      );
      _log.fine('Showing crop $crop of ${asset.id} on ${device.name} (${jpeg.length} bytes)');
      _showingCrop = true;
      await _setUri(device, url, _buildDidlMetadata(asset, url, 'image/jpeg', _imageFeatures));
      if (!stale()) {
        await _dlnaRepository.sendAction(device, 'Play', {'Speed': '1'});
      }
    } catch (error, stackTrace) {
      _log.warning('Failed to show zoomed photo on the TV', error, stackTrace);
    }
  }

  static const _videoFeatures = 'DLNA.ORG_OP=01;DLNA.ORG_CI=0;DLNA.ORG_FLAGS=01700000000000000000000000000000';
  static const _imageFeatures = 'DLNA.ORG_OP=01;DLNA.ORG_CI=0;DLNA.ORG_FLAGS=00D00000000000000000000000000000';
  static const _tvImageTypes = {'image/jpeg', 'image/png'};

  String _authenticated(String url) => "$url&sessionKey=${_sessionKey?.token}";

  /// Picks the media URL and its real content type.
  ///
  /// For photos the full size endpoint redirects to the original when the browser can display it,
  /// which may be a format the TV doesn't support (WebP, AVIF, GIF...): fall back to the JPEG preview.
  Future<({String url, String mimeType})> _resolveMedia(String remoteId, bool isVideo) async {
    if (isVideo) {
      final url = _authenticated(getPlaybackUrlForRemoteId(remoteId));
      final probed = await _dlnaProxyRepository.probeContentType(Uri.parse(url));
      final mimeType = probed != null && probed.startsWith('video/')
          ? probed
          : await _assetApiRepository.getAssetMIMEType(remoteId) ?? 'video/mp4';
      return (url: url, mimeType: mimeType);
    }

    final fullsize = _authenticated(getThumbnailUrlForRemoteId(remoteId, type: AssetMediaSize.fullsize));
    final fullsizeType = await _dlnaProxyRepository.probeContentType(Uri.parse(fullsize));
    if (fullsizeType != null && _tvImageTypes.contains(fullsizeType)) {
      return (url: fullsize, mimeType: fullsizeType);
    }

    _log.info('Full size image of $remoteId is $fullsizeType, casting the preview instead');
    final preview = _authenticated(getThumbnailUrlForRemoteId(remoteId, type: AssetMediaSize.preview));
    final previewType = await _dlnaProxyRepository.probeContentType(Uri.parse(preview));
    return (url: preview, mimeType: previewType ?? 'image/jpeg');
  }

  String _buildDidlMetadata(BaseAsset asset, String url, String mimeType, String dlnaFeatures) {
    final upnpClass = asset.isVideo ? 'object.item.videoItem' : 'object.item.imageItem.photo';
    final duration = asset.isVideo && asset.duration > Duration.zero
        ? ' duration="${_formatTime(asset.duration)}.000"'
        : '';
    final title = DlnaRepository.escapeXml(asset.name);

    return '<DIDL-Lite xmlns="urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/" '
        'xmlns:dc="http://purl.org/dc/elements/1.1/" '
        'xmlns:upnp="urn:schemas-upnp-org:metadata-1-0/upnp/" '
        'xmlns:dlna="urn:schemas-dlna-org:metadata-1-0/">'
        '<item id="${DlnaRepository.escapeXml(asset.id)}" parentID="0" restricted="1">'
        '<dc:title>$title</dc:title>'
        '<upnp:class>$upnpClass</upnp:class>'
        '<res protocolInfo="http-get:*:$mimeType:$dlnaFeatures"$duration>${DlnaRepository.escapeXml(url)}</res>'
        '</item>'
        '</DIDL-Lite>';
  }

  void _startPolling() {
    _stopPolling();
    _pollingTimer = Timer.periodic(const Duration(seconds: 1), (_) => unawaited(_poll()));
    unawaited(_poll());
  }

  void _stopPolling() {
    _pollingTimer?.cancel();
    _pollingTimer = null;
  }

  CastState? _lastPolledState;
  Duration _position = Duration.zero;
  Duration? _lastReportedPosition;

  Future<void> _poll() async {
    final device = _device;
    if (device == null) {
      _stopPolling();
      return;
    }
    if (_polling) {
      return;
    }
    _polling = true;

    try {
      CastState? castState;
      try {
        final transport = await _dlnaRepository.sendAction(device, 'GetTransportInfo');
        castState = switch (transport['CurrentTransportState']) {
          'PLAYING' => CastState.playing,
          'PAUSED_PLAYBACK' || 'PAUSED_RECORDING' => CastState.paused,
          'TRANSITIONING' => CastState.buffering,
          _ => CastState.idle,
        };
        if (castState == CastState.playing && _lastPolledState != CastState.playing) {
          _keepAwake(true);
        }
        _lastPolledState = castState;
        onCastState?.call(castState);
      } catch (error) {
        _log.fine('DLNA transport polling failed', error);
      }

      if (_isVideo) {
        Duration? relTime;
        try {
          final position = await _dlnaRepository.sendAction(device, 'GetPositionInfo');
          final duration = _parseTime(position['TrackDuration']);
          relTime = _parseTime(position['RelTime']);
          if (duration != null && duration > Duration.zero) {
            onDuration?.call(duration);
          }
        } catch (error) {
          _log.fine('DLNA position polling failed', error);
        }
        final reported = relTime;
        if (castState == CastState.playing && (reported == null || reported == _lastReportedPosition)) {
          // the TV doesn't report a (moving) position: move the bar along with the clock
          relTime = _position + const Duration(seconds: 1);
        }
        _lastReportedPosition = reported;
        if (relTime != null) {
          _position = relTime;
          onCurrentTime?.call(relTime);
        }
      } else if (castState != null && castState != CastState.buffering) {
        // photos don't change state once displayed
        _stopPolling();
      }
    } finally {
      _polling = false;
    }
  }

  Future<void> _send(String action, [Map<String, String> arguments = const {}]) async {
    final device = _device;
    if (device == null) {
      return;
    }
    try {
      await _dlnaRepository.sendAction(device, action, arguments);
    } catch (error, stackTrace) {
      _log.warning('DLNA action $action failed', error, stackTrace);
    }
  }

  void play() {
    _startPolling();
    unawaited(_send('Play', {'Speed': '1'}));
  }

  void pause() {
    unawaited(_send('Pause'));
  }

  void seekTo(Duration position) {
    _position = position;
    onCurrentTime?.call(position);
    unawaited(_send('Seek', {'Unit': 'REL_TIME', 'Target': _formatTime(position)}));
  }

  void stop() {
    _loadGeneration++;
    _stopPolling();
    currentAssetId = null;
    _currentAsset = null;
    unawaited(_send('Stop'));
  }

  static String _formatTime(Duration duration) {
    final hours = duration.inHours;
    final minutes = duration.inMinutes.remainder(60).toString().padLeft(2, '0');
    final seconds = duration.inSeconds.remainder(60).toString().padLeft(2, '0');
    return '$hours:$minutes:$seconds';
  }

  /// Parses UPnP time strings like `0:01:23`, `00:01:23.456` or `NOT_IMPLEMENTED`
  static Duration? _parseTime(String? value) {
    if (value == null) {
      return null;
    }
    final parts = value.trim().split(':');
    if (parts.length != 3) {
      return null;
    }
    final hours = int.tryParse(parts[0]);
    final minutes = int.tryParse(parts[1]);
    final seconds = double.tryParse(parts[2]);
    if (hours == null || minutes == null || seconds == null) {
      return null;
    }
    return Duration(hours: hours, minutes: minutes, milliseconds: (seconds * 1000).round());
  }
}

/// Media made available to the TV, and how to get its full-size bytes (for zoom)
class _Published {
  final String url;
  final String mimeType;
  final String source;
  final Future<Uint8List> Function() loadSource;

  const _Published(this.url, this.mimeType, this.source, this.loadSource);
}
