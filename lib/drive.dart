import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_tts/flutter_tts.dart';
import 'package:geolocator/geolocator.dart';
import 'package:http/http.dart' as http;
import 'package:google_maps_flutter/google_maps_flutter.dart';

const _activity = MethodChannel('speed_activity');
const _key = String.fromEnvironment('GOOGLE_MAPS_API_KEY');

class DrivePage extends StatefulWidget {
  const DrivePage({super.key});
  @override
  State<DrivePage> createState() => _DrivePageState();
}

class _DrivePageState extends State<DrivePage> {
  final _dest = TextEditingController();
  final _tts = FlutterTts();
  StreamSubscription<Position>? _sub;
  List _elements = [];
  List _myCameras = [];
  int? _cameraAt;
  String _sent = '';
  Position? _fetchedAt;
  DateTime _lastTry = DateTime(2000), _lastOver = DateTime(2000);
  final _warned = <int>{};
  bool _moto = true, _busy = false;
  int _speed = 0;
  GoogleMapController? _map;
  List<LatLng> _route = [];
  List _steps = [];
  int _step = 0, _spoken = -1, _toTurn = 0, _left = 0, _total = 1, _seconds = 0;
  double _closest = double.infinity;
  Map? _target;
  List _suggestions = [];
  Timer? _debounce;
  String _turn = '';
  DateTime _lastRoute = DateTime(2000);
  Offset _bubble = const Offset(16, 190);
  int? _limit;
  String _status = 'Chưa bật cảnh báo';

  @override
  void initState() {
    super.initState();
    _loadCameras();
  }

  Future<void> _loadCameras() async {
    try {
      final list =
          jsonDecode(await rootBundle.loadString('assets/cameras.json')) as List;
      final cameras = [
        for (var i = 0; i < list.length; i++)
          {
            'id': -i - 1,
            'lat': (list[i]['lat'] as num).toDouble(),
            'lon': (list[i]['lon'] as num).toDouble(),
            'heading': list[i]['heading'],
          }
      ];
      if (mounted) setState(() => _myCameras = cameras);
    } catch (e) {
      if (mounted) setState(() => _status = 'File cameras.json bị lỗi');
    }
  }

  Iterable get _cameras =>
      _elements.where((e) => e['type'] == 'node').followedBy(_myCameras);

  @override
  void dispose() {
    _debounce?.cancel();
    _sub?.cancel();
    _dest.dispose();
    super.dispose();
  }

  Future<void> _toggle() async {
    if (_sub != null) {
      await _sub!.cancel();
      _sent = '';
      await _activity.invokeMethod('end');
      setState(() {
        _sub = null;
        _status = 'Đã tắt cảnh báo';
      });
      return;
    }
    var p = await Geolocator.checkPermission();
    if (p == LocationPermission.denied) {
      p = await Geolocator.requestPermission();
    }
    if (!await Geolocator.isLocationServiceEnabled() ||
        p == LocationPermission.denied ||
        p == LocationPermission.deniedForever) {
      setState(() => _status = 'Hãy bật quyền Vị trí trong Cài đặt');
      return;
    }
    await _tts.setSharedInstance(true);
    await _tts.setIosAudioCategory(
      IosTextToSpeechAudioCategory.playback,
      [
        IosTextToSpeechAudioCategoryOptions.mixWithOthers,
        IosTextToSpeechAudioCategoryOptions.duckOthers,
      ],
      IosTextToSpeechAudioMode.voicePrompt,
    );
    await _tts.setLanguage('vi-VN');
    await _tts.speak('Đã bật cảnh báo tốc độ');
    _sub = Geolocator.getPositionStream(
      locationSettings: AppleSettings(
        accuracy: LocationAccuracy.bestForNavigation,
        activityType: ActivityType.automotiveNavigation,
        allowBackgroundLocationUpdates: true,
        showBackgroundLocationIndicator: true,
        pauseLocationUpdatesAutomatically: false,
      ),
    ).listen(_onPosition);
    await _activity.invokeMethod('update', {'speed': 0, 'limit': -1, 'camera': -1});
    setState(() => _status = 'Đang lấy vị trí...');
  }

