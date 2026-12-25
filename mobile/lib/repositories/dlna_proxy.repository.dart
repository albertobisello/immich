import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:immich_mobile/infrastructure/repositories/settings.repository.dart';
import 'package:logging/logging.dart';
import 'package:path_provider/path_provider.dart';

final dlnaProxyRepositoryProvider = Provider((ref) {
  final proxy = DlnaProxyRepository(
    () => SettingsRepository.instance.appConfig.network.customHeaders,
    cacheDirectory: getTemporaryDirectory,
  );
  ref.onDispose(() => unawaited(proxy.stop()));
  return proxy;
});

class _ProxyEntry {
  final Uri? upstream;
  _VideoCache? cache;

  /// Completes once it's known whether [cache] will be used, so the first request waits for it
  Future<void>? cacheReady;
  final Uint8List? bytes;
  final File? localFile;
  final String mimeType;
  final String dlnaFeatures;
  final bool isVideo;

  _ProxyEntry(this.upstream, this.mimeType, this.dlnaFeatures, this.isVideo, {this.bytes, this.localFile});
}

/// A tiny HTTP server on the phone that relays media from the Immich server to a DLNA TV.
///
/// TVs often can't load media straight from the server: the server may only be reachable
/// through the phone's VPN (e.g. Tailscale), need custom headers, or answer with redirects,
/// which many renderers (LG included) don't follow. The phone fetches the media the same way
/// the app does and serves it on the local network with the headers DLNA renderers expect.
class DlnaProxyRepository {
  /// Extra headers configured in the networking settings (e.g. for a reverse proxy)
  final Map<String, String> Function() _extraHeaders;

