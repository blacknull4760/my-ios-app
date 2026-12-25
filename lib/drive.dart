import 'dart:async';
import 'dart:convert';
import 'dart:io' show exit;
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_tts/flutter_tts.dart';
import 'package:geolocator/geolocator.dart';
import 'package:http/http.dart' as http;
import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _activity = MethodChannel('speed_activity');
const _agent = {'User-Agent': 'MyPersonalApp/1.0'};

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
  bool _mute = false, _showBubble = true, _followMe = true;
  double _size = 92;
  int _tolerance = 2;
  String _sent = '';
  Position? _fetchedAt;
  DateTime _lastTry = DateTime(2000), _lastOver = DateTime(2000);
  final _warned = <int>{};
  bool _moto = true, _busy = false;
  int _speed = 0;
  final _controller = MapController();
  bool _ready = false;
  LatLng? _here;
  List<LatLng> _route = [];
  List _steps = [];
  int _step = 0, _spoken = -1, _toTurn = 0, _left = 0, _total = 1, _seconds = 0;
  double _closest = double.infinity;
  Map? _target;
  List _suggestions = [];
  List _saved = [];
  final _start = TextEditingController();
  Map? _from; // null = vị trí hiện tại
  bool _editingFrom = false, _noToll = false, _noFerry = false;
  List<Map> _options = [];
  int _picked = 0;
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
    _restore();
    _locate();
  }

  static const _official =
      'https://raw.githubusercontent.com/vungoduyhd/vn-road-data/main/Tools/cameras/vn_official.tsv';

  // Camera phạt nguội: dùng bản kèm theo app, rồi thay bằng bản mới trên mạng.
  Future<void> _loadCameras() async {
    var mine = [];
    try {
      mine =
          jsonDecode(await rootBundle.loadString('assets/cameras.json')) as List;
    } catch (_) {}
    void show(List official) {
      if (!mounted) return;
      final all = [...official, ...mine];
      setState(() => _myCameras = [
            for (var i = 0; i < all.length; i++)
              {
                ...all[i] as Map,
                'id': -i - 1,
                'lat': (all[i]['lat'] as num).toDouble(),
                'lon': (all[i]['lon'] as num).toDouble(),
              }
          ]);
    }

    try {
      show(_parse(await rootBundle.loadString('assets/vn_official.tsv')));
      final r = await http
          .get(Uri.parse(_official), headers: _agent)
          .timeout(const Duration(seconds: 15));
      if (r.statusCode == 200) {
        final fresh = _parse(utf8.decode(r.bodyBytes));
        if (fresh.length > 100) show(fresh);
      }
    } catch (_) {}
  }

  List _parse(String text) {
    final rows = [];
    for (final line in const LineSplitter().convert(text)) {
      final f = line.split('\t');
      if (line.startsWith('#') || f.length < 7) continue;
      final lat = double.tryParse(f[1]), lon = double.tryParse(f[2]);
      if (lat == null || lon == null) continue;
      rows.add({
        'kind': f[0],
        'lat': lat,
        'lon': lon,
        'heading': double.tryParse(f[3]),
        'name': f[6],
      });
    }
    return rows;
  }

  String _label(String? kind) => switch (kind) {
        'redLightCamera' => 'camera đèn đỏ',
        'trafficCamera' => 'camera phạt nguội',
        _ => 'camera tốc độ',
      };

  Iterable get _cameras =>
      _elements.where((e) => e['type'] == 'node').followedBy(_myCameras);

  @override
  void dispose() {
    _debounce?.cancel();
    _sub?.cancel();
    _dest.dispose();
    _start.dispose();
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
    _say('Đã bật cảnh báo tốc độ');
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
      _say('Giới hạn $limit');
    } else if (limit != null &&
        speed > limit + _tolerance &&
        DateTime.now().difference(_lastOver).inSeconds > 10) {
      _lastOver = DateTime.now();
      _say('Bạn đang quá tốc độ');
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
        _say('Phía trước có ${_label(c['kind'])}');
      }
    }

    _here = LatLng(p.latitude, p.longitude);
    if (_followMe && _ready) _controller.move(_here!, 17);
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

  Future<List> _places(String text) async {
    final p = await Geolocator.getLastKnownPosition();
    final uri = Uri.https('photon.komoot.io', '/api/', {
      'q': text,
      'limit': '6',
      'bbox': '102.1,8.1,109.6,23.4',
      if (p != null) 'lat': '${p.latitude}',
      if (p != null) 'lon': '${p.longitude}',
    });
    final r = await http
        .get(uri, headers: _agent)
        .timeout(const Duration(seconds: 10));
    if (r.statusCode != 200) throw Exception('Lỗi ${r.statusCode}');
    final data = jsonDecode(utf8.decode(r.bodyBytes));
    return [
      for (final f in data['features'])
        {
          'name': <String>{
            for (final k in [
              'name', 'housenumber', 'street', 'district', 'city', 'state'
            ])
              if (f['properties'][k] != null) '${f['properties'][k]}'
          }.join(', '),
          'lat': f['geometry']['coordinates'][1],
          'lon': f['geometry']['coordinates'][0],
        }
    ];
  }

  // Địa điểm đã lưu (gắn sao) và 8 nơi tìm gần đây.
  Future<void> _restore() async {
    final prefs = await SharedPreferences.getInstance();
    if (!mounted) return;
    setState(() {
      _saved = jsonDecode(prefs.getString('places') ?? '[]') as List;
      _moto = prefs.getBool('moto') ?? true;
    });
  }

  Future<void> _persist() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('places', jsonEncode(_saved));
    await prefs.setBool('moto', _moto);
  }

  void _remember(Map place, {bool? star}) {
    final old = _saved.where((e) => e['name'] == place['name']).toList();
    final fav = star ?? (old.isNotEmpty && old.first['fav'] == true);
    final all = [
      {...place, 'fav': fav},
      ..._saved.where((e) => e['name'] != place['name']),
    ];
    setState(() => _saved = [
          ...all.where((e) => e['fav'] == true),
          ...all.where((e) => e['fav'] != true).take(8),
        ]);
    _persist();
  }

  Future<void> _locate() async {
    try {
      var permission = await Geolocator.checkPermission();
      if (permission == LocationPermission.denied) {
        permission = await Geolocator.requestPermission();
      }
      final p = await Geolocator.getCurrentPosition();
      if (!mounted) return;
      setState(() => _here = LatLng(p.latitude, p.longitude));
      if (_ready) _controller.move(_here!, 16);
    } catch (_) {
      if (mounted) setState(() => _status = 'Chưa lấy được vị trí');
    }
  }

  Future<void> _nearby(String label, String filter) async {
    setState(() => _turn = 'Đang tìm $label...');
    try {
      final p = await Geolocator.getCurrentPosition();
      final r = await http.post(
        Uri.parse('https://overpass-api.de/api/interpreter'),
        headers: _agent,
        body: {
          'data': '[out:json][timeout:15];'
              'nwr(around:5000,${p.latitude},${p.longitude})[$filter];'
              'out center 40;'
        },
      ).timeout(const Duration(seconds: 20));
      if (r.statusCode != 200) throw Exception('Lỗi ${r.statusCode}');
      final found = [
        for (final e in jsonDecode(utf8.decode(r.bodyBytes))['elements'])
          {
            'name': e['tags']['name'] ?? label,
            'lat': e['lat'] ?? e['center']['lat'],
            'lon': e['lon'] ?? e['center']['lon'],
          }
      ];
      double far(Map e) => Geolocator.distanceBetween(
          p.latitude, p.longitude, e['lat'], e['lon']);
      found.sort((a, b) => far(a).compareTo(far(b)));
      if (!mounted) return;
      setState(() {
        _suggestions = found.take(10).toList();
        _turn = found.isEmpty ? 'Không có $label trong 5 km' : '';
      });
    } catch (e) {
      if (mounted) setState(() => _turn = 'Không tìm được: $e');
    }
  }

  void _search(String text) {
    _debounce?.cancel();
    if (text.trim().length < 3) {
      setState(() => _suggestions = text.isEmpty ? _saved : []);
      return;
    }
    _debounce = Timer(const Duration(milliseconds: 800), () async {
      try {
        final found = await _places(text);
        if (mounted && text == (_editingFrom ? _start : _dest).text) {
          setState(() => _suggestions = found);
        }
      } catch (e) {
        if (mounted) setState(() => _turn = 'Lỗi tìm địa chỉ: $e');
      }
    });
  }

  void _select(Map place) {
    _debounce?.cancel();
    if (_editingFrom) {
      _start.text = place['name'];
      _remember(place);
      setState(() {
        _from = place;
        _editingFrom = false;
        _suggestions = [];
      });
      if (_dest.text.isNotEmpty) _navigate();
      return;
    }
    _dest.text = place['name'];
    _remember(place);
    setState(() => _suggestions = []);
    _navigate(null, place);
  }

  Future<Map> _find(String text) async {
    final found = await _places(text);
    if (found.isEmpty) throw Exception('Không tìm thấy: $text');
    return found.first as Map;
  }

  // from != null: tự tìm lại đường khi đi lệch.
  Future<void> _navigate([Position? from, Map? chosen]) async {
    final typed = _dest.text.trim();
    if (from != null ? _target == null : chosen == null && typed.isEmpty) {
      return;
    }
    FocusManager.instance.primaryFocus?.unfocus();
    _lastRoute = DateTime.now();
    try {
      final target = from != null ? _target! : chosen ?? await _find(typed);
      Map origin;
      final startText = _start.text.trim();
      if (from == null && startText.isNotEmpty) {
        origin = _from ?? await _find(startText);
        _from = origin;
      } else {
        final p = from ?? await Geolocator.getCurrentPosition();
        origin = {'lat': p.latitude, 'lon': p.longitude};
      }
      final r = await http
          .post(
            Uri.parse('https://valhalla1.openstreetmap.de/route'),
            headers: {..._agent, 'Content-Type': 'application/json'},
            body: jsonEncode({
              'locations': [
                {'lat': origin['lat'], 'lon': origin['lon']},
                {'lat': target['lat'], 'lon': target['lon']},
              ],
              'costing': _moto ? 'motor_scooter' : 'auto',
              'costing_options': {
                _moto ? 'motor_scooter' : 'auto': {
                  if (_noToll) 'use_tolls': 0,
                  if (_noFerry) 'use_ferry': 0,
                }
              },
              'alternates': 2,
              'units': 'kilometers',
            }),
          )
          .timeout(const Duration(seconds: 20));
      final data = jsonDecode(utf8.decode(r.bodyBytes));
      if (r.statusCode != 200) throw Exception(data['error'] ?? r.statusCode);
      final options = <Map>[
        for (final item in [data, ...(data['alternates'] ?? [])])
          _toOption(item['trip'])
      ];
      if (!mounted) return;
      setState(() {
        _suggestions = [];
        _target = target;
        _options = options;
        _picked = 0;
        _turn = '';
      });
      if (from != null) {
        await _begin();
      } else {
        _preview();
      }
    } catch (e) {
      if (!mounted) return;
      setState(() => _turn = 'Không tìm được đường');
      if (from == null) {
        showDialog<void>(
          context: context,
          builder: (c) => AlertDialog(
            title: const Text('Không tìm được đường'),
            content: SingleChildScrollView(child: SelectableText('$e')),
            actions: [
              TextButton(
                  onPressed: () => Navigator.pop(c),
                  child: const Text('Đóng')),
            ],
          ),
        );
      }
    }
  }

  Map _toOption(Map trip) {
    final leg = trip['legs'][0];
    final route = _decode(leg['shape']);
    return {
      'route': route,
      'steps': [
        for (final m in leg['maneuvers'])
          _toStep(m, route[m['begin_shape_index']])
      ],
      'total': (trip['summary']['length'] * 1000).round(),
      'seconds': (trip['summary']['time'] as num).round(),
    };
  }

  // Thu bản đồ cho vừa tuyến đang chọn.
  void _preview() {
    if (!_ready || _options.isEmpty) return;
    _followMe = false;
    _controller.fitCamera(CameraFit.coordinates(
      coordinates: _options[_picked]['route'] as List<LatLng>,
      padding: const EdgeInsets.fromLTRB(40, 200, 40, 240),
    ));
  }

  Future<void> _begin() async {
    if (_sub == null) await _toggle();
    if (_sub == null || _options.isEmpty) return;
    final option = _options[_picked];
    setState(() {
      _route = option['route'] as List<LatLng>;
      _steps = option['steps'] as List;
      _options = [];
      _followMe = true;
      _step = _steps.length > 1 ? 1 : 0;
      _spoken = -1;
      _closest = double.infinity;
      _total = option['total'];
      _left = _total;
      _toTurn = _steps.first['distanceMeters'];
      _seconds = option['seconds'];
    });
    _say(_steps.first['navigationInstruction']['instructions']);
  }

  // Đổi chỉ dẫn của Valhalla sang tiếng Việt.
  Map _toStep(Map m, LatLng at) {
    const turns = {
      9: ('Chếch phải', 'TURN_SLIGHT_RIGHT'),
      10: ('Rẽ phải', 'TURN_RIGHT'),
      11: ('Ngoặt phải', 'TURN_SHARP_RIGHT'),
      12: ('Quay đầu', 'UTURN_RIGHT'),
      13: ('Quay đầu', 'UTURN_LEFT'),
      14: ('Ngoặt trái', 'TURN_SHARP_LEFT'),
      15: ('Rẽ trái', 'TURN_LEFT'),
      16: ('Chếch trái', 'TURN_SLIGHT_LEFT'),
      18: ('Vào nhánh bên phải', 'RAMP_RIGHT'),
      19: ('Vào nhánh bên trái', 'RAMP_LEFT'),
      20: ('Ra ở lối bên phải', 'RAMP_RIGHT'),
      21: ('Ra ở lối bên trái', 'RAMP_LEFT'),
      23: ('Đi về bên phải', 'KEEP_RIGHT'),
      24: ('Đi về bên trái', 'KEEP_LEFT'),
      26: ('Vào vòng xoay', 'ROUNDABOUT'),
      27: ('Ra khỏi vòng xoay', 'ROUNDABOUT'),
    };
    final type = m['type'] as int;
    final turn = type >= 4 && type <= 6
        ? ('Đến điểm đến', 'ARRIVE')
        : turns[type] ?? ('Đi thẳng', 'STRAIGHT');
    final road = (m['street_names'] as List?)?.first;
    final exit = type == 26 ? m['roundabout_exit_count'] : null;
    return {
      'startLocation': {
        'latLng': {'latitude': at.latitude, 'longitude': at.longitude}
      },
      'distanceMeters': ((m['length'] as num) * 1000).round(),
      'navigationInstruction': {
        'instructions': '${turn.$1}'
            '${exit == null ? '' : ', đi lối ra thứ $exit'}'
            '${road == null ? '' : ' vào $road'}',
        'maneuver': turn.$2,
      },
    };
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
      points.add(LatLng(lat / 1e6, lng / 1e6));
    }
    return points;
  }

  void _follow(Position p) {
    if (_route.isEmpty) return;
    final end = _route.last;
    final toEnd = Geolocator.distanceBetween(
        p.latitude, p.longitude, end.latitude, end.longitude);
    if (toEnd < 40) {
      _say('Bạn đã đến nơi');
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
        _say(text);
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

  void _say(String text) {
    if (!_mute) _tts.speak(text);
  }

  Future<void> _quit() async {
    await _sub?.cancel();
    await _activity.invokeMethod('end');
    exit(0);
  }

  void _zoom(double step) {
    if (!_ready) return;
    _controller.move(
        _controller.camera.center, _controller.camera.zoom + step);
  }

  void _openTools() {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (c) => StatefulBuilder(builder: (c, refresh) {
        void change(VoidCallback fn) {
          setState(fn);
          refresh(() {});
        }

        Widget toggle(String label, bool value, void Function(bool) set) =>
            SwitchListTile(
              title: Text(label),
              value: value,
              onChanged: (v) => change(() => set(v)),
            );

        return SafeArea(
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                toggle('Tắt giọng đọc', _mute, (v) => _mute = v),
                toggle('Hiện bong bóng', _showBubble, (v) => _showBubble = v),
                Text('Cỡ bong bóng: ${_size.round()}'),
                Slider(
                  min: 72,
                  max: 140,
                  value: _size,
                  onChanged: (v) => change(() => _size = v),
                ),
                Text('Đọc cảnh báo khi vượt hơn $_tolerance km/h'),
                Slider(
                  max: 10,
                  divisions: 10,
                  value: _tolerance.toDouble(),
                  onChanged: (v) => change(() => _tolerance = v.round()),
                ),
                TextButton(
                  onPressed: () =>
                      change(() => _bubble = const Offset(16, 190)),
                  child: const Text('Đặt lại vị trí bong bóng'),
                ),
                ListTile(
                  leading: const Icon(Icons.power_settings_new,
                      color: Colors.red),
                  title: const Text('Thoát app'),
                  onTap: _quit,
                ),
              ],
            ),
          ),
        );
      }),
    );
  }

  void _stopRoute() {
    setState(() {
      _route = [];
      _steps = [];
      _target = null;
      _options = [];
      _from = null;
      _start.clear();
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
    final over = _limit != null && _speed > _limit!;
    return Stack(
      children: [
        FlutterMap(
          mapController: _controller,
          options: MapOptions(
            initialCenter: const LatLng(10.98, 106.65),
            initialZoom: 12,
            onMapReady: () {
              _ready = true;
              if (_here != null) _controller.move(_here!, 16);
            },
            onLongPress: (_, point) => setState(() => _suggestions = [
                  {
                    'name': 'Điểm đã chọn '
                        '(${point.latitude.toStringAsFixed(5)}, '
                        '${point.longitude.toStringAsFixed(5)})',
                    'lat': point.latitude,
                    'lon': point.longitude,
                  }
                ]),
            onPositionChanged: (camera, byHand) {
              if (byHand) _followMe = false;
            },
          ),
          children: [
            TileLayer(
              urlTemplate: 'https://tile.openstreetmap.org/{z}/{x}/{y}.png',
              userAgentPackageName: 'com.personal.myIosApp',
            ),
            if (_route.isNotEmpty)
              PolylineLayer(polylines: [
                Polyline(points: _route, color: Colors.blue, strokeWidth: 6),
              ]),
            if (_options.isNotEmpty)
              PolylineLayer(polylines: [
                for (var i = 0; i < _options.length; i++)
                  if (i != _picked)
                    Polyline(
                        points: _options[i]['route'] as List<LatLng>,
                        color: Colors.grey,
                        strokeWidth: 5),
                Polyline(
                    points: _options[_picked]['route'] as List<LatLng>,
                    color: Colors.blue,
                    strokeWidth: 7),
              ]),
            MarkerLayer(markers: [
              for (final c in _cameras)
                Marker(
                  point: LatLng(c['lat'], c['lon']),
                  child: Tooltip(
                    message: '${c['name'] ?? _label(c['kind'])}',
                    triggerMode: TooltipTriggerMode.tap,
                    child:
                        const Icon(Icons.photo_camera, color: Colors.red),
                  ),
                ),
              if (_route.isNotEmpty)
                Marker(
                  point: _route.last,
                  child: const Icon(Icons.flag, color: Colors.green, size: 30),
                ),
              if (_here != null)
                Marker(
                  point: _here!,
                  child: const Icon(Icons.my_location,
                      color: Colors.blue, size: 30),
                ),
            ]),
          ],
        ),
        const Positioned(
          right: 4,
          bottom: 0,
          child: Text('© OpenStreetMap contributors',
              style: TextStyle(fontSize: 10, color: Colors.black)),
        ),
        if (_showBubble)
        Positioned(
          left: _bubble.dx,
          top: _bubble.dy,
          child: GestureDetector(
            onPanUpdate: (d) => setState(() {
              final size = MediaQuery.sizeOf(context);
              _bubble = Offset(
                (_bubble.dx + d.delta.dx).clamp(0.0, size.width - _size),
                (_bubble.dy + d.delta.dy).clamp(0.0, size.height - 300),
              );
            }),
            child: Container(
              width: _size,
              height: _size,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: over ? Colors.red : Colors.white,
                border: Border.all(color: Colors.red, width: 6),
              ),
              padding: const EdgeInsets.all(8),
              child: FittedBox(
                child: Column(
                mainAxisSize: MainAxisSize.min,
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
                    controller: _start,
                    onTap: () {
                      _editingFrom = true;
                      setState(() => _suggestions = _saved);
                    },
                    onChanged: (text) {
                      _editingFrom = true;
                      _from = null;
                      _search(text);
                    },
                    decoration: InputDecoration(
                      hintText: 'Vị trí của tôi',
                      prefixIcon: const Icon(Icons.trip_origin),
                      suffixIcon: IconButton(
                        icon: const Icon(Icons.my_location),
                        onPressed: () => setState(() {
                          _start.clear();
                          _from = null;
                          _suggestions = [];
                        }),
                      ),
                    ),
                  ),
                  TextField(
                    controller: _dest,
                    textInputAction: TextInputAction.search,
                    onChanged: (text) {
                      _editingFrom = false;
                      _search(text);
                    },
                    onTap: () {
                      _editingFrom = false;
                      if (_dest.text.isEmpty) {
                        setState(() => _suggestions = _saved);
                      }
                    },
                    decoration: InputDecoration(
                      hintText: 'Nhập điểm đến',
                      prefixIcon: const Icon(Icons.flag),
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
                              title: Text(place['name']),
                              subtitle: _here == null
                                  ? null
                                  : Text(_meters(Geolocator.distanceBetween(
                                          _here!.latitude,
                                          _here!.longitude,
                                          place['lat'],
                                          place['lon'])
                                      .round())),
                              trailing: IconButton(
                                icon: Icon(_saved.any((e) =>
                                        e['name'] == place['name'] &&
                                        e['fav'] == true)
                                    ? Icons.star
                                    : Icons.star_border),
                                onPressed: () => _remember(place as Map,
                                    star: !_saved.any((e) =>
                                        e['name'] == place['name'] &&
                                        e['fav'] == true)),
                              ),
                              onTap: () => _select(place),
                            ),
                        ],
                      ),
                    ),
                  SizedBox(
                    height: 48,
                    child: ListView(
                      scrollDirection: Axis.horizontal,
                      children: [
                        for (final c in const [
                          ('Cây xăng', 'amenity=fuel'),
                          ('Sửa xe', 'shop=motorcycle_repair'),
                          ('ATM', 'amenity=atm'),
                          ('Quán ăn', 'amenity=restaurant'),
                          ('Cà phê', 'amenity=cafe'),
                          ('Bệnh viện', 'amenity=hospital'),
                          ('Bãi xe', 'amenity=parking'),
                        ])
                          Padding(
                            padding: const EdgeInsets.only(right: 6),
                            child: ActionChip(
                              label: Text(c.$1),
                              onPressed: () => _nearby(c.$1, c.$2),
                            ),
                          ),
                      ],
                    ),
                  ),
                  Wrap(
                    spacing: 8,
                    children: [
                      FilterChip(
                        label: const Text('Tránh trạm thu phí'),
                        selected: _noToll,
                        onSelected: (v) => setState(() => _noToll = v),
                      ),
                      FilterChip(
                        label: const Text('Tránh phà'),
                        selected: _noFerry,
                        onSelected: (v) => setState(() => _noFerry = v),
                      ),
                    ],
                  ),
                  SegmentedButton<bool>(
                    segments: const [
                      ButtonSegment(value: true, label: Text('Xe máy')),
                      ButtonSegment(value: false, label: Text('Ô tô')),
                    ],
                    selected: {_moto},
                    onSelectionChanged: (v) {
                      setState(() => _moto = v.first);
                      _persist();
                    },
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
          right: 8,
          bottom: 140,
          child: Column(
            children: [
              for (final b in <(IconData, VoidCallback)>[
                (
                  Icons.my_location,
                  () async {
                    _followMe = true;
                    if (_sub == null) await _toggle();
                  }
                ),
                (
                  _mute ? Icons.volume_off : Icons.volume_up,
                  () => setState(() => _mute = !_mute)
                ),
                (Icons.tune, _openTools),
                (Icons.add, () => _zoom(1)),
                (Icons.remove, () => _zoom(-1)),
              ])
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: IconButton.filled(
                      onPressed: b.$2, icon: Icon(b.$1)),
                ),
            ],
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
        if (_options.isNotEmpty)
          Positioned(
            left: 8,
            right: 8,
            bottom: 8,
            child: Card(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  for (var i = 0; i < _options.length; i++)
                    ListTile(
                      dense: true,
                      selected: i == _picked,
                      leading: Icon(i == _picked
                          ? Icons.radio_button_checked
                          : Icons.radio_button_off),
                      title: Text(
                          'Tuyến ${i + 1}: ${_meters(_options[i]['total'])} · '
                          '${(_options[i]['seconds'] / 60).ceil()} phút'),
                      onTap: () {
                        setState(() => _picked = i);
                        _preview();
                      },
                    ),
                  OverflowBar(
                    children: [
                      TextButton(
                          onPressed: _stopRoute, child: const Text('Hủy')),
                      FilledButton(
                        onPressed: _start.text.isEmpty ? _begin : null,
                        child: Text(_start.text.isEmpty
                            ? 'Bắt đầu'
                            : 'Chỉ xem trước'),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
      ],
    );
  }
}