  Future<void> _fetch(Position p) async {
    final now = DateTime.now();
    if (_busy || now.difference(_lastTry).inSeconds < 20) return;
    final last = _fetchedAt;
    if (last != null &&
        Geolocator.distanceBetween(
                last.latitude, last.longitude, p.latitude, p.longitude) <
            400) {
      return;
    }
    _busy = true;
    _lastTry = now;
    final at = '${p.latitude},${p.longitude}';
    final query = '[out:json][timeout:15];('
        'way(around:800,$at)[highway];'
        'node(around:1000,$at)[highway=speed_camera];'
        ');out tags geom;';
    try {
      final r = await http.post(
        Uri.parse('https://overpass-api.de/api/interpreter'),
        headers: {'User-Agent': 'MyPersonalApp/1.0'},
        body: {'data': query},
      ).timeout(const Duration(seconds: 20));
      if (r.statusCode != 200) throw Exception(r.statusCode);
      _elements = jsonDecode(utf8.decode(r.bodyBytes))['elements'];
      _fetchedAt = p;
    } catch (_) {
      if (mounted) setState(() => _status = 'Không tải được dữ liệu đường');
    } finally {
      _busy = false;
    }
  }

  // Khoảng cách (m) từ vị trí hiện tại đến đoạn thẳng a-b.
  double _toSegment(Position p, Map a, Map b) {
    final k = cos(p.latitude * pi / 180) * 111320;
    final ax = (a['lon'] - p.longitude) * k;
    final ay = (a['lat'] - p.latitude) * 111320;
    final dx = (b['lon'] - p.longitude) * k - ax;
    final dy = (b['lat'] - p.latitude) * 111320 - ay;
    final len = dx * dx + dy * dy;
    final t = len == 0 ? 0.0 : (-(ax * dx + ay * dy) / len).clamp(0.0, 1.0);
    return sqrt(pow(ax + t * dx, 2) + pow(ay + t * dy, 2));
  }

  double _angle(double a, double b) => ((a - b + 540) % 360 - 180).abs();

  int? _findLimit(Position p) {
    var best = 30.0;
    Map? road;
    for (final e in _elements.where((e) => e['type'] == 'way')) {
      final g = e['geometry'] as List;
      for (var i = 0; i + 1 < g.length; i++) {
        final d = _toSegment(p, g[i], g[i + 1]);
        if (d >= best) continue;
        // Bỏ qua đường cắt ngang so với hướng đang chạy.
        final bearing = Geolocator.bearingBetween(
            g[i]['lat'], g[i]['lon'], g[i + 1]['lat'], g[i + 1]['lon']);
        final diff = _angle(bearing, p.heading);
        if (p.speed > 3 && diff > 35 && diff < 145) continue;
        best = d;
        road = e['tags'];
      }
    }
    final key = _moto ? 'maxspeed:motorcycle' : 'maxspeed:motorcar';
    return int.tryParse('${road?[key] ?? road?['maxspeed'] ?? ''}');
  }

  void _onPosition(Position p) {
    if (p.accuracy > 50) return;
    _fetch(p);
    final speed = (max(p.speed, 0) * 3.6).round();
    // Dữ liệu quá xa vị trí hiện tại thì không dùng nữa.
    final f = _fetchedAt;
    final fresh = f != null &&
        Geolocator.distanceBetween(
                f.latitude, f.longitude, p.latitude, p.longitude) <
            700;
    final limit = fresh ? _findLimit(p) : null;

    if (limit != null && limit != _limit) {
      _tts.speak('Giới hạn $limit');
    } else if (limit != null &&
        speed > limit + 2 &&
        DateTime.now().difference(_lastOver).inSeconds > 10) {
      _lastOver = DateTime.now();
      _tts.speak('Bạn đang quá tốc độ');
    }

    int? nearest;
    for (final c in _cameras) {
      final d = Geolocator.distanceBetween(
          p.latitude, p.longitude, c['lat'], c['lon']);
      final ahead = _angle(
              Geolocator.bearingBetween(
                  p.latitude, p.longitude, c['lat'], c['lon']),
              p.heading) <
          45;
      // Camera chỉ bắt một chiều: bỏ qua nếu đang đi chiều khác.
      final h = c['heading'];
      if (h != null && _angle((h as num).toDouble(), p.heading) > 45) continue;
      if (d < 400 && ahead && (nearest == null || d < nearest)) {
        nearest = d.round();
      }
      if (d < 400 && ahead && p.speed > 3 && _warned.add(c['id'])) {
        _tts.speak('Phía trước có camera tốc độ');
      }
    }

    _map?.animateCamera(CameraUpdate.newCameraPosition(CameraPosition(
      target: LatLng(p.latitude, p.longitude),
      zoom: 17,
      tilt: 45,
      bearing: max(p.heading, 0),
    )));
    _follow(p);

    setState(() {
      _speed = speed;
      _cameraAt = nearest;
      _limit = limit;
      _status = limit == null ? 'Không có dữ liệu giới hạn' : 'Đang theo dõi';
    });

    // Chỉ gửi ra màn hình xe khi số liệu thay đổi.
    final data = {
      'speed': speed,
      'limit': limit ?? -1,
      'camera': nearest == null ? -1 : (nearest / 10).round() * 10,
    };
    if ('$data' != _sent) {
      _sent = '$data';
      _activity.invokeMethod('update', data);
    }
  }