  /// Plain dart:io client: the media URLs carry a session key, and the VPN (if any) is system wide.
  /// The app's native client isn't used here, as streaming large videos through it from a
  /// background relay was a crash risk.
  final HttpClient _client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 15)
    ..idleTimeout = const Duration(seconds: 15);
  final _log = Logger('DlnaProxyRepository');
  final _random = Random.secure();

  HttpServer? _server;
  final _entries = <String, _ProxyEntry>{};
  final _order = <String>[];

  /// Where videos are buffered ahead of playback
  final Future<Directory> Function()? _cacheDirectory;

  /// The video being read ahead: only one at a time, to bound disk and bandwidth use
  _VideoCache? _activeCache;

  DlnaProxyRepository(this._extraHeaders, {Future<Directory> Function()? cacheDirectory})
    : _cacheDirectory = cacheDirectory;

  /// Makes [upstream] available to the renderer at [rendererHost] and returns the URL to give it
  Future<String> publish({
    required Uri upstream,
    required String mimeType,
    required String dlnaFeatures,
    required bool isVideo,
    required String rendererHost,
  }) async {
    final entry = _ProxyEntry(upstream, mimeType, dlnaFeatures, isVideo);
    final url = await _register(entry, rendererHost);
    if (isVideo) {
      final ready = Completer<void>();
      entry.cacheReady = ready.future;
      unawaited(_startReadAhead(entry, ready));
    }
    return url;
  }

  /// Downloads the video to disk at full speed while the TV plays it, so that a slow or
  /// uneven connection to the server (e.g. Tailscale from another network) doesn't stall playback.
  Future<void> _startReadAhead(_ProxyEntry entry, Completer<void> ready) async {
    final directoryFactory = _cacheDirectory;
    if (directoryFactory == null) {
      ready.complete();
      return;
    }
    final previous = _activeCache;
    _activeCache = null;
    await previous?.dispose();
    try {
      final directory = await directoryFactory();
      final token = List.generate(8, (_) => _random.nextInt(16).toRadixString(16)).join();
      final file = File('${directory.path}/dlna_cast_$token.tmp');
      final response = await _open('GET', entry.upstream!).timeout(const Duration(seconds: 30));
      final total = response.contentLength;
      if (response.statusCode != HttpStatus.ok ||
          total <= 0 ||
          total > _maxCacheBytes ||
          !_entries.containsValue(entry)) {
        _log.info('Not buffering video (status ${response.statusCode}, length $total)');
        await response.drain<void>().catchError((_) {});
        return;
      }
      final cache = _VideoCache(file, total, _log);
      entry.cache = cache;
      _activeCache = cache;
      ready.complete();
      await cache.fill(response);
    } catch (error, stackTrace) {
      _log.warning('Video read-ahead failed, streaming directly', error, stackTrace);
    } finally {
      if (!ready.isCompleted) {
        ready.complete();
      }
    }
  }

  static const _maxCacheBytes = 8 * 1024 * 1024 * 1024;

  /// Serves [bytes] (e.g. a zoomed crop rendered on the phone) to the renderer at [rendererHost]
  Future<String> publishBytes({
    required Uint8List bytes,
    required String mimeType,
    required String dlnaFeatures,
    required String rendererHost,
  }) {
    return _register(_ProxyEntry(null, mimeType, dlnaFeatures, false, bytes: bytes), rendererHost);
  }

  /// Serves a file stored on the phone (e.g. a photo or video not deleted after backup),
  /// so the TV doesn't need the server at all
  Future<String> publishFile({
    required File file,
    required String mimeType,
    required String dlnaFeatures,
    required bool isVideo,
    required String rendererHost,
  }) {
    return _register(_ProxyEntry(null, mimeType, dlnaFeatures, isVideo, localFile: file), rendererHost);
  }

  /// Downloads [url] fully, following redirects
  Future<Uint8List> fetchBytes(Uri url) async {
    final response = await _open('GET', url).timeout(const Duration(seconds: 30));
    if (response.statusCode >= 400) {
      await response.drain<void>();
      throw HttpException('GET ${url.path} answered ${response.statusCode}', uri: url);
    }
    return _readAll(response);
  }

  static Future<Uint8List> _readAll(Stream<List<int>> stream) =>
      stream.fold<BytesBuilder>(BytesBuilder(copy: false), (b, d) => b..add(d)).then((b) => b.takeBytes());

  Future<String> _register(_ProxyEntry entry, String rendererHost) async {
    final server = _server ??= await _start();
    final address = await _localAddressFor(rendererHost);
    if (address == null) {
      throw const SocketException('No local network address found for the DLNA proxy');
    }

    final token = List.generate(16, (_) => _random.nextInt(16).toRadixString(16)).join();
    _entries[token] = entry;
    _order.add(token);
    // keep a few entries around: TVs re-request media while it's on screen
    while (_order.length > 4) {
      final cache = _entries.remove(_order.removeAt(0))?.cache;
      if (cache != null) {
        if (identical(cache, _activeCache)) {
          _activeCache = null;
        }
        unawaited(cache.dispose());
      }
    }

    final extension = _extensionFor(entry.mimeType);
    return 'http://${address.address}:${server.port}/$token/media$extension';
  }

  /// Returns the content type the server answers with for [url], following redirects
  Future<String?> probeContentType(Uri url) async {
    try {
      final response = await _open('HEAD', url).timeout(const Duration(seconds: 15));
      await response.drain<void>();
      if (response.statusCode >= 400) {
        _log.warning('HEAD ${url.path} answered ${response.statusCode}');
        return null;
      }
      return response.headers.contentType?.mimeType.toLowerCase();
    } catch (error) {
      _log.warning('Failed to probe ${url.path}', error);
      return null;
    }
  }

  static void _setDlnaHeaders(HttpResponse response, _ProxyEntry entry) {
    response.headers.contentType = ContentType.parse(entry.mimeType);
    response.headers.set('transferMode.dlna.org', entry.isVideo ? 'Streaming' : 'Interactive');
    response.headers.set('contentFeatures.dlna.org', entry.dlnaFeatures);
  }

  Future<HttpClientResponse> _open(String method, Uri url, {String? range}) async {
    final request = await _client.openUrl(method, url);
    request.followRedirects = true;
    request.maxRedirects = 5;
    // get the bytes exactly as stored, so Content-Length stays valid
    request.headers.removeAll(HttpHeaders.acceptEncodingHeader);
    _extraHeaders().forEach(request.headers.set);
    if (range != null) {
      request.headers.set(HttpHeaders.rangeHeader, range);
    }
    return request.close();
  }

  Future<void> stop() async {
    final server = _server;
    _server = null;
    _entries.clear();
    _order.clear();
    final cache = _activeCache;
    _activeCache = null;
    await cache?.dispose();
    try {
      await server?.close(force: true);
    } catch (error) {
      _log.fine('Failed to close DLNA proxy', error);
    }
  }

  Future<HttpServer> _start() async {
    final server = await HttpServer.bind(InternetAddress.anyIPv4, 0);
    server.autoCompress = false;
    server.listen(
      (request) => unawaited(_handle(request)),
      onError: (Object error, StackTrace stackTrace) => _log.warning('DLNA proxy server error', error, stackTrace),
    );
    _log.info('DLNA proxy listening on port ${server.port}');
    return server;
  }

  Future<void> _handle(HttpRequest request) async {
    final response = request.response;
    try {
      final segments = request.uri.pathSegments;
      final entry = segments.isEmpty ? null : _entries[segments.first];
      if (entry == null || (request.method != 'GET' && request.method != 'HEAD')) {
        response.statusCode = entry == null ? HttpStatus.notFound : HttpStatus.methodNotAllowed;
        await response.close();
        return;
      }

      final localFile = entry.localFile;
      if (localFile != null) {
        final total = await localFile.length();
        final range = request.headers.value(HttpHeaders.rangeHeader);
        final parsed = _parseRange(range, total);
        if (parsed == null) {
          response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
          response.headers.set(HttpHeaders.contentRangeHeader, 'bytes */$total');
          await response.close();
          return;
        }
        await _serveFile(
          request,
          entry,
          localFile,
          total,
          (_) async => total,
          parsed.start,
          parsed.end,
          partial: range != null,
        );
        return;
      }

      final bytes = entry.bytes;
      if (bytes != null) {
        _setDlnaHeaders(response, entry);
        response.statusCode = HttpStatus.ok;
        response.contentLength = bytes.length;
        if (request.method == 'GET') {
          response.add(bytes);
        }
        await response.close();
        return;
      }

      final range = request.headers.value(HttpHeaders.rangeHeader);
      _log.fine('${request.method} from ${request.connectionInfo?.remoteAddress.address} range=$range');

      await entry.cacheReady?.timeout(const Duration(seconds: 15), onTimeout: () {});
      final cache = entry.cache;
      if (entry.isVideo && cache != null && cache.usable) {
        final parsed = _parseRange(range, cache.total);
        // serve from the buffer unless the TV seeks far beyond what's been downloaded
        if (parsed != null && parsed.start <= cache.written + _maxWaitAhead) {
          await _serveFile(
            request,
            entry,
            cache.file,
            cache.total,
            cache.waitFor,
            parsed.start,
            parsed.end,
            partial: range != null,
          );
          return;
        }
      }

      final upstream = await _open(
        entry.isVideo ? request.method : 'GET',
        entry.upstream!,
        range: entry.isVideo ? range : null,
      );

      if (upstream.statusCode >= 400) {
        _log.warning('Upstream ${entry.upstream!.path} answered ${upstream.statusCode}');
        response.statusCode = upstream.statusCode;
        await upstream.drain<void>();
        await response.close();
        return;
      }

      _setDlnaHeaders(response, entry);

      if (!entry.isVideo) {
        // TVs want a Content-Length for photos, so buffer them (a few MB at most)
        final bytes = await _readAll(upstream);
        response.statusCode = HttpStatus.ok;
        response.contentLength = bytes.length;
        if (request.method == 'GET') {
          response.add(bytes);
        }
        await response.close();
        return;
      }

      response.statusCode = upstream.statusCode;
      response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
      final contentRange = upstream.headers.value(HttpHeaders.contentRangeHeader);
      if (contentRange != null) {
        response.headers.set(HttpHeaders.contentRangeHeader, contentRange);
      }
      final contentLength = upstream.contentLength;
      if (contentLength >= 0) {
        response.contentLength = contentLength;
      }

      if (request.method == 'HEAD') {
        await upstream.drain<void>();
      } else {
        await response.addStream(upstream);
      }
      await response.close();
    } catch (error, stackTrace) {
      // the TV closing the connection mid-stream (seek, stop) also ends up here
      _log.fine('DLNA proxy request failed', error, stackTrace);
      try {
        response.statusCode = HttpStatus.badGateway;
      } catch (_) {
        // headers already sent
      }
      try {
        await response.close();
      } catch (_) {}
    }
  }

  static const _maxWaitAhead = 4 * 1024 * 1024;
  static const _chunkSize = 512 * 1024;

  /// Parses a single `bytes=start-end` range (end inclusive); null means unsatisfiable
  static ({int start, int end})? _parseRange(String? header, int total) {
    if (header == null) {
      return (start: 0, end: total - 1);
    }
    final match = RegExp(r'^bytes=(\d*)-(\d*)$').firstMatch(header.trim());
    if (match == null) {
      return null;
    }
    final startText = match.group(1)!;
    final endText = match.group(2)!;
    if (startText.isEmpty) {
      // suffix range: the last N bytes
      final length = int.tryParse(endText);
      if (length == null || length <= 0) {
        return null;
      }
      return (start: max(0, total - length), end: total - 1);
    }
    final start = int.parse(startText);
    final end = endText.isEmpty ? total - 1 : min(int.parse(endText), total - 1);
    if (start >= total || end < start) {
      return null;
    }
    return (start: start, end: end);
  }

  /// Serves bytes [start]..[end] of [file]; [waitFor] returns how much of it is available
  Future<void> _serveFile(
    HttpRequest request,
    _ProxyEntry entry,
    File file,
    int total,
    Future<int> Function(int position) waitFor,
    int start,
    int end, {
    required bool partial,
  }) async {
    final response = request.response;
    _setDlnaHeaders(response, entry);
    response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
    response.statusCode = partial ? HttpStatus.partialContent : HttpStatus.ok;
    if (partial) {
      response.headers.set(HttpHeaders.contentRangeHeader, 'bytes $start-$end/$total');
    }
    response.contentLength = end - start + 1;
    if (request.method == 'HEAD') {
      await response.close();
      return;
    }

    final reader = await file.open();
    try {
      var position = start;
      while (position <= end) {
        final available = await waitFor(position);
        final length = min(min(available, end + 1) - position, _chunkSize);
        await reader.setPosition(position);
        final chunk = await reader.read(length);
        if (chunk.isEmpty) {
          throw const FileSystemException('Video buffer ended early');
        }
        response.add(chunk);
        // wait for the TV to take the data, so a paused TV doesn't fill the phone's memory
        await response.flush();
        position += chunk.length;
      }
      await response.close();
    } finally {
      await reader.close();
    }
  }

  /// Picks the phone's address on the same network as the TV, skipping VPN tunnels
  Future<InternetAddress?> _localAddressFor(String rendererHost) async {
    final interfaces = await NetworkInterface.list(type: InternetAddressType.IPv4, includeLoopback: false);
    final candidates = <InternetAddress>[];
    for (final interface in interfaces) {
      final name = interface.name.toLowerCase();
      if (_vpnInterfacePrefixes.any(name.startsWith)) {
        continue;
      }
      candidates.addAll(interface.addresses.where((a) => !a.isLoopback && !a.isLinkLocal && !_isCgnat(a)));
    }

    final target = InternetAddress.tryParse(rendererHost)?.rawAddress;
    if (target != null && target.length == 4) {
      // longest common prefix wins (same subnet as the TV)
      candidates.sort((a, b) => _commonPrefix(b.rawAddress, target).compareTo(_commonPrefix(a.rawAddress, target)));
    }
    return candidates.firstOrNull;
  }

  static int _commonPrefix(List<int> a, List<int> b) {
    var bits = 0;
    for (var i = 0; i < 4; i++) {
      final diff = a[i] ^ b[i];
      if (diff == 0) {
        bits += 8;
        continue;
      }
      var mask = 0x80;
      while (mask > 0 && (diff & mask) == 0) {
        bits++;
        mask >>= 1;
      }
      break;
    }
    return bits;
  }

  static const _vpnInterfacePrefixes = ['tun', 'tap', 'ppp', 'wg', 'tailscale', 'utun', 'ipsec', 'rmnet', 'ccmni'];

  static bool _isCgnat(InternetAddress address) {
    final bytes = address.rawAddress;
    return bytes.length == 4 && bytes[0] == 100 && (bytes[1] & 0xC0) == 64;
  }

  static String _extensionFor(String mimeType) => switch (mimeType) {
    'image/jpeg' => '.jpg',
    'image/png' => '.png',
    'image/gif' => '.gif',
    'image/webp' => '.webp',
    'video/mp4' => '.mp4',
    'video/quicktime' => '.mov',
    'video/webm' => '.webm',
    'video/x-matroska' => '.mkv',
    _ => '',
  };
}

