import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' show FontFeature;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:geocoding/geocoding.dart';
import 'package:geolocator/geolocator.dart';
import 'package:latlong2/latlong.dart' as latlong;
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:vibration/vibration.dart';
import 'mqtt_service.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  SystemChrome.setPreferredOrientations([
    DeviceOrientation.portraitUp,
    DeviceOrientation.portraitDown,
  ]);
  SystemChrome.setSystemUIOverlayStyle(
    const SystemUiOverlayStyle(
      statusBarColor: Colors.transparent,
      statusBarIconBrightness: Brightness.light,
      statusBarBrightness: Brightness.dark,
      systemNavigationBarColor: Color(0xFF161719),
      systemNavigationBarIconBrightness: Brightness.light,
    ),
  );
  runApp(
    ChangeNotifierProvider(
      create: (context) => MQTTService(),
      child: const GemparaApp(),
    ),
  );
}

class GemparaApp extends StatelessWidget {
  const GemparaApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Mefby SmartLock',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        brightness: Brightness.dark,
        scaffoldBackgroundColor: const Color(0xFF161719),
        useMaterial3: true,
        colorScheme: const ColorScheme.dark(
          surface: Color(0xFF252729),
          primary: Colors.white,
          onPrimary: Color(0xFF161719),
        ),
      ),
      home: const MainNavigator(),
    );
  }
}

class MainNavigator extends StatefulWidget {
  const MainNavigator({super.key});

  @override
  State<MainNavigator> createState() => _MainNavigatorState();
}