  void _search(String text) {
    _debounce?.cancel();
    if (text.trim().length < 3) {
      setState(() => _suggestions = []);
      return;
    }
    // Đợi ngừng gõ rồi mới hỏi Google để tiết kiệm lượt.
    _debounce = Timer(const Duration(milliseconds: 600), () async {
      try {
        final p = await Geolocator.getLastKnownPosition();
        final r = await http
            .post(
              Uri.parse(
                  'https://places.googleapis.com/v1/places:autocomplete'),
              headers: {
                'Content-Type': 'application/json',
                'X-Goog-Api-Key': _key,
              },
              body: jsonEncode({
                'input': text,
                'languageCode': 'vi',
                'includedRegionCodes': ['vn'],
                if (p != null)
                  'locationBias': {
                    'circle': {
                      'center': {
                        'latitude': p.latitude,
                        'longitude': p.longitude
                      },
                      'radius': 50000.0,
                    }
                  },
              }),
            )
            .timeout(const Duration(seconds: 10));
        final data = jsonDecode(utf8.decode(r.bodyBytes));
        if (r.statusCode != 200) {
          throw Exception(data['error']?['message'] ?? r.statusCode);
        }
        if (!mounted || text != _dest.text) return;
        setState(() => _suggestions = [
              for (final item in data['suggestions'] ?? [])
                if (item['placePrediction'] != null) item['placePrediction']
            ]);
      } catch (e) {
        if (mounted) setState(() => _turn = 'Lỗi tìm địa chỉ: $e');
      }
    });
  }

  void _select(Map place) {
    _debounce?.cancel();
    _dest.text = place['text']['text'];
    setState(() => _suggestions = []);
    _navigate(null, {'placeId': place['placeId']});
  }

  Future<void> _navigate([Position? from, Map? chosen]) async {
    final typed = _dest.text.trim();
    final target = from != null
        ? _target
        : chosen ?? (typed.isEmpty ? null : {'address': typed});
    if (target == null) return;
    FocusManager.instance.primaryFocus?.unfocus();
    _lastRoute = DateTime.now();
    try {
      if (_sub == null) await _toggle();
      if (_sub == null) return;
      final p = from ?? await Geolocator.getCurrentPosition();
      final r = await http
          .post(
            Uri.parse(
                'https://routes.googleapis.com/directions/v2:computeRoutes'),
            headers: {
              'Content-Type': 'application/json',
              'X-Goog-Api-Key': _key,
              'X-Goog-FieldMask': 'routes.polyline.encodedPolyline,'
                  'routes.legs.steps.navigationInstruction,'
                  'routes.legs.steps.startLocation,'
                  'routes.legs.steps.distanceMeters,'
                  'routes.distanceMeters,routes.duration',
            },
            body: jsonEncode({
              'origin': {
                'location': {
                  'latLng': {
                    'latitude': p.latitude,
                    'longitude': p.longitude
                  }
                }
              },
              'destination': target,
              'travelMode': _moto ? 'TWO_WHEELER' : 'DRIVE',
              'languageCode': 'vi',
              'regionCode': 'vn',
            }),
          )
          .timeout(const Duration(seconds: 20));
      final data = jsonDecode(utf8.decode(r.bodyBytes));
      if (r.statusCode != 200) {
        throw Exception(data['error']?['message'] ?? r.statusCode);
      }
      final route = data['routes'][0];
      setState(() {
        _target = target;
        _route = _decode(route['polyline']['encodedPolyline']);
        _steps = route['legs'][0]['steps'];
        _step = _steps.length > 1 ? 1 : 0;
        _spoken = -1;
        _closest = double.infinity;
        _total = route['distanceMeters'] ?? 1;
        _left = _total;
        _toTurn = _steps.first['distanceMeters'] ?? 0;
        _seconds = int.parse('${route['duration']}'.replaceAll('s', ''));
        _turn = '';
      });
      final first = _steps.first['navigationInstruction']?['instructions'];
      if (first != null) _tts.speak(first);
    } catch (e) {
      if (mounted) setState(() => _turn = 'Không tìm được đường: $e');
    }
  }

