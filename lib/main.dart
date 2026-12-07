import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() => runApp(const ObdApp());

class ObdApp extends StatelessWidget {
  const ObdApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'My Car',
      theme: ThemeData(
        colorSchemeSeed: Colors.teal,
        brightness: Brightness.dark,
        useMaterial3: true,
      ),
      home: const HomePage(),
    );
  }
}

// ---------------------------------------------------------------------------
// OBD-II over BLE (ELM327 adapters)
// ---------------------------------------------------------------------------

class Readings {
  double? rpm, speed, coolant, fuel, throttle, voltage;
  List<String>? dtcs; // null = not read yet
}

class ObdClient {
  final BluetoothDevice device;
  BluetoothCharacteristic? _write;
  BluetoothCharacteristic? _notify;
  StreamSubscription<List<int>>? _sub;
  final StringBuffer _buf = StringBuffer();
  Completer<String>? _pending;

  ObdClient(this.device);

  Future<void> connect() async {
    await device.connect(timeout: const Duration(seconds: 15));
    final services = await device.discoverServices();

    const skip = ['1800', '1801', '180a', '180f'];
    for (final s in services) {
      if (skip.contains(s.uuid.str.toLowerCase())) continue;
      BluetoothCharacteristic? n, w;
      for (final c in s.characteristics) {
        if (n == null && (c.properties.notify || c.properties.indicate)) n = c;
        if (w == null &&
            (c.properties.write || c.properties.writeWithoutResponse)) {
          w = c;
        }
      }
      if (n != null && w != null) {
        _notify = n;
        _write = w;
        break;
      }
    }
    if (_notify == null || _write == null) {
      throw Exception('This device does not look like an OBD adapter');
    }

    await _notify!.setNotifyValue(true);
    _sub = _notify!.onValueReceived.listen(_onData);
    device.cancelWhenDisconnected(_sub!);

    for (final cmd in ['ATZ', 'ATE0', 'ATL0', 'ATS0', 'ATH0', 'ATSP0']) {
      await send(cmd, timeout: const Duration(seconds: 8));
    }
  }

  void _onData(List<int> data) {
    _buf.write(utf8.decode(data, allowMalformed: true));
    if (_buf.toString().contains('>')) {
      final p = _pending;
      if (p != null && !p.isCompleted) p.complete(_buf.toString());
    }
  }

  Future<String> send(String cmd,
      {Duration timeout = const Duration(seconds: 4)}) async {
    _buf.clear();
    _pending = Completer<String>();
    await _write!.write(
      utf8.encode('$cmd\r'),
      withoutResponse: _write!.properties.writeWithoutResponse,
    );
    try {
      return await _pending!.future.timeout(timeout);
    } on TimeoutException {
      return '';
    }
  }

  /// Keeps only lines made of hex characters (drops SEARCHING..., NO DATA, etc).
  static List<String> _hexLines(String raw) {
    final hex = RegExp(r'^[0-9A-F]+$');
    return raw
        .replaceAll('>', '')
        .split(RegExp(r'[\r\n]+'))
        .map((l) => l.replaceAll(' ', '').toUpperCase())
        .where((l) => hex.hasMatch(l))
        .toList();
  }

  /// Sends a mode 01 PID like "010C" and returns the data bytes, or null.
  Future<List<int>?> _pid(String cmd) async {
    final raw = await send(cmd);
    final header = '41${cmd.substring(2)}';
    for (final l in _hexLines(raw)) {
      final i = l.indexOf(header);
      if (i < 0) continue;
      final data = l.substring(i + 4);
      final bytes = <int>[];
      for (var k = 0; k + 2 <= data.length; k += 2) {
        bytes.add(int.parse(data.substring(k, k + 2), radix: 16));
      }
      return bytes;
    }
    return null;
  }

