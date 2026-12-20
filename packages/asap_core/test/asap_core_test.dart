import 'dart:convert';

import 'package:asap_core/asap_core.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

const List<CachedSanctuary> _fixtureSanctuaries = [
  CachedSanctuary(
    id: 'TEST_SANC_01',
    name: 'Test Library Haven',
    type: 'study_hub',
    latitude: 10.0009,
    longitude: 10.0006,
    contactPhone: '+000000000001',
  ),
  CachedSanctuary(
    id: 'TEST_SANC_02',
    name: 'Test Far Gate',
    type: 'security_post',
    latitude: 10.0062,
    longitude: 10.0051,
    contactPhone: '+000000000002',
  ),
];

void main() {
  test('SosTriggerResult parses API_CONTRACT JSON accurately', () {
    final result = SosTriggerResult.fromJson({
      'incident_id': 'INC_42',
      'status': 'ACTIVE',
      'visual_otp_color': '#FFBF00',
      'visual_otp_code': 'AMBER FALCON',
      'nearest_haven': {
        'id': 'TEST_SANC_01',
        'name': 'Test Library Haven',
        'distance_m': 119.7,
        'latitude': 10.0009,
        'longitude': 10.0006,
      },
    });

    expect(result.incidentId, 'INC_42');
    expect(result.status, 'ACTIVE');
    expect(result.visualOtpColor, '#FFBF00');
    expect(result.visualOtpCode, 'AMBER FALCON');
    expect(result.nearestHaven?.name, 'Test Library Haven');
    expect(result.nearestHaven?.distanceM, 119.7);
  });

  test('AudioUploadResult parses storage_path and tolerates missing path', () {
    final upload = AudioUploadResult.fromJson({
      'status': 'saved',
      'incident_id': 'INC_42',
      'chunk_index': 1,
      'storage_path': 'INC_42_chunk_1.m4a',
      'hash_verified': true,
    });
    expect(upload.status, 'saved');
    expect(upload.incidentId, 'INC_42');
    expect(upload.chunkIndex, 1);
    expect(upload.storagePath, 'INC_42_chunk_1.m4a');
    expect(upload.hashVerified, isTrue);

    final missingPath = AudioUploadResult.fromJson({
      'status': 'saved',
      'incident_id': 'INC_42',
      'chunk_index': 2,
      'hash_verified': false,
    });
    expect(missingPath.storagePath, isNull);
    expect(missingPath.hashVerified, isFalse);
  });

  test('SosCancelResult distinguishes real PIN vs duress PIN', () {
    final realRes = SosCancelResult.fromJson({
      'action': 'STOP_ALL',
      'status': 'RESOLVED',
    });
    expect(realRes.isStopAll, isTrue);
    expect(realRes.isDuressStealth, isFalse);

    final duressRes = SosCancelResult.fromJson({
      'action': 'FAKE_CANCEL_CONTINUE_SILENTLY',
      'status': 'ACTIVE',
    });
    expect(duressRes.isStopAll, isFalse);
    expect(duressRes.isDuressStealth, isTrue);
  });

  test('CachedSanctuary round-trips DB maps cleanly', () {
    const haven = CachedSanctuary(
      id: 'TEST_SANC_99',
      name: 'North Gate',
      type: 'security_post',
      latitude: 10.0,
      longitude: 10.0,
      contactPhone: '+000000000099',
      isActive: true,
    );
    final decoded = CachedSanctuary.fromDbMap(haven.toDbMap());
    expect(decoded.id, 'TEST_SANC_99');
    expect(decoded.name, 'North Gate');
    expect(decoded.contactPhone, '+000000000099');
    expect(decoded.isActive, isTrue);
  });

  test('LocalGeoMath finds nearest sanctuary from cached campus list', () {
    expect(
      LocalGeoMath.findNearestHaven(10.0, 10.0, const []),
      isNull,
    );

    final haven = LocalGeoMath.findNearestHaven(
      10.0,
      10.0,
      _fixtureSanctuaries,
    );

    expect(haven, isNotNull);
    expect(haven!.id, 'TEST_SANC_01');
    expect(haven.name, 'Test Library Haven');
    expect(haven.distanceM, inInclusiveRange(110.0, 130.0));
    expect(haven.contactPhone, '+000000000001');

    final missingPhoneHaven = CachedSanctuary.fromJson({
      'id': 'TEST_NO_PHONE',
      'name': 'Test Gate',
      'latitude': 10.0,
      'longitude': 10.0,
    });
    expect(missingPhoneHaven.contactPhone, '');

    expect(
      LocalGeoMath.resolveSmsRecipient(haven: haven),
      '+000000000001',
    );
    expect(
      LocalGeoMath.resolveSmsRecipient(haven: null),
      isNull,
    );
    expect(
      LocalGeoMath.resolveSmsRecipient(
        haven: null,
        fallbackPhone: '+000000000999',
      ),
      '+000000000999',
    );

    final smsUri = LocalGeoMath.buildOfflineSmsUri(
      recipientPhone: '+000000000999',
      smsBody: 'ASAP_SOS|STU_101|10.000000,10.000000|MoveTo:TEST_SANC_01 Help Now',
    );
    expect(smsUri.scheme, 'sms');
    expect(smsUri.path, '+000000000999');
    expect(smsUri.toString(), startsWith('sms:+000000000999?body='));
    expect(smsUri.query.contains('Help%20Now'), isTrue);
    expect(smsUri.query.contains('Help+Now'), isFalse);
    expect(
      () => LocalGeoMath.buildOfflineSmsUri(recipientPhone: '', smsBody: 'test'),
      throwsArgumentError,
    );

    final outOfRange = LocalGeoMath.findNearestHaven(
      28.0,
      80.0,
      _fixtureSanctuaries,
    );
    expect(outOfRange, isNull);
  });

  test('LocalGeoMath.haversineMeters computes zero and known lat delta', () {
    expect(LocalGeoMath.haversineMeters(10.0, 10.0, 10.0, 10.0),
        closeTo(0.0, 0.01));
    final dist = LocalGeoMath.haversineMeters(10.0, 10.0, 10.001, 10.0);
    expect(dist, inInclusiveRange(106.0, 116.0));
  });

  test('ApiService normalizes URLs, attaches Bearer token, omits user_id, and handles 401/auth endpoints',
      () async {
    expect(
      ApiService.normalizeBaseUrl('  https://example.com/// '),
      'https://example.com',
    );
    expect(CachedSanctuary.defaultSmsGatewayNumber, kFallbackSmsGatewayNumber);
    expect(kFallbackSmsGatewayNumber, '');

    ApiService.tokenProvider = () async => 'jwt_test_token';
    String? unauthorizedSource;
    ApiService.onUnauthorized = (source) {
      unauthorizedSource = source;
    };

    try {
      Map<String, dynamic>? capturedTriggerBody;
      Map<String, dynamic>? capturedCancelBody;
      String? capturedAuthHeader;

      final mockClient = MockClient((http.Request request) async {
        capturedAuthHeader = request.headers['Authorization'];

        if (request.url.path == '/health') {
          return http.Response(
            jsonEncode({'status': 'ASAP backend alive'}),
            200,
          );
        }
        if (request.url.path == '/api/v1/auth/login') {
          final body = jsonDecode(request.body) as Map<String, dynamic>;
          if (body['password'] == 'bad') {
            return http.Response(
              jsonEncode({'detail': 'Invalid credentials'}),
              401,
            );
          }
          return http.Response(
            jsonEncode({
              'access_token': 'fresh_jwt',
              'role': 'student',
              'user_id': body['user_id'],
              'campus_id': 'test_campus',
            }),
            200,
          );
        }
        if (request.url.path == '/api/v1/campus/config') {
          return http.Response(
            jsonEncode({
              'campus_id': 'test_campus',
              'name': 'Test Campus',
              'center_lat': 10.0,
              'center_lon': 10.0,
              'radius_m': 600.0,
              'min_radius_m': 0.0,
              'sanctuaries': [
                {
                  'id': 'TEST_SANC_01',
                  'name': 'Test Library Haven',
                  'type': 'study_hub',
                  'latitude': 10.0009,
                  'longitude': 10.0006,
                  'contact_phone': '+000000000001',
                  'is_active': true,
                }
              ],
            }),
            200,
          );
        }
        if (request.url.path == '/api/v1/sos/trigger') {
          capturedTriggerBody =
              jsonDecode(request.body) as Map<String, dynamic>;
          return http.Response(
            jsonEncode({
              'incident_id': 'INC_CORE_1',
              'status': 'ACTIVE',
              'visual_otp_color': '#FFBF00',
              'visual_otp_code': 'AMBER FALCON',
            }),
            201,
          );
        }
        if (request.url.path == '/api/v1/auth/verify-pin') {
          final body = jsonDecode(request.body) as Map<String, dynamic>;
          if (body['pin'] == '1111') {
            return http.Response(jsonEncode({'action': 'STOP_ALL'}), 200);
          }
          if (body['pin'] == 'locked') {
            return http.Response(
              jsonEncode({'detail': 'Too many failed PIN attempts. Please try again later.'}),
              429,
            );
          }
          return http.Response(jsonEncode({'detail': 'Invalid PIN'}), 403);
        }
        if (request.url.path == '/api/v1/sos/INC_CORE_1/cancel') {
          capturedCancelBody = jsonDecode(request.body) as Map<String, dynamic>;
          return http.Response(
            jsonEncode({'action': 'STOP_ALL', 'status': 'RESOLVED'}),
            200,
          );
        }
        if (request.url.path == '/api/v1/sanctuaries') {
          return http.Response(jsonEncode({'detail': 'Expired'}), 401);
        }
        return http.Response('Not found', 404);
      });

      final health = await ApiService.checkHealth(
        'https://example.com/',
        client: mockClient,
      );
      expect(health, 'ASAP backend alive');

      final session = await ApiService.login(
        rawBaseUrl: 'https://example.com',
        userId: 'STU_101',
        password: 'good_password',
        client: mockClient,
      );
      expect(session.accessToken, 'fresh_jwt');
      expect(session.role, 'student');
      expect(session.campusId, 'test_campus');

      await expectLater(
        () => ApiService.login(
          rawBaseUrl: 'https://example.com',
          userId: 'STU_101',
          password: 'bad',
          client: mockClient,
        ),
        throwsA(isA<ApiHttpException>()
            .having((e) => e.statusCode, 'statusCode', 401)),
      );
      expect(unauthorizedSource, isNull); // login 401 must not trigger session expiry hook

      final campus = await ApiService.fetchCampusConfig(
        'https://example.com',
        client: mockClient,
      );
      expect(capturedAuthHeader, 'Bearer jwt_test_token');
      expect(campus.campusId, 'test_campus');
      expect(campus.name, 'Test Campus');
      expect(campus.radiusM, 600.0);
      expect(campus.sanctuaries.length, 1);

      final sos = await ApiService.triggerSos(
        rawBaseUrl: 'https://example.com',
        latitude: 10.0,
        longitude: 10.0,
        batteryLevel: 63,
        client: mockClient,
      );
      expect(sos.incidentId, 'INC_CORE_1');
      expect(sos.status, 'ACTIVE');
      expect(capturedAuthHeader, 'Bearer jwt_test_token');
      expect(capturedTriggerBody, isNotNull);
      expect(capturedTriggerBody!.containsKey('user_id'), isFalse);
      expect(capturedTriggerBody!['battery_level'], 63);

      final verifyOk = await ApiService.verifyPin(
        rawBaseUrl: 'https://example.com',
        pin: '1111',
        client: mockClient,
      );
      expect(verifyOk.isStopAll, isTrue);

      await expectLater(
        () => ApiService.verifyPin(
          rawBaseUrl: 'https://example.com',
          pin: 'locked',
          client: mockClient,
        ),
        throwsA(isA<ApiHttpException>()
            .having((e) => e.statusCode, 'statusCode', 429)),
      );

      final cancelled = await ApiService.cancelSos(
        baseUrl: 'https://example.com',
        incidentId: 'INC_CORE_1',
        pin: '1111',
        client: mockClient,
      );
      expect(cancelled.isStopAll, isTrue);
      expect(capturedCancelBody, {'pin': '1111'});
      expect(capturedCancelBody!.containsKey('user_id'), isFalse);

      await expectLater(
        () => ApiService.fetchSanctuaries(
          'https://example.com',
          client: mockClient,
        ),
        throwsA(isA<ApiUnauthorizedException>()),
      );
      expect(unauthorizedSource, 'sanctuaries');
    } finally {
      ApiService.tokenProvider = null;
      ApiService.onUnauthorized = null;
    }
  });

  test('LocalGeoMath.buildOfflineSmsBody formats unavailable and last_known honestly without 0.000000', () {
    const unavailableFix = SosLocationFix(
      latitude: null,
      longitude: null,
      source: SosLocationFix.sourceUnavailable,
      capturedAt: '2026-12-20T05:00:00Z',
    );
    final unavailableSms = LocalGeoMath.buildOfflineSmsBody(
      studentLabel: 'STU_101',
      location: unavailableFix,
    );
    expect(unavailableSms, contains('location unavailable'));
    expect(unavailableSms, isNot(contains('0.000000')));

    const lastKnownFix = SosLocationFix(
      latitude: 26.784114,
      longitude: 80.992029,
      source: SosLocationFix.sourceLastKnown,
      ageSeconds: 95,
      accuracyM: 22.5,
      capturedAt: '2026-12-20T04:58:25Z',
    );
    final staleSms = LocalGeoMath.buildOfflineSmsBody(
      studentLabel: 'STU_101',
      location: lastKnownFix,
      haven: const NearestHaven(
        id: 'SANC_01',
        name: 'Gate',
        distanceM: 50.0,
        latitude: 26.7842,
        longitude: 80.9921,
      ),
    );
    expect(staleSms, contains('95s old'));
    expect(staleSms, contains('last-known'));
    expect(staleSms, contains('MoveTo:SANC_01'));
  });

  test('ApiService.triggerSos sends location metadata and never sends (0,0) or fabricated coords when unavailable',
      () async {
    final sentBodies = <Map<String, dynamic>>[];
    final mockClient = MockClient((request) async {
      final body = jsonDecode(request.body) as Map<String, dynamic>;
      sentBodies.add(body);
      final hasCoords = body.containsKey('latitude');
      return http.Response(
        jsonEncode({
          'incident_id': hasCoords ? 'INC_META' : 'INC_UNAVAIL',
          'status': 'ACTIVE',
          'location_status': hasCoords ? 'stale' : 'unavailable',
          'location_age_seconds': hasCoords ? 120 : null,
          'visual_otp_color': '#FFBF00',
          'visual_otp_code': 'AMBER FALCON',
        }),
        201,
      );
    });

    final unavailRes = await ApiService.triggerSos(
      rawBaseUrl: 'https://example.com',
      latitude: null,
      longitude: null,
      locationSource: SosLocationFix.sourceUnavailable,
      client: mockClient,
    );
    expect(unavailRes.locationStatus, 'unavailable');
    expect(sentBodies[0]['location_source'], 'unavailable');
    expect(sentBodies[0].containsKey('latitude'), isFalse);
    expect(sentBodies[0].containsKey('longitude'), isFalse);

    // Null Island (0, 0) must also be downgraded to unavailable (no (0, 0) sent)
    await ApiService.triggerSos(
      rawBaseUrl: 'https://example.com',
      latitude: 0.0,
      longitude: 0.0,
      locationSource: SosLocationFix.sourceLive,
      client: mockClient,
    );
    expect(sentBodies[1]['location_source'], 'unavailable');
    expect(sentBodies[1].containsKey('latitude'), isFalse);

    final staleRes = await ApiService.triggerSos(
      rawBaseUrl: 'https://example.com',
      latitude: 10.0,
      longitude: 10.0,
      locationSource: SosLocationFix.sourceLastKnown,
      locationAccuracyM: 34.5,
      locationAgeSeconds: 120,
      client: mockClient,
    );
    expect(staleRes.locationStatus, 'stale');
    expect(staleRes.locationAgeSeconds, 120);
    expect(sentBodies[2]['location_source'], 'last_known');
    expect(sentBodies[2]['location_accuracy_m'], 34.5);
    expect(sentBodies[2]['location_age_seconds'], 120);
  });
}
