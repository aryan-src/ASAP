import 'dart:async';
import 'package:flutter/services.dart';
import 'package:geolocator/geolocator.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mobile_app/services/api_service.dart';
import 'package:mobile_app/services/audio_evidence_service.dart';
import 'package:mobile_app/services/location_service.dart';

void main() {
  runApp(const AsapApp());
}

enum SosScreenState { idle, countdown, sending, active }

class AsapApp extends StatelessWidget {
  const AsapApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'ASAP Campus SOS',
      debugShowCheckedModeBanner: false,
      theme: ThemeData.dark(useMaterial3: true).copyWith(
        scaffoldBackgroundColor: const Color(0xFF0D1117),
        colorScheme: const ColorScheme.dark(
          primary: Color(0xFFFF3B30),
          surface: Color(0xFF161B22),
        ),
      ),
      home: const SosHomeScreen(),
    );
  }
}

class SosHomeScreen extends StatefulWidget {
  const SosHomeScreen({super.key});

  @override
  State<SosHomeScreen> createState() => _SosHomeScreenState();
}

class _SosHomeScreenState extends State<SosHomeScreen> {
  static const String _userId = 'STU_101';

  // 10.0.2.2 routes from Android Emulator directly to your Mac's localhost
  final TextEditingController _urlController = TextEditingController(
    text: 'http://10.0.2.2:8000',
  );

  // Health check state
  bool _isTesting = false;
  bool? _isConnected;
  String _statusText = 'Not tested yet';

  // SOS workflow state
  SosScreenState _screenState = SosScreenState.idle;
  Timer? _countdownTimer;
  int _secondsRemaining = 5;
  double _cancelSlideValue = 0.0;

  // Active SOS response state
  SosTriggerResult? _activeResult;
  Position? _lastPosition;
  final AudioEvidenceService _audioService = AudioEvidenceService();
  AudioEvidenceState _audioState = const AudioEvidenceState();

  @override
  void dispose() {
    _countdownTimer?.cancel();
    unawaited(_audioService.dispose());
    _urlController.dispose();
    super.dispose();
  }

  Future<void> _testBackendConnection() async {
    setState(() {
      _isTesting = true;
      _statusText = 'Connecting...';
    });

    try {
      final status = await ApiService.checkHealth(_urlController.text);
      if (!mounted) return;
      setState(() {
        _isConnected = true;
        _statusText = status;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _isConnected = false;
        _statusText = 'Unreachable (check uvicorn & URL)';
      });
    } finally {
      if (mounted) {
        setState(() => _isTesting = false);
      }
    }
  }