  List<LatLng> _decode(String text) {
    var i = 0, lat = 0, lng = 0;
    int next() {
      var shift = 0, value = 0, b = 0;
      do {
        b = text.codeUnitAt(i++) - 63;
        value |= (b & 31) << shift;
        shift += 5;
      } while (b >= 32);
      return value.isOdd ? ~(value >> 1) : value >> 1;
    }

    final points = <LatLng>[];
    while (i < text.length) {
      lat += next();
      lng += next();
      points.add(LatLng(lat / 1e5, lng / 1e5));
    }
    return points;
  }

  void _follow(Position p) {
    if (_route.isEmpty) return;
    final end = _route.last;
    final toEnd = Geolocator.distanceBetween(
        p.latitude, p.longitude, end.latitude, end.longitude);
    if (toEnd < 40) {
      _tts.speak('Bạn đã đến nơi');
      _stopRoute();
      return;
    }
    if (_step < _steps.length) {
      final at = _steps[_step]['startLocation']['latLng'];
      final d = Geolocator.distanceBetween(
          p.latitude, p.longitude, at['latitude'], at['longitude']);
      _closest = min(_closest, d);
      _toTurn = d.round();
      final text = _steps[_step]['navigationInstruction']?['instructions'];
      if (d < 150 && _spoken != _step && text != null) {
        _spoken = _step;
        _tts.speak(text);
      }
      // Đã qua ngã rẽ: chuyển sang chỉ dẫn kế tiếp.
      if (d < 30 || (_closest < 80 && d > _closest + 40)) {
        _step++;
        _closest = double.infinity;
      }
    } else {
      _toTurn = toEnd.round();
    }
    _left = _toTurn;
    for (var i = _step; i < _steps.length; i++) {
      _left += (_steps[i]['distanceMeters'] ?? 0) as int;
    }
    // Đi lệch đường thì tìm lại, tối đa 30 giây một lần.
    if (_route.length < 2 ||
        DateTime.now().difference(_lastRoute).inSeconds < 30) {
      return;
    }
    Map point(LatLng l) => {'lat': l.latitude, 'lon': l.longitude};
    for (var i = 0; i + 1 < _route.length; i++) {
      if (_toSegment(p, point(_route[i]), point(_route[i + 1])) < 70) return;
    }
    _navigate(p);
  }

  void _stopRoute() {
    setState(() {
      _route = [];
      _steps = [];
      _target = null;
      _turn = '';
      _dest.clear();
    });
  }

  String _meters(int m) =>
      m >= 1000 ? '${(m / 1000).toStringAsFixed(1)} km' : '$m m';

  IconData get _arrow {
    final m = _step < _steps.length
        ? '${_steps[_step]['navigationInstruction']?['maneuver']}'
        : 'ARRIVE';
    if (m == 'ARRIVE') return Icons.flag;
    if (m.startsWith('UTURN')) return Icons.u_turn_left;
    if (m.startsWith('ROUNDABOUT')) return Icons.roundabout_right;
    if (m.endsWith('LEFT')) return Icons.turn_left;
    if (m.endsWith('RIGHT')) return Icons.turn_right;
    return Icons.straight;
  }

  Widget _banner() => Card(
        color: Colors.green.shade800,
        child: ListTile(
          textColor: Colors.white,
          iconColor: Colors.white,
          leading: Icon(_arrow, size: 44),
          title: Text(
            _meters(_toTurn),
            style: const TextStyle(fontSize: 28, fontWeight: FontWeight.bold),
          ),
          subtitle: Text(_step < _steps.length
              ? (_steps[_step]['navigationInstruction']?['instructions']) ??
                  'Đi tiếp'
              : 'Đến điểm đến'),
        ),
      );