class _MainNavigatorState extends State<MainNavigator>
    with TickerProviderStateMixin {
  // Core hardware & UI states preserved from GitHub repo
  bool isLocked = true;
  bool isRelayOn = false;
  bool isAlarmOn = false;
  bool isAlarmAnimating = false;
  bool isStartActive = false;
  bool isSeatActive = false;
  bool isFuelActive = false;
  bool isRouteActive = false;
  bool isFocusActive = false;
  bool isCompassActive = false;

  // Location & Map states preserved from GitHub repo
  String _currentAddress = 'Mencari lokasi...';
  StreamSubscription<Position>? _positionStream;
  latlong.LatLng? _currentPosition;
  late MapController _mapController;
  bool _isMapFollowing = true;

  // Vehicle label switcher & scan animation
  late AnimationController _scanController;
  bool _showScanAnim = false;
  Timer? _vehicleInfoTimer;
  int _vehicleLabelIndex = 0;

  // Bottom navigation tab (0: Vehicle, 1: Map, 2: Telemetry, 3: Settings)
  int _selectedNavIndex = 0;

  @override
  void initState() {
    super.initState();
    _mapController = MapController();
    _scanController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 800),
    );

    _vehicleInfoTimer = Timer.periodic(const Duration(seconds: 10), (_) {
      if (mounted) {
        setState(() {
          _vehicleLabelIndex = (_vehicleLabelIndex + 1) % 2;
        });
      }
    });

    WidgetsBinding.instance.addPostFrameCallback((_) {
      final mqttService = Provider.of<MQTTService>(context, listen: false);
      if (!mqttService.isConnected) {
        mqttService.connect('test.mosquitto.org', 'flutter_gempara_client');
      }
      _initializeLocationStream();
    });

    _loadButtonStates();
  }

  Future<void> _initializeLocationStream() async {
    LocationPermission permission = await Geolocator.checkPermission();
    if (permission == LocationPermission.denied) {
      permission = await Geolocator.requestPermission();
      if (permission == LocationPermission.denied) {
        if (mounted) {
          setState(() => _currentAddress = 'Izin lokasi ditolak');
        }
        return;
      }
    }

    if (permission == LocationPermission.deniedForever) {
      if (mounted) {
        setState(() => _currentAddress = 'Izin lokasi ditolak permanen');
      }
      return;
    }

    _positionStream =
        Geolocator.getPositionStream().listen((Position position) async {
      if (!mounted) return;
      final newPosition = latlong.LatLng(position.latitude, position.longitude);

      setState(() {
        _currentPosition = newPosition;
      });

      if (_isMapFollowing && _selectedNavIndex == 1) {
        _mapController.move(newPosition, 17.0);
      }

      try {
        final placemarks = await placemarkFromCoordinates(
          position.latitude,
          position.longitude,
        );
        if (placemarks.isNotEmpty && mounted) {
          final placemark = placemarks.first;
          final sub = placemark.subLocality ?? '';
          final loc = placemark.locality ?? '';
          setState(() {
            _currentAddress =
                [sub, loc].where((e) => e.isNotEmpty).join(', ').isNotEmpty
                    ? [sub, loc].where((e) => e.isNotEmpty).join(', ')
                    : 'Lokasi terdeteksi';
          });
        } else if (mounted) {
          setState(() => _currentAddress = 'Lokasi tidak ditemukan');
        }
      } catch (_) {
        if (mounted) {
          setState(() => _currentAddress = 'Gagal mendapatkan lokasi');
        }
      }
    });
  }

  Future<void> _loadButtonStates() async {
    final prefs = await SharedPreferences.getInstance();
    if (!mounted) return;
    setState(() {
      isRelayOn = prefs.getBool('isRelayOn') ?? false;
      isLocked = prefs.getBool('isLocked') ?? true;
    });
  }

  Future<void> _saveButtonState(String key, bool value) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(key, value);
  }

  void _vibrateInstan() {
    HapticFeedback.lightImpact();
  }

  Future<void> _triggerScan() async {
    setState(() => _showScanAnim = true);
    await _scanController.forward();
    await _scanController.reverse();
    if (mounted) {
      setState(() => _showScanAnim = false);
    }
  }

  /// Alarm logic preserved from repo:
  /// Publish 'TRIGGER' to 'iot/alarm' and blink bell indicator 30 cycles.
  Future<void> _triggerAlarmAnimation() async {
    if (isAlarmAnimating) return;

    final mqttService = Provider.of<MQTTService>(context, listen: false);
    mqttService.publish('iot/alarm', 'TRIGGER');

    setState(() {
      isAlarmAnimating = true;
    });

    for (int i = 0; i < 30; i++) {
      if (!mounted) return;
      setState(() => isAlarmOn = true);
      await Future.delayed(const Duration(milliseconds: 600));

      if (!mounted) return;
      setState(() => isAlarmOn = false);
      await Future.delayed(const Duration(milliseconds: 100));
    }

    if (!mounted) return;
    setState(() {
      isAlarmAnimating = false;
    });
  }

  void _showSnack(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).clearSnackBars();
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          message,
          style: const TextStyle(color: Colors.white, fontSize: 12.5),
        ),
        backgroundColor: const Color(0xFF2D3033),
        behavior: SnackBarBehavior.floating,
        duration: const Duration(seconds: 2),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
      ),
    );
  }

  @override
  void dispose() {
    _scanController.dispose();
    _vehicleInfoTimer?.cancel();
    _positionStream?.cancel();
    _mapController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final mqttService = Provider.of<MQTTService>(context);
    final bool isDeviceOffline = !mqttService.isDeviceOnline;

    return Scaffold(
      backgroundColor: const Color(0xFF161719),
      body: IndexedStack(
        index: _selectedNavIndex,
        children: [
          _buildDashboardTab(context, mqttService, isDeviceOffline),
          _buildMapTab(context),
          _buildTelemetryTab(context, mqttService, isDeviceOffline),
          _buildSettingsTab(context, mqttService),
        ],
      ),
      bottomNavigationBar: _buildBottomNavBar(),
    );
  }

  Widget _buildDashboardTab(
    BuildContext context,
    MQTTService mqttService,
    bool isDeviceOffline,
  ) {
    return Column(
      children: [
        _buildTopHeader(context, mqttService, isDeviceOffline),
        Expanded(
          child: SingleChildScrollView(
            physics: const BouncingScrollPhysics(),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _buildHeroSection(mqttService, isDeviceOffline),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        isDeviceOffline
                            ? 'ESP32 Offline · Menunggu koneksi iot/status/device'
                            : 'Terhubung · Status unit: ${mqttService.statusPower}',
                        style: TextStyle(
                          color: isDeviceOffline
                              ? const Color(0xFFFF7675)
                              : const Color(0xFFD4D6D9),
                          fontSize: 12.5,
                          fontWeight: FontWeight.w400,
                          letterSpacing: 0.1,
                        ),
                      ),
                      const SizedBox(height: 12),
                      _buildStateOfChargeCard(mqttService),
                      const SizedBox(height: 12),
                      _buildUnitControlBar(mqttService, isDeviceOffline),
                      const SizedBox(height: 12),
                      _buildFeatureCardsRow(mqttService),
                      const SizedBox(height: 20),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildTopHeader(
    BuildContext context,
    MQTTService mqttService,
    bool isDeviceOffline,
  ) {
    final topPadding = MediaQuery.of(context).padding.top;
    final bool alarmDisabled = isAlarmAnimating || isDeviceOffline;

    return Container(
      padding: EdgeInsets.only(
        top: topPadding + 6,
        left: 16,
        right: 16,
        bottom: 12,
      ),
      decoration: const BoxDecoration(
        color: Color(0xFF3A3C3E),
        border: Border(
          bottom: BorderSide(color: Color(0xFF2B2D2F), width: 0.5),
        ),
      ),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          // Top-left Bell icon wired directly to Alarm MQTT logic
          Opacity(
            opacity: alarmDisabled && !isAlarmOn ? 0.4 : 1.0,
            child: IconButton(
              tooltip: 'Trigger Alarm (iot/alarm)',
              onPressed: alarmDisabled
                  ? () {
                      if (isDeviceOffline) {
                        _showSnack('ESP32 sedang offline');
                      }
                    }
                  : () {
                      _vibrateInstan();
                      _triggerAlarmAnimation();
                    },
              padding: EdgeInsets.zero,
              constraints: const BoxConstraints(minWidth: 36, minHeight: 36),
              icon: Icon(
                isAlarmOn
                    ? Icons.notifications_active
                    : Icons.notifications_none_outlined,
                color: isAlarmOn ? const Color(0xFFFF7675) : Colors.white,
                size: 24,
              ),
            ),
          ),

          // Center vehicle title (alternates Aerox 155 VVA / W 3601 QY like repo)
          GestureDetector(
            onTap: () {
              setState(() {
                _vehicleLabelIndex = (_vehicleLabelIndex + 1) % 2;
              });
            },
            child: Text(
              _vehicleLabelIndex == 0 ? 'Aerox 155 VVA' : 'W 3601 QY',
              style: const TextStyle(
                color: Colors.white,
                fontSize: 16,
                fontWeight: FontWeight.w700,
                letterSpacing: -0.2,
              ),
            ),
          ),

          // Top-right vehicle icon (quick MQTT reconnect / status check)
          IconButton(
            tooltip: 'Status Koneksi & Garage',
            onPressed: () {
              if (!mqttService.isConnected) {
                mqttService.connect(
                  'test.mosquitto.org',
                  'flutter_gempara_client',
                );
                _showSnack('Menghubungkan ulang ke broker MQTT...');
              } else {
                _showSnack(
                  'MQTT: Terhubung | ESP32: ${mqttService.isDeviceOnline ? "ONLINE" : "OFFLINE"}',
                );
              }
            },
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints(minWidth: 36, minHeight: 36),
            icon: CustomPaint(
              size: const Size(26, 20),
              painter: _CarOutlineIconPainter(
                color: mqttService.isDeviceOnline
                    ? Colors.white
                    : const Color(0xFFFF7675),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildHeroSection(MQTTService mqttService, bool isDeviceOffline) {
    final String line1 = isAlarmOn
        ? 'ALARM'
        : isDeviceOffline
            ? 'UNIT'
            : isRelayOn
                ? 'READY'
                : 'ALL';
    final String line2 = isAlarmOn
        ? 'ACTIVE'
        : isDeviceOffline
            ? 'OFFLINE'
            : isRelayOn
                ? 'TO GO'
                : 'GOOD';

    return Container(
      height: 318,
      decoration: const BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [
            Color(0xFF4D4F51),
            Color(0xFF3A3C3E),
            Color(0xFF232527),
            Color(0xFF161719),
          ],
          stops: [0.0, 0.35, 0.78, 1.0],
        ),
      ),
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          // Top-left Check Status badge showing live APP & ESP link state
          Positioned(
            top: 14,
            left: 16,
            child: GestureDetector(
              onTap: () {
                _showSnack(
                  'APP: ${mqttService.isConnected ? "ON" : "OFF"} · ESP: ${mqttService.isDeviceOnline ? "ONLINE" : "OFFLINE"}',
                );
              },
              child: Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                decoration: BoxDecoration(
                  color: const Color(0xFF2B2D2F).withValues(alpha: 0.85),
                  borderRadius: BorderRadius.circular(4),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      isDeviceOffline ? 'Check Status · Offline' : 'Check Status',
                      style: TextStyle(
                        color: isDeviceOffline
                            ? const Color(0xFFFF7675)
                            : const Color(0xFFE5E7EB),
                        fontSize: 11.5,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),

          // Giant stacked display headline behind vehicle render
          Positioned(
            top: 52,
            left: 14,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  line1,
                  style: TextStyle(
                    color: isAlarmOn ? const Color(0xFFFF7675) : Colors.white,
                    fontSize: 58,
                    fontWeight: FontWeight.w800,
                    height: 0.94,
                    letterSpacing: -1.5,
                  ),
                ),
                Text(
                  line2,
                  style: TextStyle(
                    color: isAlarmOn ? const Color(0xFFFF7675) : Colors.white,
                    fontSize: 58,
                    fontWeight: FontWeight.w800,
                    height: 0.94,
                    letterSpacing: -1.5,
                  ),
                ),
              ],
            ),
          ),

          // Scan ring animation when relay powers ON (preserved from repo)
          if (_showScanAnim)
            Positioned(
              right: 45,
              bottom: 30,
              child: AnimatedBuilder(
                animation: _scanController,
                builder: (context, child) => SizedBox(
                  width: 175,
                  height: 175,
                  child: CustomPaint(
                    painter: _DottedCirclePainter(
                      progress: _scanController.value,
                    ),
                  ),
                ),
              ),
            ),

          // Crisp vector vehicle silhouette (zero missing asset dependency)
          Positioned(
            right: -8,
            bottom: 8,
            width: 318,
            height: 205,
            child: CustomPaint(
              size: const Size(318, 205),
              painter: _ElectricSuvVectorPainter(
                headlightsOn: isRelayOn || isStartActive,
                alarmActive: isAlarmOn,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildStateOfChargeCard(MQTTService mqttService) {
    return Container(
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 14),
      decoration: BoxDecoration(
        color: const Color(0xFF252729),
        borderRadius: BorderRadius.circular(4),
      ),
      child: Column(
        children: [
          ClipRRect(
            borderRadius: BorderRadius.circular(2),
            child: LinearProgressIndicator(
              value: 0.85,
              minHeight: 3.5,
              backgroundColor: const Color(0xFF3E4042),
              valueColor: AlwaysStoppedAnimation<Color>(
                mqttService.isDeviceOnline
                    ? Colors.white
                    : const Color(0xFF8C8F94),
              ),
            ),
          ),
          const SizedBox(height: 14),
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              Row(
                children: [
                  CustomPaint(
                    size: const Size(22, 16),
                    painter: _BatteryPackIconPainter(color: Colors.white70),
                  ),
                  const SizedBox(width: 10),
                  const Text(
                    'State of Charge',
                    style: TextStyle(
                      color: Color(0xFFE5E7EB),
                      fontSize: 13.5,
                      fontWeight: FontWeight.w400,
                    ),
                  ),
                ],
              ),
              RichText(
                text: const TextSpan(
                  style: TextStyle(
                    fontFeatures: [FontFeature.tabularFigures()],
                  ),
                  children: [
                    TextSpan(
                      text: '85',
                      style: TextStyle(
                        color: Colors.white,
                        fontSize: 22,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    TextSpan(
                      text: ' %  ',
                      style: TextStyle(
                        color: Color(0xFFD1D3D6),
                        fontSize: 13,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                    TextSpan(
                      text: '/  ',
                      style: TextStyle(
                        color: Color(0xFF8C8F94),
                        fontSize: 14,
                        fontWeight: FontWeight.w400,
                      ),
                    ),
                    TextSpan(
                      text: '12.8',
                      style: TextStyle(
                        color: Colors.white,
                        fontSize: 22,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    TextSpan(
                      text: ' V',
                      style: TextStyle(
                        color: Color(0xFFD1D3D6),
                        fontSize: 13,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  /// Five-button unit control bar directly below State of Charge.
  /// Order from left to right:
  /// 1. Lock / Unlock (iot/lock)
  /// 2. Seat          (iot/seat - hold/tapDown)
  /// 3. Starter       (iot/starter - hold/tapDown + 500ms vibration)
  /// 4. Fuel          (iot/fuel - hold/tapDown)
  /// 5. On / Off      (iot/power - toggle relay)
  Widget _buildUnitControlBar(MQTTService mqttService, bool isDeviceOffline) {
    final bool lockDisabled = isRelayOn || isDeviceOffline;
    final bool seatDisabled = isRelayOn || isDeviceOffline;
    final bool starterDisabled = !isRelayOn || isDeviceOffline;
    final bool fuelDisabled = isRelayOn || isDeviceOffline;
    final bool powerDisabled = isLocked || isDeviceOffline;

    return Container(
      height: 62,
      decoration: BoxDecoration(
        color: const Color(0xFF252729),
        borderRadius: BorderRadius.circular(4),
      ),
      child: Row(
        children: [
          // 1. Lock / Unlock (toggle)
          Expanded(
            child: _UnitTapControlButton(
              tooltip: isLocked ? 'Unlock (iot/lock)' : 'Lock (iot/lock)',
              isDisabled: lockDisabled,
              isActive: !isLocked,
              onTap: () {
                if (!isRelayOn && !isDeviceOffline) {
                  _vibrateInstan();
                  final newState = !isLocked;
                  mqttService.publish(
                    'iot/lock',
                    newState ? 'LOCKED' : 'UNLOCK',
                  );
                  setState(() => isLocked = newState);
                  _saveButtonState('isLocked', newState);
                }
              },
              child: CustomPaint(
                size: const Size(24, 24),
                painter: _LockToggleIconPainter(
                  isLocked: isLocked,
                  color: isLocked ? Colors.white : const Color(0xFF60A5FA),
                ),
              ),
            ),
          ),

          // 2. Seat (hold trigger matching repo)
          Expanded(
            child: _UnitHoldControlButton(
              tooltip: 'Buka Jok (iot/seat)',
              isDisabled: seatDisabled,
              isActive: isSeatActive,
              onHoldChanged: (val) {
                if (!isRelayOn && !isDeviceOffline) {
                  if (val) {
                    _vibrateInstan();
                    mqttService.publish('iot/seat', 'TRIGGER');
                  }
                  setState(() => isSeatActive = val);
                }
              },
              child: CustomPaint(
                size: const Size(24, 24),
                painter: _SeatIconPainter(
                  color: isSeatActive ? const Color(0xFFFF7675) : Colors.white,
                ),
              ),
            ),
          ),

          // 3. Starter (hold trigger + 500ms vibration, requires relay ON)
          Expanded(
            child: _UnitHoldControlButton(
              tooltip: 'Starter Mesin (iot/starter)',
              isDisabled: starterDisabled,
              isActive: isStartActive,
              onHoldChanged: (val) {
                if (isRelayOn && !isDeviceOffline) {
                  if (val) {
                    Vibration.vibrate(duration: 500);
                    mqttService.publish('iot/starter', 'TRIGGER');
                  }
                  setState(() => isStartActive = val);
                }
              },
              child: CustomPaint(
                size: const Size(24, 24),
                painter: _StarterIconPainter(
                  color: isStartActive ? Colors.greenAccent : Colors.white,
                ),
              ),
            ),
          ),

          // 4. Fuel (hold trigger matching repo)
          Expanded(
            child: _UnitHoldControlButton(
              tooltip: 'Buka Tangki BBM (iot/fuel)',
              isDisabled: fuelDisabled,
              isActive: isFuelActive,
              onHoldChanged: (val) {
                if (!isRelayOn && !isDeviceOffline) {
                  if (val) {
                    _vibrateInstan();
                    mqttService.publish('iot/fuel', 'TRIGGER');
                  }
                  setState(() => isFuelActive = val);
                }
              },
              child: CustomPaint(
                size: const Size(24, 24),
                painter: _FuelIconPainter(
                  color: isFuelActive ? const Color(0xFFFF7675) : Colors.white,
                ),
              ),
            ),
          ),

          // 5. On / Off (toggle relay, requires UNLOCKED)
          Expanded(
            child: _UnitTapControlButton(
              tooltip: isRelayOn ? 'Matikan Unit (iot/power)' : 'Nyalakan Unit (iot/power)',
              isDisabled: powerDisabled,
              isActive: isRelayOn,
              onTap: () {
                if (!isLocked && !isDeviceOffline) {
                  _vibrateInstan();
                  final newState = !isRelayOn;
                  mqttService.publish('iot/power', newState ? 'ON' : 'OFF');
                  setState(() => isRelayOn = newState);
                  _saveButtonState('isRelayOn', newState);
                  if (newState) _triggerScan();
                }
              },
              child: CustomPaint(
                size: const Size(24, 24),
                painter: _PowerOnOffIconPainter(
                  color: isRelayOn ? Colors.greenAccent : Colors.white,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildFeatureCardsRow(MQTTService mqttService) {
    return Row(
      children: [
        Expanded(
          child: _FeatureTileCard(
            onTap: () => setState(() => _selectedNavIndex = 1),
            icon: CustomPaint(
              size: const Size(26, 22),
              painter: _VehicleFinderIconPainter(color: Colors.white),
            ),
            title: 'Vehicle Finder',
            subtitle: _currentAddress,
          ),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: _FeatureTileCard(
            onTap: () => setState(() => _selectedNavIndex = 2),
            icon: CustomPaint(
              size: const Size(26, 22),
              painter: _RemoteCamerasIconPainter(color: Colors.white),
            ),
            title: 'Unit Telemetry',
            subtitle:
                'APP: ${mqttService.isConnected ? "Connected" : "Offline"}\nESP: ${mqttService.isDeviceOnline ? "Online" : "Offline"}',
          ),
        ),
      ],
    );
  }

  /// Live GPS Map Tab using FlutterMap & Geolocator logic from GitHub repo
  Widget _buildMapTab(BuildContext context) {
    return Stack(
      children: [
        FlutterMap(
          mapController: _mapController,
          options: MapOptions(
            initialCenter:
                _currentPosition ?? const latlong.LatLng(-7.2575, 112.7521),
            initialZoom: 17.0,
            onPositionChanged: (position, hasGesture) {
              if (hasGesture) {
                setState(() => _isMapFollowing = false);
              }
            },
          ),
          children: [
            TileLayer(
              urlTemplate:
                  'https://{s}.basemaps.cartocdn.com/dark_all/{z}/{x}/{y}{r}.png',
              subdomains: const ['a', 'b', 'c'],
            ),
            if (_currentPosition != null)
              MarkerLayer(
                markers: [
                  Marker(
                    width: 80.0,
                    height: 80.0,
                    point: _currentPosition!,
                    child: const Icon(
                      Icons.location_on,
                      color: Color(0xFFFF7675),
                      size: 40,
                    ),
                  ),
                ],
              ),
          ],
        ),
        SafeArea(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
              decoration: BoxDecoration(
                color: const Color(0xFF252729).withValues(alpha: 0.94),
                borderRadius: BorderRadius.circular(4),
              ),
              child: Row(
                children: [
                  const Icon(Icons.my_location, color: Colors.white, size: 18),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      _currentAddress,
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 13,
                        fontWeight: FontWeight.w500,
                      ),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
        Positioned(
          bottom: 24,
          left: 0,
          right: 0,
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              _buildMapActionBtn(Icons.my_location_rounded, isFocusActive, () {
                setState(() {
                  isFocusActive = true;
                  _isMapFollowing = true;
                });
                if (_currentPosition != null) {
                  _mapController.move(_currentPosition!, 17.0);
                }
                Future.delayed(
                  const Duration(milliseconds: 200),
                  () => mounted ? setState(() => isFocusActive = false) : null,
                );
              }),
              const SizedBox(width: 16),
              _buildMapActionBtn(Icons.map_rounded, isRouteActive, () {
                setState(() => isRouteActive = !isRouteActive);
              }),
              const SizedBox(width: 16),
              _buildMapActionBtn(Icons.explore_rounded, isCompassActive, () {
                setState(() => isCompassActive = true);
                _mapController.rotate(0);
                Future.delayed(
                  const Duration(milliseconds: 200),
                  () => mounted ? setState(() => isCompassActive = false) : null,
                );
              }),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildMapActionBtn(
    IconData icon,
    bool active,
    VoidCallback onTap,
  ) {
    return Material(
      color: const Color(0xFF252729),
      borderRadius: BorderRadius.circular(25),
      elevation: 4,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(25),
        child: SizedBox(
          width: 48,
          height: 48,
          child: Icon(
            icon,
            size: 20,
            color: active ? const Color(0xFF60A5FA) : Colors.white,
          ),
        ),
      ),
    );
  }

  Widget _buildTelemetryTab(
    BuildContext context,
    MQTTService mqttService,
    bool isDeviceOffline,
  ) {
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              'Unit Telemetry & MQTT Topics',
              style: TextStyle(
                color: Colors.white,
                fontSize: 20,
                fontWeight: FontWeight.w700,
              ),
            ),
            const SizedBox(height: 16),
            _telemetryRow('Broker', 'test.mosquitto.org:1883'),
            _telemetryRow(
              'App Connection',
              mqttService.isConnected ? 'CONNECTED' : 'DISCONNECTED',
            ),
            _telemetryRow(
              'ESP32 Heartbeat',
              isDeviceOffline ? 'OFFLINE' : 'ONLINE',
            ),
            _telemetryRow('Last Status Payload', mqttService.statusPower),
            _telemetryRow('Lock State', isLocked ? 'LOCKED' : 'UNLOCK'),
            _telemetryRow('Relay Power', isRelayOn ? 'ON' : 'OFF'),
          ],
        ),
      ),
    );
  }

  Widget _telemetryRow(String label, String value) {
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
      decoration: BoxDecoration(
        color: const Color(0xFF252729),
        borderRadius: BorderRadius.circular(4),
      ),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Text(
            label,
            style: const TextStyle(color: Color(0xFFD1D3D6), fontSize: 13),
          ),
          Text(
            value,
            style: const TextStyle(
              color: Colors.white,
              fontSize: 13,
              fontWeight: FontWeight.w700,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildSettingsTab(BuildContext context, MQTTService mqttService) {
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              'Mefby SmartLock',
              style: TextStyle(
                color: Colors.white,
                fontSize: 20,
                fontWeight: FontWeight.w700,
              ),
            ),
            const SizedBox(height: 4),
            const Text(
              'Aerox 155 VVA · W 3601 QY',
              style: TextStyle(color: Color(0xFF8C8F94), fontSize: 13),
            ),
            const SizedBox(height: 20),
            SizedBox(
              width: double.infinity,
              height: 48,
              child: ElevatedButton(
                style: ElevatedButton.styleFrom(
                  backgroundColor: Colors.white,
                  foregroundColor: const Color(0xFF161719),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(4),
                  ),
                ),
                onPressed: () {
                  mqttService.disconnect();
                  mqttService.connect(
                    'test.mosquitto.org',
                    'flutter_gempara_client',
                  );
                  _showSnack('Reconnect MQTT dimulai...');
                },
                child: const Text(
                  'Reconnect MQTT Broker',
                  style: TextStyle(fontWeight: FontWeight.w700),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildBottomNavBar() {
    return Container(
      decoration: const BoxDecoration(
        color: Color(0xFF161719),
        border: Border(
          top: BorderSide(color: Color(0xFF232527), width: 0.5),
        ),
      ),
      child: SafeArea(
        top: false,
        child: SizedBox(
          height: 58,
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceAround,
            children: [
              _BottomNavItem(
                isSelected: _selectedNavIndex == 0,
                onTap: () => setState(() => _selectedNavIndex = 0),
                painter: _NavCarIconPainter(
                  color: _selectedNavIndex == 0
                      ? Colors.white
                      : const Color(0xFF8C8F94),
                ),
              ),
              _BottomNavItem(
                isSelected: _selectedNavIndex == 1,
                onTap: () => setState(() => _selectedNavIndex = 1),
                painter: _NavMapIconPainter(
                  color: _selectedNavIndex == 1
                      ? Colors.white
                      : const Color(0xFF8C8F94),
                ),
              ),
              _BottomNavItem(
                isSelected: _selectedNavIndex == 2,
                onTap: () => setState(() => _selectedNavIndex = 2),
                painter: _NavGlobeIconPainter(
                  color: _selectedNavIndex == 2
                      ? Colors.white
                      : const Color(0xFF8C8F94),
                ),
              ),
              _BottomNavItem(
                isSelected: _selectedNavIndex == 3,
                onTap: () => setState(() => _selectedNavIndex = 3),
                painter: _NavProfileIconPainter(
                  color: _selectedNavIndex == 3
                      ? Colors.white
                      : const Color(0xFF8C8F94),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _UnitTapControlButton extends StatelessWidget {
  const _UnitTapControlButton({
    required this.child,
    required this.onTap,
    required this.tooltip,
    this.isActive = false,
    this.isDisabled = false,
  });

  final Widget child;
  final VoidCallback onTap;
  final String tooltip;
  final bool isActive;
  final bool isDisabled;

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: tooltip,
      child: Opacity(
        opacity: isDisabled ? 0.35 : 1.0,
        child: Material(
          color: Colors.transparent,
          child: InkWell(
            onTap: isDisabled ? null : onTap,
            borderRadius: BorderRadius.circular(4),
            splashColor: Colors.white.withValues(alpha: 0.12),
            highlightColor: Colors.white.withValues(alpha: 0.06),
            child: SizedBox(
              height: 62,
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  child,
                  if (isActive && !isDisabled) ...[
                    const SizedBox(height: 5),
                    Container(
                      width: 14,
                      height: 2,
                      decoration: BoxDecoration(
                        color: const Color(0xFF60A5FA),
                        borderRadius: BorderRadius.circular(1),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _UnitHoldControlButton extends StatelessWidget {
  const _UnitHoldControlButton({
    required this.child,
    required this.onHoldChanged,
    required this.tooltip,
    this.isActive = false,
    this.isDisabled = false,
  });

  final Widget child;
  final ValueChanged<bool> onHoldChanged;
  final String tooltip;
  final bool isActive;
  final bool isDisabled;

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: tooltip,
      child: Opacity(
        opacity: isDisabled ? 0.35 : 1.0,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapDown: (_) {
            if (!isDisabled) onHoldChanged(true);
          },
          onTapUp: (_) {
            if (!isDisabled) onHoldChanged(false);
          },
          onTapCancel: () {
            if (!isDisabled) onHoldChanged(false);
          },
          child: SizedBox(
            height: 62,
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                child,
                if (isActive && !isDisabled) ...[
                  const SizedBox(height: 5),
                  Container(
                    width: 14,
                    height: 2,
                    decoration: BoxDecoration(
                      color: const Color(0xFF60A5FA),
                      borderRadius: BorderRadius.circular(1),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _FeatureTileCard extends StatelessWidget {
  const _FeatureTileCard({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.onTap,
  });

  final Widget icon;
  final String title;
  final String subtitle;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: const Color(0xFF252729),
      borderRadius: BorderRadius.circular(4),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(4),
        child: Container(
          height: 124,
          padding: const EdgeInsets.all(14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              icon,
              const Spacer(),
              Text(
                title,
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 15,
                  fontWeight: FontWeight.w700,
                  letterSpacing: -0.2,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                subtitle,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  color: Color(0xFFD1D3D6),
                  fontSize: 12,
                  height: 1.32,
                  fontWeight: FontWeight.w400,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _BottomNavItem extends StatelessWidget {
  const _BottomNavItem({
    required this.isSelected,
    required this.onTap,
    required this.painter,
  });

  final bool isSelected;
  final VoidCallback onTap;
  final CustomPainter painter;

  @override
  Widget build(BuildContext context) {
    return Expanded(
      child: InkWell(
        onTap: onTap,
        child: SizedBox(
          height: 58,
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              CustomPaint(
                size: const Size(24, 22),
                painter: painter,
              ),
              const SizedBox(height: 6),
              AnimatedContainer(
                duration: const Duration(milliseconds: 180),
                width: isSelected ? 18 : 0,
                height: 2.5,
                decoration: BoxDecoration(
                  color: Colors.white,
                  borderRadius: BorderRadius.circular(1.5),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

Paint _strokePaint(Color color, [double strokeWidth = 1.6]) {
  return Paint()
    ..color = color
    ..style = PaintingStyle.stroke
    ..strokeWidth = strokeWidth
    ..strokeCap = StrokeCap.round
    ..strokeJoin = StrokeJoin.round;
}

class _LockToggleIconPainter extends CustomPainter {
  _LockToggleIconPainter({required this.isLocked, required this.color});
  final bool isLocked;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final p = _strokePaint(color, 1.65);
    final bodyRect = RRect.fromRectAndRadius(
      const Rect.fromLTWH(4, 10, 16, 11.5),
      const Radius.circular(2.5),
    );
    canvas.drawRRect(bodyRect, p);
    canvas.drawLine(const Offset(12, 14), const Offset(12, 17.5), p);

    final shackle = Path();
    if (isLocked) {
      shackle.moveTo(8, 10);
      shackle.lineTo(8, 7);
      shackle.arcToPoint(const Offset(16, 7), radius: const Radius.circular(4));
      shackle.lineTo(16, 10);
    } else {
      shackle.moveTo(8, 10);
      shackle.lineTo(8, 6.5);
      shackle.arcToPoint(
        const Offset(16, 5.2),
        radius: const Radius.circular(4.2),
      );
      shackle.lineTo(18.5, 6.5);
    }
    canvas.drawPath(shackle, p);
  }

  @override
  bool shouldRepaint(covariant _LockToggleIconPainter old) =>
      old.isLocked != isLocked || old.color != color;
}

class _SeatIconPainter extends CustomPainter {
  _SeatIconPainter({required this.color});
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final p = _strokePaint(color, 1.65);
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        const Rect.fromLTWH(7.2, 2.2, 4.6, 3.6),
        const Radius.circular(1.6),
      ),
      p,
    );

    final seatPath = Path()
      ..moveTo(6.5, 7.2)
      ..lineTo(5.2, 17.0)
      ..quadraticBezierTo(5.0, 19.5, 7.6, 19.5)
      ..lineTo(18.5, 19.5)
      ..quadraticBezierTo(20.2, 19.5, 20.0, 17.8)
      ..quadraticBezierTo(19.8, 16.5, 17.8, 16.5)
      ..lineTo(10.5, 16.5)
      ..lineTo(11.4, 8.2)
      ..quadraticBezierTo(11.6, 7.0, 9.8, 7.0)
      ..lineTo(7.4, 7.0)
      ..close();
    canvas.drawPath(seatPath, p);
    canvas.drawLine(const Offset(8, 21.8), const Offset(17.5, 21.8), p);
  }

  @override
  bool shouldRepaint(covariant _SeatIconPainter old) => old.color != color;
}

class _StarterIconPainter extends CustomPainter {
  _StarterIconPainter({required this.color});
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final p = _strokePaint(color, 1.65);
    final center = Offset(size.width / 2, size.height / 2);
    canvas.drawArc(
      Rect.fromCircle(center: center, radius: 9.5),
      -math.pi * 0.35,
      math.pi * 1.7,
      false,
      p,
    );

    final bolt = Path()
      ..moveTo(13.2, 6.2)
      ..lineTo(8.8, 12.6)
      ..lineTo(12.2, 12.6)
      ..lineTo(10.8, 18.0)
      ..lineTo(15.4, 11.4)
      ..lineTo(12.0, 11.4)
      ..close();
    canvas.drawPath(bolt, p);
  }

  @override
  bool shouldRepaint(covariant _StarterIconPainter old) => old.color != color;
}

class _FuelIconPainter extends CustomPainter {
  _FuelIconPainter({required this.color});
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final p = _strokePaint(color, 1.65);
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        const Rect.fromLTWH(4.5, 3.5, 10.5, 17.5),
        const Radius.circular(1.8),
      ),
      p,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        const Rect.fromLTWH(6.7, 5.8, 6.1, 4.4),
        const Radius.circular(0.8),
      ),
      p,
    );
    canvas.drawLine(const Offset(3.5, 21), const Offset(16, 21), p);

    final hose = Path()
      ..moveTo(15, 9)
      ..lineTo(17.5, 9)
      ..quadraticBezierTo(19.2, 9, 19.2, 11)
      ..lineTo(19.2, 17.5)
      ..quadraticBezierTo(19.2, 19.5, 17.3, 19.5)
      ..quadraticBezierTo(15.5, 19.5, 15.5, 17.5)
      ..lineTo(15.5, 15.5);
    canvas.drawPath(hose, p);
    canvas.drawLine(const Offset(17.2, 5.0), const Offset(19.6, 7.6), p);
  }

  @override
  bool shouldRepaint(covariant _FuelIconPainter old) => old.color != color;
}

class _PowerOnOffIconPainter extends CustomPainter {
  _PowerOnOffIconPainter({required this.color});
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final p = _strokePaint(color, 1.65);
    final center = Offset(size.width / 2, size.height / 2 + 1);
    canvas.drawArc(
      Rect.fromCircle(center: center, radius: 8.5),
      -math.pi * 0.28,
      math.pi * 1.56,
      false,
      p,
    );
    canvas.drawLine(
      Offset(size.width / 2, 3.2),
      Offset(size.width / 2, 11.8),
      p,
    );
  }

  @override
  bool shouldRepaint(covariant _PowerOnOffIconPainter old) => old.color != color;
}

class _CarOutlineIconPainter extends CustomPainter {
  _CarOutlineIconPainter({required this.color});
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final p = _strokePaint(color, 1.3);
    final body = Path()
      ..moveTo(2, 13.5)
      ..lineTo(3.5, 9.2)
      ..lineTo(8.2, 5.2)
      ..lineTo(17.8, 5.2)
      ..lineTo(22.5, 9.5)
      ..lineTo(24.5, 10.5)
      ..lineTo(24.5, 14)
      ..lineTo(2, 14)
      ..close();
    canvas.drawPath(body, p);
    canvas.drawCircle(const Offset(6.8, 14.5), 2.1, p);
    canvas.drawCircle(const Offset(19.8, 14.5), 2.1, p);
  }

  @override
  bool shouldRepaint(covariant _CarOutlineIconPainter old) =>
      old.color != color;
}

class _BatteryPackIconPainter extends CustomPainter {
  _BatteryPackIconPainter({required this.color});
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final p = _strokePaint(color, 1.3);
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        const Rect.fromLTWH(2, 3, 17, 10),
        const Radius.circular(1.5),
      ),
      p,
    );
    canvas.drawLine(const Offset(5, 1.5), const Offset(8, 1.5), p);
    canvas.drawLine(const Offset(13, 1.5), const Offset(16, 1.5), p);
    canvas.drawLine(const Offset(6, 8), const Offset(10, 8), p);
    canvas.drawLine(const Offset(12, 8), const Offset(15, 8), p);
  }

  @override
  bool shouldRepaint(covariant _BatteryPackIconPainter old) => false;
}

class _VehicleFinderIconPainter extends CustomPainter {
  _VehicleFinderIconPainter({required this.color});
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final p = _strokePaint(color, 1.4);
    final car = Path()
      ..moveTo(2, 16)
      ..lineTo(3.5, 11.5)
      ..lineTo(13.5, 11.5)
      ..lineTo(15.5, 16)
      ..close();
    canvas.drawPath(car, p);
    canvas.drawCircle(const Offset(17.5, 6.5), 3.5, p);
    canvas.drawCircle(const Offset(17.5, 6.5), 1.0, p);
  }

  @override
  bool shouldRepaint(covariant _VehicleFinderIconPainter old) => false;
}

class _RemoteCamerasIconPainter extends CustomPainter {
  _RemoteCamerasIconPainter({required this.color});
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final p = _strokePaint(color, 1.4);
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        const Rect.fromLTWH(6, 5, 13, 9.5),
        const Radius.circular(2),
      ),
      p,
    );
    canvas.drawCircle(const Offset(12.5, 9.8), 2.3, p);
    canvas.save();
    canvas.translate(12.5, 11);
    canvas.rotate(-0.45);
    canvas.drawOval(
      Rect.fromCenter(center: Offset.zero, width: 23, height: 8),
      p,
    );
    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant _RemoteCamerasIconPainter old) => false;
}

class _NavCarIconPainter extends CustomPainter {
  _NavCarIconPainter({required this.color});
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final p = _strokePaint(color, 1.5);
    final body = Path()
      ..moveTo(4, 15)
      ..lineTo(5.5, 9)
      ..lineTo(8, 5)
      ..lineTo(16, 5)
      ..lineTo(18.5, 9)
      ..lineTo(20, 15)
      ..close();
    canvas.drawPath(body, p);
    canvas.drawLine(const Offset(5.5, 10), const Offset(18.5, 10), p);
    canvas.drawLine(const Offset(6, 15), const Offset(6, 17.5), p);
    canvas.drawLine(const Offset(18, 15), const Offset(18, 17.5), p);
  }

  @override
  bool shouldRepaint(covariant _NavCarIconPainter old) => old.color != color;
}

class _NavMapIconPainter extends CustomPainter {
  _NavMapIconPainter({required this.color});
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final p = _strokePaint(color, 1.4);
    final map = Path()
      ..moveTo(3, 6)
      ..lineTo(9, 4)
      ..lineTo(15, 6.5)
      ..lineTo(21, 4.5)
      ..lineTo(21, 17)
      ..lineTo(15, 19)
      ..lineTo(9, 16.5)
      ..lineTo(3, 18.5)
      ..close();
    canvas.drawPath(map, p);
    canvas.drawLine(const Offset(9, 4), const Offset(9, 16.5), p);
    canvas.drawLine(const Offset(15, 6.5), const Offset(15, 19), p);
  }

  @override
  bool shouldRepaint(covariant _NavMapIconPainter old) => old.color != color;
}

class _NavGlobeIconPainter extends CustomPainter {
  _NavGlobeIconPainter({required this.color});
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final p = _strokePaint(color, 1.4);
    const center = Offset(12, 11);
    canvas.drawCircle(center, 8.5, p);
    canvas.drawOval(Rect.fromCenter(center: center, width: 8, height: 17), p);
    canvas.drawLine(const Offset(3.5, 11), const Offset(20.5, 11), p);
  }

  @override
  bool shouldRepaint(covariant _NavGlobeIconPainter old) => old.color != color;
}

class _NavProfileIconPainter extends CustomPainter {
  _NavProfileIconPainter({required this.color});
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final p = _strokePaint(color, 1.4);
    canvas.drawCircle(const Offset(12, 7.2), 3.6, p);
    final shoulders = Path()
      ..moveTo(5, 18.5)
      ..quadraticBezierTo(5, 13.2, 12, 13.2)
      ..quadraticBezierTo(19, 13.2, 19, 18.5)
      ..close();
    canvas.drawPath(shoulders, p);
  }

  @override
  bool shouldRepaint(covariant _NavProfileIconPainter old) => old.color != color;
}

class _DottedCirclePainter extends CustomPainter {
  _DottedCirclePainter({required this.progress});
  final double progress;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = Colors.greenAccent.withAlpha(153)
      ..style = PaintingStyle.fill;
    final double radius = size.width / 2;
    const int dotsCount = 45;
    final double currentArc = 2 * math.pi * progress;
    for (int i = 0; i < dotsCount; i++) {
      final double angle = (2 * math.pi / dotsCount) * i;
      if (angle <= currentArc) {
        final double x = radius + radius * math.cos(angle + math.pi / 2);
        final double y = radius + radius * math.sin(angle + math.pi / 2);
        canvas.drawCircle(Offset(x, y), 2.2, paint);
      }
    }
  }

  @override
  bool shouldRepaint(covariant _DottedCirclePainter old) =>
      old.progress != progress;
}

class _ElectricSuvVectorPainter extends CustomPainter {
  _ElectricSuvVectorPainter({
    required this.headlightsOn,
    required this.alarmActive,
  });

  final bool headlightsOn;
  final bool alarmActive;

  @override
  void paint(Canvas canvas, Size size) {
    final bodyPaint = Paint()
      ..shader = const LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: [Color(0xFFF6F7F8), Color(0xFFC8CDD3)],
      ).createShader(Rect.fromLTWH(0, 0, size.width, size.height));

    final carBody = Path()
      ..moveTo(size.width * 0.12, size.height * 0.66)
      ..quadraticBezierTo(
        size.width * 0.14,
        size.height * 0.44,
        size.width * 0.34,
        size.height * 0.38,
      )
      ..lineTo(size.width * 0.52, size.height * 0.18)
      ..lineTo(size.width * 0.90, size.height * 0.18)
      ..lineTo(size.width * 0.96, size.height * 0.56)
      ..lineTo(size.width * 0.94, size.height * 0.78)
      ..lineTo(size.width * 0.16, size.height * 0.78)
      ..close();
    canvas.drawPath(carBody, bodyPaint);

    // Side window glass
    final windowPath = Path()
      ..moveTo(size.width * 0.54, size.height * 0.22)
      ..lineTo(size.width * 0.87, size.height * 0.22)
      ..lineTo(size.width * 0.91, size.height * 0.38)
      ..lineTo(size.width * 0.44, size.height * 0.38)
      ..close();
    canvas.drawPath(windowPath, Paint()..color = const Color(0xFF1D2024));

    // Dark front grille
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromLTWH(size.width * 0.18, size.height * 0.46, 26, 44),
        const Radius.circular(8),
      ),
      Paint()..color = const Color(0xFF1F2124),
    );

    // Headlight glow (red/coral if alarm blinking, cyan-blue if relay ON)
    final Color lightColor = alarmActive
        ? const Color(0xFFFF7675)
        : headlightsOn
            ? const Color(0xFF93C5FD)
            : const Color(0xFFE5E7EB);
    canvas.drawLine(
      Offset(size.width * 0.25, size.height * 0.45),
      Offset(size.width * 0.37, size.height * 0.43),
      _strokePaint(lightColor, 3.4),
    );

    // Wheels
    final wheelPaint = Paint()..color = const Color(0xFF15171A);
    final rimPaint = _strokePaint(const Color(0xFF9CA3AF), 1.6);
    canvas.drawCircle(
      Offset(size.width * 0.48, size.height * 0.74),
      29,
      wheelPaint,
    );
    canvas.drawCircle(
      Offset(size.width * 0.48, size.height * 0.74),
      18,
      rimPaint,
    );
    canvas.drawCircle(
      Offset(size.width * 0.87, size.height * 0.69),
      24,
      wheelPaint,
    );
    canvas.drawCircle(
      Offset(size.width * 0.87, size.height * 0.69),
      14,
      rimPaint,
    );
  }

  @override
  bool shouldRepaint(covariant _ElectricSuvVectorPainter old) =>
      old.headlightsOn != headlightsOn || old.alarmActive != alarmActive;
}
