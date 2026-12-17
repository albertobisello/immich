import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:immich_mobile/widgets/photo_view/photo_view.dart';

/// Shows an Ultra HDR photo (with a gain map) in real HDR on Android 14+.
///
/// Flutter renders SDR only, so a native Android image view is stacked over the Flutter photo and
/// kept aligned with the PhotoView zoom and pan. Local photos are read from the phone; remote-only
/// photos are downloaded from [originalUrl], because the server's previews have no gain map.
/// Renders nothing for SDR photos or devices without an HDR screen.
class HdrOverlay extends StatefulWidget {
  final String? localId;
  final String? originalUrl;
  final ValueGetter<PhotoViewControllerBase?> controller;
  final Size viewportSize;

  const HdrOverlay({
    super.key,
    this.localId,
    this.originalUrl,
    required this.controller,
    required this.viewportSize,
  }) : assert(localId != null || originalUrl != null);

  String get sourceKey => localId ?? originalUrl!;

  static const _channel = MethodChannel('immich/hdr_image');
  static const _viewType = 'immich/hdr_image_view';

  @override
  State<HdrOverlay> createState() => _HdrOverlayState();
}

class _HdrOverlayState extends State<HdrOverlay> {
  bool _isHdr = false;
  int? _viewId;
  PhotoViewControllerBase? _controller;
  StreamSubscription<PhotoViewControllerValue>? _subscription;
  (double, double, double)? _lastSent;

  @override
  void initState() {
    super.initState();
    unawaited(_prepare());
  }

  @override
  void didUpdateWidget(HdrOverlay oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.sourceKey != widget.sourceKey) {
      _release(oldWidget.sourceKey);
      _detach();
      _viewId = null;
      setState(() => _isHdr = false);
      unawaited(_prepare());
    }
  }

  @override
  void dispose() {
    _detach();
    _release(widget.sourceKey);
    super.dispose();
  }

  Future<void> _prepare() async {
    if (!Platform.isAndroid) {
      return;
    }
    final key = widget.sourceKey;
    final isHdr = await HdrOverlay._channel
        .invokeMethod<bool>('prepare', {'localId': widget.localId, 'url': widget.originalUrl})
        .catchError((_) => false);
    if (mounted && isHdr == true && key == widget.sourceKey) {
      setState(() => _isHdr = true);
    }
  }

  void _release(String key) {
    unawaited(HdrOverlay._channel.invokeMethod('release', {'key': key}).catchError((_) => null));
  }

  void _detach() {
    unawaited(_subscription?.cancel());
    _subscription = null;
    _controller = null;
    _lastSent = null;
  }

  void _onViewCreated(int id) {
    _viewId = id;
    _attachWhenReady();
  }

  void _attachWhenReady() {
    if (!mounted || _viewId == null) {
      return;
    }
    final controller = widget.controller();
    if (controller != _controller) {
      _detach();
      _controller = controller;
      _subscription = controller?.outputStateStream.listen(_send);
    }
    if (controller?.scaleBoundaries != null) {
      _send(controller!.value);
    }
    WidgetsBinding.instance.addPostFrameCallback((_) => _attachWhenReady());
  }

  void _send(PhotoViewControllerValue value) {
    final viewId = _viewId;
    final boundaries = _controller?.scaleBoundaries;
    final scale = value.scale;
    if (!mounted || viewId == null || boundaries == null || scale == null) {
      return;
    }
    final viewport = boundaries.outerSize.isEmpty ? widget.viewportSize : boundaries.outerSize;
    final width = boundaries.childSize.width * scale;
    final height = boundaries.childSize.height * scale;
    final left = viewport.width / 2 + value.position.dx - width / 2;
    final top = viewport.height / 2 + value.position.dy - height / 2;

    final ratio = MediaQuery.devicePixelRatioOf(context);
    final transform = (width * ratio, left * ratio, top * ratio);
    if (transform == _lastSent) {
      return;
    }
    _lastSent = transform;
    unawaited(
      HdrOverlay._channel
          .invokeMethod('setTransform', {
            'viewId': viewId,
            'width': transform.$1,
            'left': transform.$2,
            'top': transform.$3,
          })
          .catchError((_) => null),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (!_isHdr) {
      return const SizedBox.shrink();
    }
    // Hybrid composition keeps the real Android view in the window, so Android applies the gain
    // map. Texture-based platform views would go through Flutter's SDR renderer again.
    return IgnorePointer(
      child: PlatformViewLink(
        key: ValueKey(widget.sourceKey),
        viewType: HdrOverlay._viewType,
        surfaceFactory: (context, controller) => AndroidViewSurface(
          controller: controller as AndroidViewController,
          gestureRecognizers: const <Factory<OneSequenceGestureRecognizer>>{},
          hitTestBehavior: PlatformViewHitTestBehavior.transparent,
        ),
        onCreatePlatformView: (params) {
          final controller = PlatformViewsService.initExpensiveAndroidView(
            id: params.id,
            viewType: HdrOverlay._viewType,
            layoutDirection: TextDirection.ltr,
            creationParams: {'key': widget.sourceKey},
            creationParamsCodec: const StandardMessageCodec(),
            onFocus: () => params.onFocusChanged(true),
          );
          controller
            ..addOnPlatformViewCreatedListener(params.onPlatformViewCreated)
            ..addOnPlatformViewCreatedListener(_onViewCreated);
          unawaited(controller.create());
          return controller;
        },
      ),
    );
  }
}
