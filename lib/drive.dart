import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter_tts/flutter_tts.dart';
import 'package:geolocator/geolocator.dart';
import 'package:http/http.dart' as http;
import 'package:url_launcher/url_launcher.dart';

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
  Position? _fetchedAt;
  DateTime _lastTry = DateTime(2000), _lastOver = DateTime(2000);
  final _warned = <int>{};
  bool _moto = true, _busy = false;
  int _speed = 0;
  int? _limit;
  String _status = 'Chưa bật cảnh báo';

  @override
  void dispose() {
    _sub?.cancel();
    _dest.dispose();
    super.dispose();
  }

  Future<void> _toggle() async {
    if (_sub != null) {
      await _sub!.cancel();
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

    for (final c in _elements.where((e) => e['type'] == 'node')) {
      final d = Geolocator.distanceBetween(
          p.latitude, p.longitude, c['lat'], c['lon']);
      final ahead = _angle(
              Geolocator.bearingBetween(
                  p.latitude, p.longitude, c['lat'], c['lon']),
              p.heading) <
          45;
      if (d < 400 && ahead && p.speed > 3 && _warned.add(c['id'])) {
        _tts.speak('Phía trước có camera tốc độ');
      }
    }

    setState(() {
      _speed = speed;
      _limit = limit;
      _status = limit == null ? 'Không có dữ liệu giới hạn' : 'Đang theo dõi';
    });
  }

  Future<void> _navigate() async {
    final text = _dest.text.trim();
    if (text.isEmpty) return;
    if (_sub == null) await _toggle();
    final uri = Uri.https('www.google.com', '/maps/dir/', {
      'api': '1',
      'destination': text,
      'travelmode': _moto ? 'two-wheeler' : 'driving',
      'dir_action': 'navigate',
    });
    await launchUrl(uri, mode: LaunchMode.externalApplication);
  }

  @override
  Widget build(BuildContext context) {
    final over = _limit != null && _speed > _limit!;
    return ListView(
      padding: const EdgeInsets.all(24),
      children: [
        SegmentedButton<bool>(
          segments: const [
            ButtonSegment(value: true, label: Text('Xe máy')),
            ButtonSegment(value: false, label: Text('Ô tô')),
          ],
          selected: {_moto},
          onSelectionChanged: (v) => setState(() => _moto = v.first),
        ),
        const SizedBox(height: 24),
        Text(
          '$_speed km/h',
          textAlign: TextAlign.center,
          style: TextStyle(
            fontSize: 56,
            fontWeight: FontWeight.bold,
            color: over ? Colors.red : null,
          ),
        ),
        Text('Giới hạn: ${_limit ?? '--'}', textAlign: TextAlign.center),
        Text(_status, textAlign: TextAlign.center),
        const SizedBox(height: 24),
        TextField(
          controller: _dest,
          decoration: const InputDecoration(labelText: 'Điểm đến'),
          onSubmitted: (_) => _navigate(),
        ),
        const SizedBox(height: 12),
        FilledButton(
          onPressed: _navigate,
          child: const Text('Chỉ đường bằng Google Maps'),
        ),
        OutlinedButton(
          onPressed: _toggle,
          child: Text(_sub == null ? 'Bật cảnh báo' : 'Tắt cảnh báo'),
        ),
        const SizedBox(height: 12),
        const Text(
          'Dữ liệu © OpenStreetMap, có thể thiếu hoặc sai. '
          'Luôn làm theo biển báo thực tế.',
          textAlign: TextAlign.center,
        ),
      ],
    );
  }
}