  Future<Readings> readLive() async {
    final r = Readings();

    final rpm = await _pid('010C');
    if (rpm != null && rpm.length >= 2) r.rpm = (rpm[0] * 256 + rpm[1]) / 4;

    final speed = await _pid('010D');
    if (speed != null && speed.isNotEmpty) r.speed = speed[0].toDouble();

    final coolant = await _pid('0105');
    if (coolant != null && coolant.isNotEmpty) r.coolant = coolant[0] - 40.0;

    final fuel = await _pid('012F');
    if (fuel != null && fuel.isNotEmpty) r.fuel = fuel[0] * 100 / 255;

    final throttle = await _pid('0111');
    if (throttle != null && throttle.isNotEmpty) {
      r.throttle = throttle[0] * 100 / 255;
    }

    // Battery voltage as measured by the adapter itself.
    final v = await send('ATRV');
    final m = RegExp(r'([0-9]+\.?[0-9]*)\s*V', caseSensitive: false).firstMatch(v);
    if (m != null) r.voltage = double.tryParse(m.group(1)!);

    return r;
  }

  /// Reads stored trouble codes (mode 03). Returns null if it couldn't be read.
  Future<List<String>?> readDtcs() async {
    final raw = await send('03', timeout: const Duration(seconds: 8));
    final lines = _hexLines(raw);
    if (lines.isEmpty) {
      final flat = raw.replaceAll(RegExp(r'\s'), '').toUpperCase();
      return flat.contains('NODATA') ? [] : null;
    }
    final codes = <String>[];
    for (final l in lines) {
      if (!l.startsWith('43')) continue;
      var body = l.substring(2);
      if (body.length % 4 == 2) body = body.substring(2); // CAN count byte
      for (var k = 0; k + 4 <= body.length; k += 4) {
        final g = body.substring(k, k + 4);
        if (g != '0000') codes.add(_decodeDtc(g));
      }
    }
    return codes;
  }

  static String _decodeDtc(String g) {
    const letters = ['P', 'C', 'B', 'U'];
    final first = int.parse(g[0], radix: 16);
    return '${letters[first >> 2]}${first & 3}${g.substring(1)}';
  }

  Future<void> close() async {
    await _sub?.cancel();
    try {
      await device.disconnect();
    } catch (_) {}
  }
}

// ---------------------------------------------------------------------------
// UI
// ---------------------------------------------------------------------------

class HomePage extends StatefulWidget {
  const HomePage({super.key});

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  ObdClient? _client;
  StreamSubscription<BluetoothConnectionState>? _connSub;
  bool _connected = false;
  bool _busy = false;
  String _status = 'Starting...';
  List<ScanResult> _found = [];
  Readings _r = Readings();
  DateTime? _updated;

  void _set(VoidCallback f) {
    if (mounted) setState(f);
  }

  @override
  void initState() {
    super.initState();
    _autoConnect();
  }

  @override
  void dispose() {
    _connSub?.cancel();
    _client?.close();
    super.dispose();
  }

  Future<void> _waitForBluetooth() async {
    await FlutterBluePlus.adapterState
        .where((s) => s == BluetoothAdapterState.on)
        .first
        .timeout(const Duration(seconds: 10));
  }

  /// On launch, reconnect to the adapter used last time.
  Future<void> _autoConnect() async {
    final prefs = await SharedPreferences.getInstance();
    final id = prefs.getString('adapter_id');
    if (id == null) {
      _set(() => _status = 'No adapter saved yet. Tap Scan.');
      return;
    }
    await _connectTo(BluetoothDevice.fromId(id));
  }

  Future<void> _scan() async {
    _set(() {
      _found = [];
      _status = 'Scanning...';
    });
    try {
      await _waitForBluetooth();
      final sub = FlutterBluePlus.scanResults.listen((r) => _set(() => _found = r));
      await FlutterBluePlus.startScan(timeout: const Duration(seconds: 8));
      await FlutterBluePlus.isScanning.where((s) => s == false).first;
      await sub.cancel();
      _set(() => _status = _found.isEmpty ? 'No devices found' : 'Pick your adapter');
    } catch (e) {
      _set(() => _status = 'Bluetooth problem: $e');
    }
  }

  Future<void> _connectTo(BluetoothDevice d) async {
    if (_busy) return;
    _set(() {
      _busy = true;
      _status = 'Connecting...';
    });
    try {
      await _waitForBluetooth();
      final client = ObdClient(d);
      await client.connect();

      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('adapter_id', d.remoteId.str);

      _connSub?.cancel();
      _connSub = d.connectionState.listen((s) {
        if (s == BluetoothConnectionState.disconnected) {
          _set(() {
            _connected = false;
            _status = 'Disconnected';
          });
        }
      });

      _set(() {
        _client = client;
        _connected = true;
        _busy = false;
        _status = 'Connected';
        _r = Readings();
      });
      _poll(client);
    } catch (e) {
      _set(() {
        _busy = false;
        _status = 'Could not connect: $e';
      });
    }
  }

