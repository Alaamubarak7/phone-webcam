import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:camera/camera.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

late List<CameraDescription> cameras;

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  try {
    cameras = await availableCameras();
  } catch (_) {
    cameras = [];
  }
  runApp(MaterialApp(
    debugShowCheckedModeBanner: false,
    theme: ThemeData(
      useMaterial3: true,
      colorSchemeSeed: Colors.teal,
      brightness: Brightness.dark,
    ),
    home: const WebcamPage(),
  ));
}

class WebcamPage extends StatefulWidget {
  const WebcamPage({super.key});
  @override
  State<WebcamPage> createState() => _WebcamPageState();
}

class _WebcamPageState extends State<WebcamPage> with WidgetsBindingObserver {
  static const int httpPort = 8080;
  static const int beaconPort = 8081;
  static const MethodChannel _jpegCh = MethodChannel('phonewebcam/jpeg');

  final Map<String, ResolutionPreset> presets = {
    'Max': ResolutionPreset.max,
    '4K': ResolutionPreset.ultraHigh,
    '1080p': ResolutionPreset.veryHigh,
    '720p': ResolutionPreset.high,
  };

  CameraController? _cam;
  HttpServer? _server;
  final List<HttpResponse> _clients = [];
  final Set<HttpResponse> _slowClients = {};
  RawDatagramSocket? _beacon;
  Timer? _beaconTimer;
  Timer? _statsTimer;

