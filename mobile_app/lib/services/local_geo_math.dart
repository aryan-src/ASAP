import 'dart:math' as math;

import 'package:mobile_app/services/api_service.dart';

class CachedSanctuary {
  final String id;
  final String name;
  final String type;
  final double latitude;
  final double longitude;
  final String? contactPhone;
  final bool isActive;

  const CachedSanctuary({
    required this.id,
    required this.name,
    required this.type,
    required this.latitude,
    required this.longitude,
    this.contactPhone,
    this.isActive = true,
  });

  factory CachedSanctuary.fromJson(Map<String, dynamic> json) {
    return CachedSanctuary(
      id: json['id'] as String,
      name: json['name'] as String,
      type: (json['type'] as String?) ?? 'security_post',
      latitude: (json['latitude'] as num).toDouble(),
      longitude: (json['longitude'] as num).toDouble(),
      contactPhone: json['contact_phone'] as String?,
      isActive: (json['is_active'] as bool?) ?? true,
    );
  }

  factory CachedSanctuary.fromDbMap(Map<String, dynamic> row) {
    return CachedSanctuary(
      id: row['id'] as String,
      name: row['name'] as String,
      type: (row['type'] as String?) ?? 'security_post',
      latitude: (row['latitude'] as num).toDouble(),
      longitude: (row['longitude'] as num).toDouble(),
      contactPhone: row['contact_phone'] as String?,
      isActive: ((row['is_active'] as num?) ?? 1) == 1,
    );
  }

  Map<String, dynamic> toDbMap() => {
        'id': id,
        'name': name,
        'type': type,
        'latitude': latitude,
        'longitude': longitude,
        'contact_phone': contactPhone,
        'is_active': isActive ? 1 : 0,
      };
}

class LocalGeoMath {
  static const double earthRadiusMeters = 6371000.0;

  /// Fallback campus benchmark havens used if offline before the first API sync.
  static const List<CachedSanctuary> defaultSeedSanctuaries = [
    CachedSanctuary(
      id: 'SANC_01',
      name: '24/7 Library Desk',
      type: 'study_hub',
      latitude: 26.513200,
      longitude: 80.233500,
      contactPhone: '+919876543210',
    ),
    CachedSanctuary(
      id: 'SANC_02',
      name: 'Campus Health Center',
      type: 'medical',
      latitude: 26.511000,
      longitude: 80.231500,
      contactPhone: '+919876543211',
    ),
    CachedSanctuary(
      id: 'SANC_03',
      name: 'Night Canteen',
      type: 'commercial',
      latitude: 26.514500,
      longitude: 80.234800,
      contactPhone: '+919876543212',
    ),
    CachedSanctuary(
      id: 'SANC_04',
      name: 'Girls Hostel Security Booth',
      type: 'security_post',
      latitude: 26.515500,
      longitude: 80.231000,
      contactPhone: '+919876543213',
    ),
    CachedSanctuary(
      id: 'SANC_05',
      name: 'Boys Hostel Security Gate',
      type: 'security_post',
      latitude: 26.509000,
      longitude: 80.236000,
      contactPhone: '+919876543214',
    ),
    CachedSanctuary(
      id: 'SANC_06',
      name: 'Campus Main Gate Guardhouse',
      type: 'security_post',
      latitude: 26.518500,
      longitude: 80.238000,
      contactPhone: '+919876543215',
    ),
  ];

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

  /// Offline Asymmetric Routing fallback: finds the nearest active haven within [maxRadiusM].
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
        );
      }
    }
    return closest;
  }
}