/// A video being downloaded to a temporary file while it is served to the TV
class _VideoCache {
  final File file;
  final int total;
  final Logger _log;

  int written = 0;
  bool _failed = false;
  bool _disposed = false;
  StreamSubscription<List<int>>? _subscription;
  Completer<void> _progress = Completer<void>();

  _VideoCache(this.file, this.total, this._log);

  bool get usable => !_failed && !_disposed;

  /// Writes [source] to [file] in order, pausing the download while each block is written
  Future<void> fill(Stream<List<int>> source) async {
    final writer = await file.open(mode: FileMode.write);
    final done = Completer<void>();
    final pending = BytesBuilder(copy: false);
    var writing = Future<void>.value();

    Future<void> flushPending() async {
      if (pending.isEmpty || _disposed) {
        pending.clear();
        return;
      }
      final block = pending.takeBytes();
      await writer.writeFrom(block);
      written += block.length;
      _notify();
    }

    void fail(Object error, StackTrace stackTrace) {
      if (!done.isCompleted) {
        done.completeError(error, stackTrace);
      }
    }

    _subscription = source.listen(
      (chunk) {
        pending.add(chunk);
        if (pending.length >= 1024 * 1024) {
          _subscription?.pause();
          writing = writing.then((_) => flushPending()).whenComplete(() => _subscription?.resume());
          writing.catchError(fail);
        }
      },
      onError: fail,
      onDone: () {
        writing = writing.then((_) => flushPending());
        writing.then((_) {
          if (!done.isCompleted) {
            done.complete();
          }
        }, onError: fail);
      },
      cancelOnError: true,
    );

    try {
      await done.future;
      if (written < total && !_disposed) {
        throw HttpException('Video download ended at $written of $total bytes');
      }
      if (!_disposed) {
        _log.info('Video buffered: $total bytes');
      }
    } catch (error) {
      if (!_disposed) {
        _failed = true;
        _log.warning('Video buffering stopped', error);
      }
    } finally {
      await _subscription?.cancel().catchError((_) {});
      await writing.catchError((_) {});
      await writer.close().catchError((_) => writer);
      _notify();
    }
  }

  void _notify() {
    final progress = _progress;
    _progress = Completer<void>();
    progress.complete();
  }

  /// Waits until data past [position] is on disk and returns how many bytes are available
  Future<int> waitFor(int position) async {
    while (written <= position) {
      if (_failed || _disposed) {
        throw const FileSystemException('Video buffer unavailable');
      }
      await _progress.future.timeout(const Duration(seconds: 60));
    }
    return written;
  }

  Future<void> dispose() async {
    if (_disposed) {
      return;
    }
    _disposed = true;
    _notify();
    await _subscription?.cancel().catchError((_) {});
    try {
      // give readers a moment to close their handles before deleting
      await Future<void>.delayed(const Duration(milliseconds: 200));
      if (await file.exists()) {
        await file.delete();
      }
    } catch (_) {}
  }
}
