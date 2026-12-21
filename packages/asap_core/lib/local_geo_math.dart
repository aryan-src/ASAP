import 'dart:math' as math;

import 'package:asap_core/models.dart';

class LocalGeoMath {
  static const double earthRadiusMeters = 6371000.0;

  static double _toRadians(double deg) => deg * math.pi / 180.0;

  /// Great-circle distance in meters using the Haversine formula.
  static double haversineMeters(
    double lat1,
    double lon1,
    double lat2,
    double lon2,
  ) {
    final phi1 = _toRadians(lat1);
    final phi2 = _toRadians(lat2);
    final deltaPhi = _toRadians(lat2 - lat1);
    final deltaLambda = _toRadians(lon2 - lon1);

    final a = math.pow(math.sin(deltaPhi / 2.0), 2) +
        math.cos(phi1) *
            math.cos(phi2) *
            math.pow(math.sin(deltaLambda / 2.0), 2);
    final c = 2.0 * math.atan2(math.sqrt(a), math.sqrt(1.0 - a));
    return earthRadiusMeters * c;
  }

  /// Offline Asymmetric Routing fallback: finds the nearest active haven within [maxRadiusM]
  /// from the campus sanctuaries synced into local SQLite.
  static NearestHaven? findNearestHaven(
    double lat,
    double lon,
    List<CachedSanctuary> sanctuaries, {
    double maxRadiusM = 500.0,
  }) {
    NearestHaven? closest;
    double bestDist = double.infinity;

    for (final s in sanctuaries) {
      if (!s.isActive) continue;
      final dist = haversineMeters(lat, lon, s.latitude, s.longitude);
      if (dist <= maxRadiusM && dist < bestDist) {
        bestDist = dist;
        closest = NearestHaven(
          id: s.id,
          name: s.name,
          distanceM: double.parse(dist.toStringAsFixed(1)),
          latitude: s.latitude,
          longitude: s.longitude,
          contactPhone: s.contactPhone,
        );
      }
    }
    return closest;
  }

  /// Resolves a valid campus SMS recipient number, returning `null` if neither
  /// the nearest haven nor [fallbackPhone] (defaults to [kFallbackSmsGatewayNumber])
  /// has a configured number.
  static String? resolveSmsRecipient({
    NearestHaven? haven,
    List<CachedSanctuary> sanctuaries = const [],
    String fallbackPhone = kFallbackSmsGatewayNumber,
  }) {
    final havenPhone = haven?.contactPhone?.trim();
    if (havenPhone != null && havenPhone.isNotEmpty) {
      return havenPhone;
    }
    if (haven != null) {
      for (final s in sanctuaries) {
        if (s.id == haven.id && s.contactPhone.trim().isNotEmpty) {
          return s.contactPhone.trim();
        }
      }
    }
    final trimmedFallback = fallbackPhone.trim();
    return trimmedFallback.isNotEmpty ? trimmedFallback : null;
  }

  /// Formats offline SMS text honestly: says `location unavailable` (never `0.000000`)
  /// when coordinates are missing, and includes age when `last_known`.
  static String buildOfflineSmsBody({
    required String studentLabel,
    required SosLocationFix location,
    NearestHaven? haven,
  }) {
    if (location.isUnavailable) {
      return 'ASAP_SOS|$studentLabel|location unavailable|MoveTo:DISPATCH';
    }
    final latStr = location.latitude!.toStringAsFixed(6);
    final lonStr = location.longitude!.toStringAsFixed(6);
    final moveTarget = haven?.id ?? 'DISPATCH';
    if (location.source == SosLocationFix.sourceLastKnown) {
      final ageSuffix = location.ageSeconds != null
          ? ' (last-known, ${location.ageSeconds}s old)'
          : ' (last-known)';
      return 'ASAP_SOS|$studentLabel|$latStr,$lonStr$ageSuffix|MoveTo:$moveTarget';
    }
    return 'ASAP_SOS|$studentLabel|$latStr,$lonStr|MoveTo:$moveTarget';
  }

  /// Builds `sms:<phone>?body=...` using Uri.encodeComponent so Google Messages
  /// populates the recipient directly and renders spaces cleanly without `+`.
  static Uri buildOfflineSmsUri({
    required String recipientPhone,
    required String smsBody,
  }) {
    final trimmedPhone = recipientPhone.trim();
    if (trimmedPhone.isEmpty) {
      throw ArgumentError.value(
        recipientPhone,
        'recipientPhone',
        'SMS recipient phone number must not be empty',
      );
    }
    return Uri.parse(
      'sms:$trimmedPhone?body=${Uri.encodeComponent(smsBody)}',
    );
  }
}