  int _camIndex = 0;
  String _preset = '1080p';
  int _fps = 30;
  bool _streaming = false;
  bool _busy = false;
  bool _converting = false;
  bool _torch = false;
  double _zoom = 1, _minZoom = 1, _maxZoom = 1;
  String _status = 'Starting...';
  List<String> _ips = [];
  int _lastSent = 0;
  int _framesOut = 0;
  int _fpsShown = 0;
  int _tick = 0;
  int _inCount = 0, _fpsIn = 0, _slowSkips = 0, _slowShown = 0;
  double _convMs = 0;
  String _path = '-';
  bool _suspended = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _refreshIps();
    _reconfigure();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _stopStream();
    _cam?.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused && !_suspended) {
      _suspended = true;
      _stopStream().then((_) async {
        await _cam?.dispose();
        _cam = null;
        if (mounted) setState(() => _status = 'Paused (app in background)');
      });
    } else if (state == AppLifecycleState.resumed && _suspended) {
      _suspended = false;
      _reconfigure();
    }
  }

  Future<void> _refreshIps() async {
    try {
      final ifs = await NetworkInterface.list(
          type: InternetAddressType.IPv4, includeLoopback: false);
      final ips = [for (final i in ifs) ...i.addresses.map((a) => a.address)];
      if (mounted) setState(() => _ips = ips);
    } catch (_) {}
  }

  Future<CameraController?> _open(ImageFormatGroup fmt) async {
    final c = CameraController(
      cameras[_camIndex],
      presets[_preset]!,
      enableAudio: false,
      imageFormatGroup: fmt,
    );
    try {
      await c.initialize();
      return c;
    } catch (_) {
      await c.dispose();
      return null;
    }
  }

  Future<void> _initCamera() async {
    if (cameras.isEmpty) {
      if (mounted) setState(() => _status = 'No camera found');
      return;
    }
    await _cam?.dispose();
    _cam = null;
    final c = await _open(ImageFormatGroup.jpeg) ??
        await _open(ImageFormatGroup.yuv420);
    if (c == null) {
      if (mounted) {
        setState(() => _status = 'Cannot open camera. Allow camera permission, then reopen the app.');
      }
      return;
    }
    try {
      _minZoom = await c.getMinZoomLevel();
      _maxZoom = await c.getMaxZoomLevel();
      _zoom = _minZoom;
    } catch (_) {
      _minZoom = _maxZoom = _zoom = 1;
    }
    _torch = false;
    if (!mounted) {
      await c.dispose();
      return;
    }
    setState(() {
      _cam = c;
      _status = 'Camera ready';
    });
  }

  Future<void> _reconfigure({bool start = true}) async {
    if (_busy) return;
    _busy = true;
    try {
      await _stopStream();
      await _initCamera();
      if (start && _cam != null) await _startStream();
    } finally {
      _busy = false;
    }
  }

  // ---------------- streaming ----------------

  Future<void> _startStream() async {
    final cam = _cam;
    if (cam == null || _streaming) return;
    try {
      _server = await HttpServer.bind(InternetAddress.anyIPv4, httpPort, shared: true);
    } catch (e) {
      setState(() => _status = 'Port $httpPort is busy: $e');
      return;
    }
    _server!.listen(_onRequest);
    await cam.startImageStream(_onFrame);
    await WakelockPlus.enable();
    await _startBeacon();
    _tick = 0;
    _statsTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      _tick++;
      if (_tick % 5 == 0) _refreshIps();
      if (mounted) {
        setState(() {
          _fpsShown = _framesOut;
          _framesOut = 0;
          _fpsIn = _inCount;
          _inCount = 0;
          _slowShown = _slowSkips;
          _slowSkips = 0;
        });
      }
    });
    if (mounted) setState(() {
      _streaming = true;
      _status = 'Streaming';
    });
  }

  Future<void> _stopStream() async {
    _beaconTimer?.cancel();
    _beaconTimer = null;
    _beacon?.close();
    _beacon = null;
    _statsTimer?.cancel();
    _statsTimer = null;
    if (_cam?.value.isStreamingImages ?? false) {
      try {
        await _cam!.stopImageStream();
      } catch (_) {}
    }
    for (final c in List.of(_clients)) {
      try {
        await c.close();
      } catch (_) {}
    }
    _clients.clear();
    _slowClients.clear();
    try {
      await _server?.close(force: true);
    } catch (_) {}
    _server = null;
    try {
      await WakelockPlus.disable();
    } catch (_) {}
    if (mounted) setState(() => _streaming = false);
  }

  void _onRequest(HttpRequest req) {
    final res = req.response;
    if (req.uri.path == '/video') {
      res.bufferOutput = false;
      res.headers.set(HttpHeaders.contentTypeHeader,
          'multipart/x-mixed-replace; boundary=frame');
      res.headers.set(HttpHeaders.cacheControlHeader, 'no-cache');
      _clients.add(res);
      res.done.catchError((_) {}).whenComplete(() {
        _clients.remove(res);
        _slowClients.remove(res);
      });
    } else {
      res
        ..write('Phone Webcam is running. Video is at /video')
        ..close();
    }
  }

  void _onFrame(CameraImage img) {
    _inCount++;
    if (_clients.isEmpty || _converting) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    final minGap = (1000 / _fps * 0.7).round();
    if (now - _lastSent < minGap) return;
    _lastSent = now;
    if (img.format.group == ImageFormatGroup.jpeg) {
      _path = 'JPEG direct';
      _broadcast(img.planes[0].bytes);
    } else if (img.format.group == ImageFormatGroup.yuv420 &&
        img.planes.length == 3) {
      _convertAndSend(img);
    }
  }

  Future<void> _convertAndSend(CameraImage img) async {
    _converting = true;
    final sw = Stopwatch()..start();
    try {
      final jpg = await _jpegCh.invokeMethod<Uint8List>('yuvToJpeg', {
        'width': img.width,
        'height': img.height,
        'y': img.planes[0].bytes,
        'u': img.planes[1].bytes,
        'v': img.planes[2].bytes,
        'yRow': img.planes[0].bytesPerRow,
        'uvRow': img.planes[1].bytesPerRow,
        'uvPix': img.planes[1].bytesPerPixel ?? 1,
        'quality': 85,
      });
      _path = 'YUV convert';
      _convMs = _convMs * 0.8 + sw.elapsedMilliseconds * 0.2;
      if (jpg != null) _broadcast(jpg);
    } catch (_) {
    } finally {
      _converting = false;
    }
  }

  void _broadcast(Uint8List frame) {
    final head = utf8.encode('--frame\r\nContent-Type: image/jpeg\r\n'
        'Content-Length: ${frame.length}\r\n\r\n');
    for (final c in List.of(_clients)) {
      if (_slowClients.contains(c)) {
        _slowSkips++;
        continue; // drop frame for slow link
      }
      try {
        c.add(head);
        c.add(frame);
        c.add(const [13, 10]);
        _slowClients.add(c);
        c.flush().then((_) {
          _slowClients.remove(c);
        }, onError: (_) {
          _clients.remove(c);
          _slowClients.remove(c);
        });
      } catch (_) {
        _clients.remove(c);
        _slowClients.remove(c);
      }
    }
    _framesOut++;
  }

  // ---------------- Wi-Fi auto discovery beacon ----------------

  Future<void> _startBeacon() async {
    try {
      _beacon = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
      _beacon!.broadcastEnabled = true;
    } catch (_) {
      return;
    }
    _beaconTimer = Timer.periodic(const Duration(seconds: 1), (_) => _sendBeacon());
    _sendBeacon();
  }

  void _sendBeacon() {
    final s = _beacon;
    if (s == null) return;
    final data = utf8.encode('PHONEWEBCAM|Android phone|$httpPort');
    final targets = <String>{'255.255.255.255'};
    for (final ip in _ips) {
      final p = ip.split('.');
      if (p.length == 4) targets.add('${p[0]}.${p[1]}.${p[2]}.255');
    }
    for (final t in targets) {
      try {
        s.send(data, InternetAddress(t), beaconPort);
      } catch (_) {}
    }
  }

  // ---------------- camera controls ----------------

  Future<void> _toggleTorch() async {
    final c = _cam;
    if (c == null) return;
    final next = !_torch;
    try {
      await c.setFlashMode(next ? FlashMode.torch : FlashMode.off);
      setState(() => _torch = next);
    } catch (_) {}
  }

  void _setZoom(double v) {
    setState(() => _zoom = v);
    _cam?.setZoomLevel(v);
  }

  void _tapFocus(TapDownDetails d, BoxConstraints cons) {
    final c = _cam;
    if (c == null) return;
    final p = Offset(d.localPosition.dx / cons.maxWidth,
        d.localPosition.dy / cons.maxHeight);
    try {
      c.setFocusPoint(p);
      c.setExposurePoint(p);
    } catch (_) {}
  }

  // ---------------- UI ----------------

  @override
  Widget build(BuildContext context) {
    final cam = _cam;
    final size = cam?.value.previewSize;
    final res = size == null
        ? ''
        : '${size.width.toInt()}x${size.height.toInt()}';
    final h = MediaQuery.of(context).size.height;
    return Scaffold(
      appBar: AppBar(title: const Text('Phone Webcam'), centerTitle: true),
      body: Column(
        children: [
          Expanded(
            child: cam != null && cam.value.isInitialized
                ? Center(
                    child: CameraPreview(
                      cam,
                      child: LayoutBuilder(
                        builder: (ctx, cons) => GestureDetector(
                          behavior: HitTestBehavior.opaque,
                          onTapDown: (d) => _tapFocus(d, cons),
                        ),
                      ),
                    ),
                  )
                : Center(child: Text(_status, textAlign: TextAlign.center)),
          ),
          ConstrainedBox(
            constraints: BoxConstraints(maxHeight: h * 0.5),
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    _streaming
                        ? 'LIVE  $res  |  ${_fpsShown} fps  |  viewers: ${_clients.length}'
                        : _status,
                    textAlign: TextAlign.center,
                    style: TextStyle(
                        fontWeight: FontWeight.bold,
                        color: _streaming ? Colors.greenAccent : null),
                  ),
                  if (_streaming)
                    Text(
                      'camera in: $_fpsIn fps | sent: $_fpsShown fps | $_path'
                      '${_path.startsWith('YUV') ? ' ${_convMs.toStringAsFixed(0)} ms' : ''}'
                      ' | slow-link drops: $_slowShown',
                      textAlign: TextAlign.center,
                      style: const TextStyle(fontSize: 12),
                    ),
                  const SizedBox(height: 6),
                  if (_ips.isEmpty)
                    const Text('Wi-Fi: not connected. Use a USB cable or turn on Wi-Fi / hotspot.',
                        textAlign: TextAlign.center)
                  else
                    for (final ip in _ips)
                      Text('Wi-Fi / hotspot address:  $ip',
                          textAlign: TextAlign.center),
                  const Text('USB: plug the cable in and choose "USB cable" on the PC app.',
                      textAlign: TextAlign.center),
                  const SizedBox(height: 8),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                    children: [
                      DropdownButton<String>(
                        value: _preset,
                        items: [
                          for (final k in presets.keys)
                            DropdownMenuItem(value: k, child: Text(k))
                        ],
                        onChanged: (v) {
                          final was = _streaming;
                          _preset = v!;
                          _reconfigure(start: was);
                        },
                      ),
                      DropdownButton<int>(
                        value: _fps,
                        items: const [
                          DropdownMenuItem(value: 15, child: Text('15 fps')),
                          DropdownMenuItem(value: 24, child: Text('24 fps')),
                          DropdownMenuItem(value: 30, child: Text('30 fps')),
                          DropdownMenuItem(value: 60, child: Text('60 fps')),
                        ],
                        onChanged: (v) => setState(() => _fps = v!),
                      ),
                      IconButton(
                        tooltip: 'Switch camera',
                        icon: const Icon(Icons.cameraswitch),
                        onPressed: cameras.length < 2
                            ? null
                            : () {
                                final was = _streaming;
                                _camIndex = (_camIndex + 1) % cameras.length;
                                _reconfigure(start: was);
                              },
                      ),
                      IconButton(
                        tooltip: 'Flashlight',
                        icon: Icon(_torch ? Icons.flash_on : Icons.flash_off),
                        onPressed: _toggleTorch,
                      ),
                    ],
                  ),
                  if (_maxZoom > _minZoom)
                    Row(children: [
                      const Icon(Icons.zoom_in),
                      Expanded(
                        child: Slider(
                          value: _zoom.clamp(_minZoom, _maxZoom).toDouble(),
                          min: _minZoom,
                          max: _maxZoom,
                          onChanged: _setZoom,
                        ),
                      ),
                      Text('${_zoom.toStringAsFixed(1)}x'),
                    ]),
                  const SizedBox(height: 4),
                  FilledButton.icon(
                    icon: Icon(_streaming ? Icons.stop : Icons.play_arrow),
                    label: Text(_streaming ? 'Stop streaming' : 'Start streaming'),
                    onPressed: _cam == null
                        ? null
                        : () => _streaming ? _stopStream() : _startStream(),
                  ),
                  const SizedBox(height: 4),
                  const Text('Tip: tap the preview to focus. Keep this app open while using the webcam.',
                      textAlign: TextAlign.center,
                      style: TextStyle(fontSize: 12)),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}