  void _startCountdown() {
    _countdownTimer?.cancel();
    HapticFeedback.heavyImpact();

    setState(() {
      _screenState = SosScreenState.countdown;
      _secondsRemaining = 5;
      _cancelSlideValue = 0.0;
    });

    _countdownTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (!mounted) {
        timer.cancel();
        return;
      }

      if (_secondsRemaining > 1) {
        HapticFeedback.heavyImpact();
        setState(() {
          _secondsRemaining--;
        });
      } else {
        timer.cancel();
        _executeSosTrigger();
      }
    });
  }

  void _abortCountdown() {
    _countdownTimer?.cancel();
    HapticFeedback.mediumImpact();

    setState(() {
      _screenState = SosScreenState.idle;
      _secondsRemaining = 5;
      _cancelSlideValue = 0.0;
    });

    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: Text('SOS cancelled safely before alert was sent.'),
        backgroundColor: Color(0xFF1F6F3D),
        duration: Duration(seconds: 2),
      ),
    );
  }

  Future<void> _executeSosTrigger() async {
    setState(() {
      _screenState = SosScreenState.sending;
    });

    try {
      final Position pos = await LocationService.getCurrentLocation();
      final SosTriggerResult result = await ApiService.triggerSos(
        rawBaseUrl: _urlController.text,
        userId: _userId,
        latitude: pos.latitude,
        longitude: pos.longitude,
      );

      if (!mounted) return;
      HapticFeedback.vibrate();

      setState(() {
        _lastPosition = pos;
        _activeResult = result;
        _screenState = SosScreenState.active;
      });

      unawaited(
        _audioService.start(
          baseUrl: _urlController.text,
          incidentId: result.incidentId,
          onStatusChanged: (state) {
            if (mounted) {
              setState(() => _audioState = state);
            }
          },
        ),
      );
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _screenState = SosScreenState.idle;
      });
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(e.toString().replaceFirst('Exception: ', '')),
          backgroundColor: const Color(0xFF8E2222),
          duration: const Duration(seconds: 4),
        ),
      );
    }
  }

  Future<void> _resetScreen() async {
    _countdownTimer?.cancel();
    await _audioService.stop();
    if (!mounted) return;
    setState(() {
      _screenState = SosScreenState.idle;
      _activeResult = null;
      _lastPosition = null;
      _audioState = const AudioEvidenceState();
      _cancelSlideValue = 0.0;
    });
  }

  Color _parseHexColor(String hex) {
    final cleaned = hex.replaceFirst('#', '').trim();
    if (cleaned.length == 6) {
      final value = int.tryParse('FF$cleaned', radix: 16);
      if (value != null) return Color(value);
    }
    return const Color(0xFFFFBF00);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        backgroundColor: const Color(0xFF161B22),
        title: const Text(
          'PROJECT ASAP',
          style: TextStyle(fontWeight: FontWeight.bold, letterSpacing: 1.5),
        ),
        actions: [
          Container(
            margin: const EdgeInsets.only(right: 12),
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
            decoration: BoxDecoration(
              color: const Color(0xFF21262D),
              borderRadius: BorderRadius.circular(20),
              border: Border.all(color: Colors.white24),
            ),
            child: const Text(
              'STU_101 — Student',
              style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
            ),
          ),
        ],
      ),
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(20),
          child: switch (_screenState) {
            SosScreenState.idle => _buildIdleBody(),
            SosScreenState.countdown => _buildCountdownBody(),
            SosScreenState.sending => _buildSendingBody(),
            SosScreenState.active => _buildActiveBody(),
          },
        ),
      ),
    );
  }

  Widget _buildIdleBody() {
    final Color pillColor = _isConnected == null
        ? Colors.grey.shade700
        : (_isConnected! ? const Color(0xFF1F6F3D) : const Color(0xFF8E2222));

    return Column(
      children: [
        Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            color: const Color(0xFF161B22),
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: Colors.white12),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              TextField(
                controller: _urlController,
                keyboardType: TextInputType.url,
                decoration: const InputDecoration(
                  labelText: 'Backend URL',
                  hintText: 'http://10.0.2.2:8000',
                  border: OutlineInputBorder(),
                  isDense: true,
                ),
              ),
              const SizedBox(height: 10),
              Row(
                children: [
                  ElevatedButton.icon(
                    onPressed: _isTesting ? null : _testBackendConnection,
                    icon: _isTesting
                        ? const SizedBox(
                            width: 14,
                            height: 14,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.wifi_tethering, size: 18),
                    label: const Text('Test Connection'),
                    style: ElevatedButton.styleFrom(
                      backgroundColor: const Color(0xFF21262D),
                      foregroundColor: Colors.white,
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 8,
                      ),
                      decoration: BoxDecoration(
                        color: pillColor,
                        borderRadius: BorderRadius.circular(20),
                      ),
                      child: Text(
                        _statusText,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        textAlign: TextAlign.center,
                        style: const TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
        Expanded(
          child: Center(
            child: GestureDetector(
              onTap: _startCountdown,
              child: Container(
                width: 220,
                height: 220,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: const Color(0xFFD32F2F),
                  border: Border.all(
                    color: const Color(0xFFFF6659),
                    width: 6,
                  ),
                  boxShadow: [
                    BoxShadow(
                      color: const Color(0xFFFF3B30).withValues(alpha: 0.45),
                      blurRadius: 36,
                      spreadRadius: 8,
                    ),
                  ],
                ),
                child: const Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Icon(Icons.emergency_share, size: 54, color: Colors.white),
                    SizedBox(height: 10),
                    Text(
                      'TRIGGER SOS',
                      style: TextStyle(
                        fontSize: 22,
                        fontWeight: FontWeight.w900,
                        letterSpacing: 1.5,
                        color: Colors.white,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
        const Text(
          'Tap TRIGGER SOS to start a 5-second silent haptic countdown.',
          style: TextStyle(color: Colors.white54, fontSize: 12),
          textAlign: TextAlign.center,
        ),
      ],
    );
  }

  Widget _buildCountdownBody() {
    return Column(
      mainAxisAlignment: MainAxisAlignment.spaceBetween,
      children: [
        const Column(
          children: [
            SizedBox(height: 16),
            Text(
              'DISPATCHING SOS IN',
              style: TextStyle(
                fontSize: 16,
                fontWeight: FontWeight.bold,
                letterSpacing: 2,
                color: Color(0xFFFF6659),
              ),
            ),
            SizedBox(height: 6),
            Text(
              'Silent haptic pulse active — slide below to abort',
              style: TextStyle(color: Colors.white60, fontSize: 13),
            ),
          ],
        ),
        Container(
          width: 210,
          height: 210,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: const Color(0xFF2B1215),
            border: Border.all(color: const Color(0xFFFF3B30), width: 6),
          ),
          alignment: Alignment.center,
          child: Text(
            '$_secondsRemaining',
            style: const TextStyle(
              fontSize: 88,
              fontWeight: FontWeight.w900,
              color: Colors.white,
            ),
          ),
        ),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          decoration: BoxDecoration(
            color: const Color(0xFF161B22),
            borderRadius: BorderRadius.circular(40),
            border: Border.all(color: Colors.white24),
          ),
          child: Column(
            children: [
              const Text(
                'SLIDE RIGHT TO CANCEL SOS >>>',
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.bold,
                  letterSpacing: 1.2,
                  color: Colors.white70,
                ),
              ),
              SliderTheme(
                data: SliderTheme.of(context).copyWith(
                  trackHeight: 16,
                  thumbShape:
                      const RoundSliderThumbShape(enabledThumbRadius: 16),
                  activeTrackColor: const Color(0xFF1F6F3D),
                  inactiveTrackColor: const Color(0xFF21262D),
                  thumbColor: Colors.white,
                ),
                child: Slider(
                  value: _cancelSlideValue,
                  onChanged: (value) {
                    if (value >= 0.85) {
                      _abortCountdown();
                    } else {
                      setState(() => _cancelSlideValue = value);
                    }
                  },
                  onChangeEnd: (value) {
                    if (value < 0.85 && mounted) {
                      setState(() => _cancelSlideValue = 0.0);
                    }
                  },
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildSendingBody() {
    return const Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          CircularProgressIndicator(color: Color(0xFFFF3B30)),
          SizedBox(height: 20),
          Text(
            'Locking GPS & Alerting Campus Security...',
            style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
            textAlign: TextAlign.center,
          ),
        ],
      ),
    );
  }

  Widget _buildActiveBody() {
    final result = _activeResult!;
    final haven = result.nearestHaven;
    final otpColor = _parseHexColor(result.visualOtpColor);
    final otpTextColor =
        otpColor.computeLuminance() > 0.5 ? Colors.black : Colors.white;

    return SingleChildScrollView(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // Active Incident Header
          Container(
            padding: const EdgeInsets.all(16),
            decoration: BoxDecoration(
              color: const Color(0xFF331114),
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: const Color(0xFFFF3B30), width: 1.5),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 4,
                      ),
                      decoration: BoxDecoration(
                        color: const Color(0xFFFF3B30),
                        borderRadius: BorderRadius.circular(20),
                      ),
                      child: Text(
                        'SOS ${result.status}',
                        style: const TextStyle(
                          fontWeight: FontWeight.w900,
                          fontSize: 12,
                          color: Colors.white,
                        ),
                      ),
                    ),
                    Text(
                      result.incidentId,
                      style: const TextStyle(
                        fontWeight: FontWeight.bold,
                        fontSize: 15,
                        color: Colors.white,
                      ),
                    ),
                  ],
                ),
                if (_lastPosition != null) ...[
                  const SizedBox(height: 8),
                  Text(
                    'GPS Sent: ${_lastPosition!.latitude.toStringAsFixed(6)}, '
                    '${_lastPosition!.longitude.toStringAsFixed(6)}',
                    style: const TextStyle(color: Colors.white70, fontSize: 12),
                  ),
                ],
              ],
            ),
          ),

          const SizedBox(height: 16),

          // Asymmetric Routing Safe-Haven Card
          Container(
            padding: const EdgeInsets.all(18),
            decoration: BoxDecoration(
              color: const Color(0xFF161B22),
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: const Color(0xFF2EA043), width: 1.5),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Row(
                  children: [
                    Icon(Icons.directions_run, color: Color(0xFF3FB950)),
                    SizedBox(width: 8),
                    Text(
                      'ASYMMETRIC ROUTING — MOVE TO SAFETY',
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.bold,
                        letterSpacing: 1,
                        color: Color(0xFF3FB950),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                if (haven != null) ...[
                  Text(
                    'Move to ${haven.name}',
                    style: const TextStyle(
                      fontSize: 22,
                      fontWeight: FontWeight.bold,
                      color: Colors.white,
                    ),
                  ),
                  const SizedBox(height: 6),
                  Text(
                    '${haven.distanceM.toStringAsFixed(1)}m away  •  ${haven.id} alerted',
                    style: const TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w600,
                      color: Colors.white70,
                    ),
                  ),
                ] else ...[
                  const Text(
                    'No Safe Haven within 500m',
                    style: TextStyle(
                      fontSize: 19,
                      fontWeight: FontWeight.bold,
                      color: Colors.white,
                    ),
                  ),
                  const SizedBox(height: 4),
                  const Text(
                    'Campus Security Dispatch has your live GPS.',
                    style: TextStyle(color: Colors.white70),
                  ),
                ],
              ],
            ),
          ),

          const SizedBox(height: 16),

          // Visual OTP Handshake Card
          Container(
            padding: const EdgeInsets.symmetric(vertical: 24, horizontal: 18),
            decoration: BoxDecoration(
              color: otpColor,
              borderRadius: BorderRadius.circular(14),
            ),
            child: Column(
              children: [
                Text(
                  'VISUAL OTP HANDSHAKE (10m VERIFICATION)',
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w800,
                    letterSpacing: 1.1,
                    color: otpTextColor.withValues(alpha: 0.8),
                  ),
                ),
                const SizedBox(height: 8),
                Text(
                  result.visualOtpCode,
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 32,
                    fontWeight: FontWeight.w900,
                    letterSpacing: 2,
                    color: otpTextColor,
                  ),
                ),
              ],
            ),
          ),

          const SizedBox(height: 16),

          // Live Audio Evidence Status Strip
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
            decoration: BoxDecoration(
              color: const Color(0xFF161B22),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(
                color: _audioState.isRecording
                    ? const Color(0xFFFF3B30)
                    : Colors.white24,
              ),
            ),
            child: Row(
              children: [
                Icon(
                  _audioState.isRecording ? Icons.mic : Icons.mic_off,
                  color: _audioState.isRecording
                      ? const Color(0xFFFF3B30)
                      : Colors.white54,
                  size: 20,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    _audioState.statusSummary,
                    style: const TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                      color: Colors.white,
                    ),
                  ),
                ),
              ],
            ),
          ),

          const SizedBox(height: 20),

          // Temporary Reset Button (replaced by PIN Cancel dialog later)
          OutlinedButton.icon(
            onPressed: _resetScreen,
            icon: const Icon(Icons.refresh),
            label: const Text('Reset Screen (Dev Test)'),
            style: OutlinedButton.styleFrom(
              foregroundColor: Colors.white70,
              side: const BorderSide(color: Colors.white24),
              padding: const EdgeInsets.symmetric(vertical: 14),
            ),
          ),
        ],
      ),
    );
  }
}
