import 'package:battery_plus/battery_plus.dart';

typedef BatteryLevelReader = Future<int?> Function();

/// Reads real device battery telemetry via `battery_plus`, returning `null`
/// cleanly if platform battery APIs are unavailable rather than faking a constant.
class DeviceStatusService {
  final BatteryLevelReader _batteryReader;

  DeviceStatusService({BatteryLevelReader? batteryReader, Battery? battery})
      : _batteryReader = batteryReader ??
            (() async {
              final client = battery ?? Battery();
              return client.batteryLevel;
            });

  Future<int?> readBatteryLevel() async {
    try {
      final level = await _batteryReader();
      if (level == null || level < 0 || level > 100) {
        return null;
      }
      return level;
    } catch (_) {
      return null;
    }
  }
}
