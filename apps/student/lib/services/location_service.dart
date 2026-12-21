import 'dart:async';
import 'dart:math' as math;

import 'package:asap_core/asap_core.dart';
import 'package:geolocator/geolocator.dart';

/// Captures honest GPS telemetry without ever inventing coordinates or silently
/// substituting an old/default fix.
///
/// Live GPS waits at most [liveTimeout] (5 seconds) so an indoor emergency SOS
/// never stalls for >5s before falling back to `getLastKnownPosition()` (explicitly
/// marked `'last_known'` with real age in seconds) or `'unavailable'` (`null` coords).
class LocationService {
  static const Duration liveTimeout = Duration(seconds: 5);

  static bool _isValidCoordinate(Position pos) {
    return pos.latitude.isFinite &&
        pos.longitude.isFinite &&
        pos.latitude >= -90.0 &&
        pos.latitude <= 90.0 &&
        pos.longitude >= -180.0 &&
        pos.longitude <= 180.0 &&
        !(pos.latitude == 0.0 && pos.longitude == 0.0);
  }

  static double? _sanitizeAccuracy(Position pos) {
    final acc = pos.accuracy;
    if (!acc.isFinite || acc < 0) return null;
    return double.parse(acc.toStringAsFixed(1));
  }

  static SosLocationFix _buildFix({
    required Position pos,
    required String source,
    required DateTime nowUtc,
  }) {
    final fixTimeUtc = pos.timestamp.toUtc();
    final ageSeconds = math.max(0, nowUtc.difference(fixTimeUtc).inSeconds);
    return SosLocationFix(
      latitude: pos.latitude,
      longitude: pos.longitude,
      source: source,
      ageSeconds: ageSeconds,
      accuracyM: _sanitizeAccuracy(pos),
      capturedAt: fixTimeUtc.toIso8601String(),
    );
  }

  static SosLocationFix _unavailable(DateTime nowUtc) {
    return SosLocationFix(
      latitude: null,
      longitude: null,
      source: SosLocationFix.sourceUnavailable,
      ageSeconds: null,
      accuracyM: null,
      capturedAt: nowUtc.toIso8601String(),
    );
  }

  /// Resolves the best honest location fix without throwing on disabled/denied/errored GPS.
  static Future<SosLocationFix> getCurrentLocation({
    Future<bool> Function()? isLocationServiceEnabled,
    Future<LocationPermission> Function()? checkPermission,
    Future<LocationPermission> Function()? requestPermission,
    Future<Position> Function(LocationSettings settings)? getCurrentPosition,
    Future<Position?> Function()? getLastKnownPosition,
    DateTime Function()? nowProvider,
  }) async {
    final nowFn = nowProvider ?? () => DateTime.now().toUtc();
    final checkEnabled =
        isLocationServiceEnabled ?? Geolocator.isLocationServiceEnabled;
    final checkPerm = checkPermission ?? Geolocator.checkPermission;
    final reqPerm = requestPermission ?? Geolocator.requestPermission;
    final fetchLive = getCurrentPosition ??
        ((LocationSettings settings) =>
            Geolocator.getCurrentPosition(locationSettings: settings));
    final fetchLastKnown =
        getLastKnownPosition ?? Geolocator.getLastKnownPosition;

    try {
      final bool serviceEnabled = await checkEnabled();
      if (!serviceEnabled) {
        return _unavailable(nowFn());
      }

      LocationPermission permission = await checkPerm();
      if (permission == LocationPermission.denied) {
        permission = await reqPerm();
        if (permission == LocationPermission.denied) {
          return _unavailable(nowFn());
        }
      }
      if (permission == LocationPermission.deniedForever) {
        return _unavailable(nowFn());
      }
    } catch (_) {
      return _unavailable(nowFn());
    }

    try {
      final Position livePos = await fetchLive(
        const LocationSettings(
          accuracy: LocationAccuracy.high,
          timeLimit: liveTimeout,
        ),
      );
      if (_isValidCoordinate(livePos)) {
        return _buildFix(
          pos: livePos,
          source: SosLocationFix.sourceLive,
          nowUtc: nowFn(),
        );
      }
    } catch (_) {
      // Timeout or provider failure: check last-known position below.
    }

    try {
      final Position? lastKnown = await fetchLastKnown();
      if (lastKnown != null && _isValidCoordinate(lastKnown)) {
        return _buildFix(
          pos: lastKnown,
          source: SosLocationFix.sourceLastKnown,
          nowUtc: nowFn(),
        );
      }
    } catch (_) {
      // Ignore secondary lookup failure and report honest unavailability.
    }

    return _unavailable(nowFn());
  }
}