  Future<void> _poll(ObdClient client) async {
    final dtcs = await client.readDtcs();
    _set(() => _r.dtcs = dtcs);
    while (mounted && _connected && identical(_client, client)) {
      final r = await client.readLive();
      r.dtcs = _r.dtcs;
      _set(() {
        _r = r;
        _updated = DateTime.now();
      });
      await Future.delayed(const Duration(seconds: 2));
    }
  }

  String _fmt(double? v, String unit, {int digits = 0}) =>
      v == null ? '--' : '${v.toStringAsFixed(digits)} $unit';

  String get _summary {
    if (!_connected) return _status;
    if (_r.dtcs == null && _updated == null) return 'Reading your car...';
    final issues = <String>[];
    final n = _r.dtcs?.length ?? 0;
    if (n > 0) issues.add('$n fault code${n == 1 ? '' : 's'}');
    if (_r.voltage != null && _r.voltage! < 12.0) issues.add('low battery voltage');
    if (_r.coolant != null && _r.coolant! > 105) issues.add('engine running hot');
    return issues.isEmpty ? 'All good' : issues.join(', ');
  }

  bool get _hasIssues => _summary != 'All good' && _connected && _updated != null;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('My Car'),
        actions: [
          IconButton(
            icon: const Icon(Icons.bluetooth_searching),
            tooltip: 'Scan',
            onPressed: _busy ? null : _scan,
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Card(
            color: _hasIssues ? Colors.red.shade900 : null,
            child: Padding(
              padding: const EdgeInsets.all(20),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(_summary, style: Theme.of(context).textTheme.headlineSmall),
                  const SizedBox(height: 4),
                  Text(
                    _connected
                        ? (_updated == null
                            ? 'Connected'
                            : 'Updated ${TimeOfDay.fromDateTime(_updated!).format(context)}')
                        : (_busy ? 'Please wait...' : 'Not connected'),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 12),
          if (_connected) ...[
            GridView.count(
              crossAxisCount: 2,
              shrinkWrap: true,
              physics: const NeverScrollableScrollPhysics(),
              mainAxisSpacing: 12,
              crossAxisSpacing: 12,
              childAspectRatio: 1.6,
              children: [
                _Tile('Battery', _fmt(_r.voltage, 'V', digits: 1)),
                _Tile('Coolant', _fmt(_r.coolant, '°C')),
                _Tile('Fuel level', _fmt(_r.fuel, '%')),
                _Tile('RPM', _fmt(_r.rpm, 'rpm')),
                _Tile('Speed', _fmt(_r.speed, 'km/h')),
                _Tile('Throttle', _fmt(_r.throttle, '%')),
              ],
            ),
            const SizedBox(height: 12),
            Card(
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('Fault codes', style: Theme.of(context).textTheme.titleMedium),
                    const SizedBox(height: 8),
                    if (_r.dtcs == null)
                      const Text('Could not read (car may not support it)')
                    else if (_r.dtcs!.isEmpty)
                      const Text('None stored')
                    else
                      Wrap(
                        spacing: 8,
                        children: [for (final c in _r.dtcs!) Chip(label: Text(c))],
                      ),
                  ],
                ),
              ),
            ),
          ] else ...[
            for (final r in _found.where((r) =>
                r.device.platformName.isNotEmpty ||
                r.advertisementData.advName.isNotEmpty))
              Card(
                child: ListTile(
                  leading: const Icon(Icons.bluetooth),
                  title: Text(r.device.platformName.isNotEmpty
                      ? r.device.platformName
                      : r.advertisementData.advName),
                  subtitle: Text('Signal ${r.rssi} dBm'),
                  onTap: _busy ? null : () => _connectTo(r.device),
                ),
              ),
          ],
        ],
      ),
    );
  }
}

class _Tile extends StatelessWidget {
  final String label;
  final String value;
  const _Tile(this.label, this.value);

  @override
  Widget build(BuildContext context) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Text(label, style: Theme.of(context).textTheme.labelLarge),
            const SizedBox(height: 4),
            Text(value, style: Theme.of(context).textTheme.titleLarge),
          ],
        ),
      ),
    );
  }
}