  @override
  Widget build(BuildContext context) {
    if (_key.isEmpty) {
      return const Center(child: Text('Chưa có Google Maps API key'));
    }
    final over = _limit != null && _speed > _limit!;
    return Stack(
      children: [
        GoogleMap(
          initialCameraPosition:
              const CameraPosition(target: LatLng(10.98, 106.65), zoom: 11),
          onMapCreated: (c) => _map = c,
          myLocationEnabled: _sub != null,
          padding: const EdgeInsets.only(top: 170, bottom: 60),
          markers: {
            for (final c in _cameras)
              Marker(
                markerId: MarkerId('${c['id']}'),
                position: LatLng(c['lat'], c['lon']),
                infoWindow: const InfoWindow(title: 'Camera tốc độ'),
              ),
          },
          polylines: {
            Polyline(
              polylineId: const PolylineId('route'),
              points: _route,
              color: Colors.blue,
              width: 6,
            ),
          },
        ),
        Positioned(
          left: _bubble.dx,
          top: _bubble.dy,
          child: GestureDetector(
            onPanUpdate: (d) => setState(() {
              final size = MediaQuery.sizeOf(context);
              _bubble = Offset(
                (_bubble.dx + d.delta.dx).clamp(0.0, size.width - 92),
                (_bubble.dy + d.delta.dy).clamp(0.0, size.height - 300),
              );
            }),
            child: Container(
              width: 92,
              height: 92,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: over ? Colors.red : Colors.white,
                border: Border.all(color: Colors.red, width: 6),
              ),
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Text(
                    '${_limit ?? '--'}',
                    style: TextStyle(
                      fontSize: 28,
                      fontWeight: FontWeight.bold,
                      color: over ? Colors.white : Colors.black,
                    ),
                  ),
                  Text(
                    _cameraAt == null ? '$_speed km/h' : '📷 $_cameraAt m',
                    style: TextStyle(
                        color: over ? Colors.white : Colors.black87),
                  ),
                ],
              ),
            ),
          ),
        ),
        Positioned(
          left: 8,
          right: 8,
          top: 8,
          child: _route.isNotEmpty ? _banner() : Card(
            child: Padding(
              padding: const EdgeInsets.all(8),
              child: Column(
                children: [
                  TextField(
                    controller: _dest,
                    textInputAction: TextInputAction.search,
                    onChanged: _search,
                    decoration: InputDecoration(
                      hintText: 'Nhập điểm đến',
                      suffixIcon: IconButton(
                        icon: const Icon(Icons.search),
                        onPressed: _navigate,
                      ),
                    ),
                    onSubmitted: (_) => _navigate(),
                  ),
                  if (_suggestions.isNotEmpty)
                    ConstrainedBox(
                      constraints: const BoxConstraints(maxHeight: 220),
                      child: ListView(
                        shrinkWrap: true,
                        padding: EdgeInsets.zero,
                        children: [
                          for (final place in _suggestions)
                            ListTile(
                              dense: true,
                              leading: const Icon(Icons.place_outlined),
                              title: Text(place['text']['text']),
                              onTap: () => _select(place),
                            ),
                        ],
                      ),
                    ),
                  const SizedBox(height: 8),
                  SegmentedButton<bool>(
                    segments: const [
                      ButtonSegment(value: true, label: Text('Xe máy')),
                      ButtonSegment(value: false, label: Text('Ô tô')),
                    ],
                    selected: {_moto},
                    onSelectionChanged: (v) =>
                        setState(() => _moto = v.first),
                  ),
                  Text(_turn.isEmpty ? _status : _turn),
                ],
              ),
            ),
          ),
        ),
        if (_route.isNotEmpty)
          Positioned(
            left: 8,
            right: 8,
            bottom: 72,
            child: Card(
              child: ListTile(
                title: Text(
                    'Còn ${_meters(_left)} · ${(_seconds * _left / max(_total, 1) / 60).ceil()} phút'),
                trailing: TextButton(
                    onPressed: _stopRoute, child: const Text('Dừng')),
              ),
            ),
          ),
        Positioned(
          left: 16,
          bottom: 16,
          child: FilledButton(
            onPressed: _toggle,
            child: Text(_sub == null ? 'Bật cảnh báo' : 'Tắt cảnh báo'),
          ),
        ),
      ],
    );
  }
}
