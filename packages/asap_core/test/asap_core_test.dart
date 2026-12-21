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

  test('ActiveIncident, AudioSignedChunk expiry, and GuardPushAlert hide raw coords',
      () {
    final live = ActiveIncident.fromJson({
      'incident_id': 'INC_LIVE_1',
      'user_id': 'STU_101',
      'user_name': 'Student 101',
      'campus_id': 'pw_lko_demo',
      'latitude': 26.7841,
      'longitude': 80.9920,
      'location_status': 'live',
      'location_age_seconds': 3,
      'location_accuracy_m': 8.2,
      'battery_level': 64,
      'status': 'ACTIVE',
      'is_duress': false,
      'visual_otp_color': '#FFBF00',
      'visual_otp_code': 'AMBER FALCON',
      'nearest_haven': {
        'id': 'SANC_01',
        'name': 'Lulu Mall',
        'distance_m': 110.5,
        'latitude': 26.7843,
        'longitude': 80.9915,
      },
      'created_at': '2026-12-20T10:00:00Z',
      'audio_evidence': [
        {
          'chunk_index': 1,
          'storage_path': 'INC_LIVE_1_chunk_1.m4a',
          'sha256_hash': 'abc123',
          'hash_verified': true,
          'recorded_at': '2026-12-20T10:00:15Z',
        },
      ],
    });
    expect(live.hasUsableCoordinates, isTrue);
    expect(live.locationSummaryText, 'Live GPS');
    expect(live.audioEvidence.single.chunkIndex, 1);

    final stale = ActiveIncident.fromJson({
      'incident_id': 'INC_STALE_1',
      'user_id': 'STU_102',
      'latitude': 26.78,
      'longitude': 80.99,
      'location_status': 'stale',
      'location_age_seconds': 185,
      'status': 'ACTIVE',
      'is_duress': true,
      'visual_otp_color': '#38BDF8',
      'visual_otp_code': 'COBALT SHIELD',
      'created_at': '2026-12-20T10:01:00Z',
    });
    expect(stale.hasUsableCoordinates, isTrue);
    expect(stale.locationSummaryText, 'Stale GPS (3m old)');
    expect(stale.isDuress, isTrue);

    final unavailable = ActiveIncident.fromJson({
      'incident_id': 'INC_NONE_1',
      'user_id': 'STU_103',
      'latitude': null,
      'longitude': null,
      'location_status': 'unavailable',
      'status': 'ACTIVE',
      'is_duress': false,
      'visual_otp_color': '#EF4444',
      'visual_otp_code': 'CRIMSON BEACON',
      'created_at': '2026-12-20T10:02:00Z',
    });
    expect(unavailable.hasUsableCoordinates, isFalse);
    expect(unavailable.locationSummaryText, 'GPS unavailable');

    final fetchedAt = DateTime.utc(2026, 12, 20, 10, 0, 0);
    final chunk = AudioSignedChunk.fromJson(
      {
        'chunk_index': 1,
        'storage_path': 'INC_LIVE_1_chunk_1.m4a',
        'signed_url': 'https://signed.example/audio.m4a?token=secret',
        'expires_in': 600,
        'sha256_hash': 'hash',
        'hash_verified': true,
        'recorded_at': '2026-12-20T10:00:15Z',
      },
      fetchedAtUtc: fetchedAt,
    );
    expect(
      chunk.isExpiredOrExpiring(
        nowUtc: fetchedAt.add(const Duration(minutes: 8)),
      ),
      isFalse,
    );
    expect(
      chunk.isExpiredOrExpiring(
        nowUtc: fetchedAt.add(const Duration(minutes: 9)),
      ),
      isTrue,
    );

    final push = GuardPushAlert.tryParse({
      'type': 'ASAP_SOS',
      'incident_id': 'INC_PUSH_1',
      'student_id': 'STU_101',
      'nearest_haven_name': 'Lulu Mall (stale location (3m old))',
      'latitude': '26.784113',
      'longitude': '80.992029',
      'location_status': 'stale',
      'location_age_seconds': '180',
      'is_duress': 'true',
    });
    expect(push, isNotNull);
    expect(push!.notificationTitle, 'DURESS SOS: STU_101');
    expect(
      push.notificationBody,
      'Nearest Safe Haven: Lulu Mall • Stale GPS (3m old)',
    );
    expect(push.notificationBody, isNot(contains('26.784113')));
    expect(push.notificationBody, isNot(contains('80.992029')));
  });

  test('ApiService fetches active incidents, audio signed chunks, and unregisters FCM',
      () async {
    final unauthorizedCalls = <String>[];
    ApiService.tokenProvider = () async => 'guard_jwt_token';
    ApiService.onUnauthorized = (src) => unauthorizedCalls.add(src);
    addTearDown(() {
      ApiService.tokenProvider = null;
      ApiService.onUnauthorized = null;
    });

    final requests = <String>[];
    final mockClient = MockClient((request) async {
      requests.add('${request.method} ${request.url.path}');
      expect(request.headers['Authorization'], 'Bearer guard_jwt_token');

      if (request.method == 'GET' && request.url.path == '/api/v1/sos/active') {
        return http.Response(
          jsonEncode([
            {
              'incident_id': 'INC_G_1',
              'user_id': 'STU_101',
              'location_status': 'live',
              'latitude': 26.7841,
              'longitude': 80.9920,
              'status': 'ACTIVE',
              'is_duress': false,
              'visual_otp_color': '#FFBF00',
              'visual_otp_code': 'AMBER FALCON',
              'created_at': '2026-12-20T10:00:00Z',
              'audio_evidence': [],
            }
          ]),
          200,
        );
      }
      if (request.method == 'GET' &&
          request.url.path == '/api/v1/sos/INC_G_1/audio') {
        return http.Response(
          jsonEncode([
            {
              'chunk_index': 1,
              'storage_path': 'INC_G_1_chunk_1.m4a',
              'signed_url': 'https://signed.example/INC_G_1_chunk_1.m4a',
              'expires_in': 600,
              'sha256_hash': 'deadbeef',
              'hash_verified': true,
              'recorded_at': '2026-12-20T10:00:20Z',
            }
          ]),
          200,
        );
      }
      if (request.method == 'DELETE' &&
          request.url.path == '/api/v1/users/fcm-token') {
        return http.Response(
          jsonEncode({
            'status': 'unregistered',
            'campus_reg_id': 'GRD_01',
            'role': 'guard',
          }),
          200,
        );
      }
      if (request.method == 'GET' &&
          request.url.path == '/api/v1/sos/INC_401/audio') {
        return http.Response(jsonEncode({'detail': 'Expired'}), 401);
      }
      return http.Response('Not found', 404);
    });

    final incidents = await ApiService.fetchActiveIncidents(
      'https://example.com',
      client: mockClient,
    );
    expect(incidents, hasLength(1));
    expect(incidents.single.incidentId, 'INC_G_1');

    final chunks = await ApiService.fetchIncidentAudio(
      'https://example.com',
      incidentId: 'INC_G_1',
      client: mockClient,
    );
    expect(chunks, hasLength(1));
    expect(chunks.single.signedUrl, 'https://signed.example/INC_G_1_chunk_1.m4a');

    await ApiService.unregisterFcmToken(
      rawBaseUrl: 'https://example.com',
      client: mockClient,
    );
    expect(
      requests,
      containsAllInOrder([
        'GET /api/v1/sos/active',
        'GET /api/v1/sos/INC_G_1/audio',
        'DELETE /api/v1/users/fcm-token',
      ]),
    );

    await expectLater(
      () => ApiService.fetchIncidentAudio(
        'https://example.com',
        incidentId: 'INC_401',
        client: mockClient,
      ),
      throwsA(isA<ApiUnauthorizedException>()),
    );
    expect(unauthorizedCalls, ['incident_audio']);
  });

  test('ApiService lifecycle transitions, 409 ConflictException variants, and GuardLifecyclePush parsing',
      () async {
    final mockClient = MockClient((request) async {
      if (request.url.path == '/api/v1/sos/INC_1/acknowledge') {
        return http.Response(
          jsonEncode({
            'incident_id': 'INC_1',
            'status': 'ACTIVE',
            'lifecycle_state': 'acknowledged',
            'actor_id': 'GRD_01',
            'is_original_handler': true,
            'acknowledged_by': 'GRD_01',
            'acknowledged_at': '2026-12-20T12:00:00Z',
          }),
          200,
        );
      }
      if (request.url.path == '/api/v1/sos/INC_1/en-route') {
        return http.Response(
          jsonEncode({
            'incident_id': 'INC_1',
            'status': 'ACTIVE',
            'lifecycle_state': 'responding',
            'actor_id': 'GRD_02',
            'is_original_handler': false,
            'acknowledged_by': 'GRD_01',
            'responding_by': 'GRD_02',
          }),
          200,
        );
      }
      if (request.url.path == '/api/v1/sos/INC_1/resolve') {
        final body = jsonDecode(request.body) as Map<String, dynamic>;
        expect(body['outcome'], 'referred_112');
        expect(body['note'], 'Handed over');
        return http.Response(
          jsonEncode({
            'incident_id': 'INC_1',
            'status': 'RESOLVED',
            'lifecycle_state': 'resolved',
            'actor_id': 'GRD_02',
            'is_original_handler': false,
            'acknowledged_by': 'GRD_01',
            'resolved_by': 'GRD_02',
            'resolved_outcome': 'referred_112',
            'resolved_note': 'Handed over',
          }),
          200,
        );
      }
      if (request.url.path == '/api/v1/sos/INC_TAKEN/acknowledge') {
        return http.Response(
          jsonEncode({
            'detail': 'Already acknowledged by GRD_03',
            'conflict_reason': 'already_acknowledged',
            'lifecycle_state': 'acknowledged',
            'acknowledged_by': 'GRD_03',
          }),
          409,
        );
      }
      if (request.url.path == '/api/v1/sos/INC_CANCELLED/acknowledge') {
        return http.Response(
          jsonEncode({
            'detail': 'Cancelled by student',
            'conflict_reason': 'student_cancelled',
            'lifecycle_state': 'resolved',
            'resolved_outcome': 'student_cancelled',
          }),
          409,
        );
      }
      return http.Response('Not found', 404);
    });

    final ack = await ApiService.acknowledgeIncident(
      'https://example.com',
      incidentId: 'INC_1',
      authToken: 'jwt',
      client: mockClient,
    );
    expect(ack.lifecycleState, 'acknowledged');
    expect(ack.isOriginalHandler, isTrue);

    final enRoute = await ApiService.markIncidentEnRoute(
      'https://example.com',
      incidentId: 'INC_1',
      authToken: 'jwt',
      client: mockClient,
    );
    expect(enRoute.lifecycleState, 'responding');
    expect(enRoute.actorId, 'GRD_02');
    expect(enRoute.isOriginalHandler, isFalse);

    final resolved = await ApiService.resolveIncident(
      'https://example.com',
      incidentId: 'INC_1',
      outcome: IncidentResolveOutcome.referred112,
      note: 'Handed over',
      authToken: 'jwt',
      client: mockClient,
    );
    expect(resolved.lifecycleState, 'resolved');
    expect(resolved.resolvedOutcome, 'referred_112');

    await expectLater(
      () => ApiService.acknowledgeIncident(
        'https://example.com',
        incidentId: 'INC_TAKEN',
        authToken: 'jwt',
        client: mockClient,
      ),
      throwsA(
        predicate<ConflictException>(
          (e) =>
              e.isTakenByOtherGuard &&
              e.acknowledgedBy == 'GRD_03' &&
              e.toGuardFriendlyMessage() == 'Taken by GRD_03',
        ),
      ),
    );

    await expectLater(
      () => ApiService.acknowledgeIncident(
        'https://example.com',
        incidentId: 'INC_CANCELLED',
        authToken: 'jwt',
        client: mockClient,
      ),
      throwsA(
        predicate<ConflictException>(
          (e) =>
              e.isStudentCancelled &&
              e.toGuardFriendlyMessage() == 'Cancelled by student',
        ),
      ),
    );

    final upd = GuardLifecyclePush.tryParse({
      'type': 'ASAP_INCIDENT_UPDATE',
      'incident_id': 'INC_1',
      'student_id': 'STU_101',
      'lifecycle_state': 'acknowledged',
      'acknowledged_by': 'GRD_01',
      'actor_id': 'GRD_01',
    });
    expect(upd, isNotNull);
    expect(upd!.isStudentCancelled, isFalse);
    expect(upd.acknowledgedBy, 'GRD_01');

    final cancelled = GuardLifecyclePush.tryParse({
      'type': 'ASAP_SOS_CANCELLED',
      'incident_id': 'INC_1',
      'student_id': 'STU_101',
      'lifecycle_state': 'resolved',
      'resolved_outcome': 'student_cancelled',
    });
    expect(cancelled, isNotNull);
    expect(cancelled!.isStudentCancelled, isTrue);
  });

  test('triggerSos sends client_sos_id, and cancelSos/cancelSosByClient support offline_proof and X-ASAP-Offline-Bundle',
      () async {
    final seenBodies = <String, Map<String, dynamic>>{};
    final mockClient = MockClient((request) async {
      seenBodies[request.url.path] =
          jsonDecode(request.body) as Map<String, dynamic>;
      if (request.url.path == '/api/v1/sos/trigger') {
        return http.Response(
          jsonEncode({
            'incident_id': 'INC_CID_1',
            'status': 'ACTIVE',
            'visual_otp_color': '#FFBF00',
            'visual_otp_code': 'AMBER FALCON',
          }),
          201,
        );
      }
      if (request.url.path == '/api/v1/sos/cancel-by-client') {
        return http.Response(
          jsonEncode({
            'action': 'STOP_ALL',
            'status': 'RESOLVED',
            'incident_id': 'INC_CID_1',
          }),
          200,
          headers: {'x-asap-offline-bundle': '{"v":1,"stub":true}'},
        );
      }
      if (request.url.path == '/api/v1/sos/INC_CID_1/cancel') {
        return http.Response(
          jsonEncode({
            'action': 'FAKE_CANCEL_CONTINUE_SILENTLY',
            'status': 'ACTIVE',
          }),
          200,
        );
      }
      return http.Response('Not found', 404);
    });

    final trig = await ApiService.triggerSos(
      rawBaseUrl: 'https://example.com',
      clientSosId: 'OFFLINE_STABLE_99',
      latitude: 10.0,
      longitude: 10.0,
      authToken: 'stu_tok',
      client: mockClient,
    );
    expect(trig.incidentId, 'INC_CID_1');
    expect(seenBodies['/api/v1/sos/trigger']?['client_sos_id'], 'OFFLINE_STABLE_99');

    const proof = OfflineCancelProof(
      targetId: 'OFFLINE_STABLE_99',
      action: 'STOP_ALL',
      nonce: '0123456789abcdef',
      issuedAt: '2026-12-21T05:00:00Z',
      signature: 'deadbeef0123456789abcdef01234567',
    );
    final cancelClientRes = await ApiService.cancelSosByClient(
      baseUrl: 'https://example.com',
      clientSosId: 'OFFLINE_STABLE_99',
      offlineProof: proof,
      authToken: 'stu_tok',
      client: mockClient,
    );
    expect(cancelClientRes.isStopAll, isTrue);
    expect(cancelClientRes.incidentId, 'INC_CID_1');
    expect(cancelClientRes.enrolledOfflinePinBundle, '{"v":1,"stub":true}');
    expect(
      seenBodies['/api/v1/sos/cancel-by-client']?.containsKey('pin'),
      isFalse,
    );
    expect(
      seenBodies['/api/v1/sos/cancel-by-client']?['offline_proof']['target_id'],
      'OFFLINE_STABLE_99',
    );

    final cancelIncRes = await ApiService.cancelSos(
      baseUrl: 'https://example.com',
      incidentId: 'INC_CID_1',
      offlineProof: proof,
      authToken: 'stu_tok',
      client: mockClient,
    );
    expect(cancelIncRes.isDuressStealth, isTrue);
    expect(
      seenBodies['/api/v1/sos/INC_CID_1/cancel']?.containsKey('pin'),
      isFalse,
    );
  });

  test('Guarded resolve models, push parsing, and API methods work cleanly',
      () async {
    final uploadClosed = AudioUploadResult.fromJson({
      'status': 'saved',
      'incident_id': 'INC_1',
      'chunk_index': 2,
      'storage_path': 'INC_1_chunk_2.m4a',
      'hash_verified': true,
      'incident_closed': true,
    });
    expect(uploadClosed.incidentClosed, isTrue);

    final inc = ActiveIncident.fromJson({
      'incident_id': 'INC_1',
      'user_id': 'STU_1',
      'status': 'ACTIVE',
      'lifecycle_state': 'responding',
      'resolve_request_status': 'pending',
      'resolve_requested_by': 'GRD_01',
      'resolve_requested_outcome': 'handled',
      'needs_admin_review': false,
      'is_duress': false,
      'visual_otp_color': '#FFBF00',
      'visual_otp_code': 'AMBER FALCON',
      'created_at': '2026-12-21T10:00:00Z',
    });
    expect(inc.isResolvePending, isTrue);
    expect(inc.canRequestResolve, isFalse);

    final reviewPush = GuardLifecyclePush.tryParse({
      'type': 'ASAP_NEEDS_ADMIN_REVIEW',
      'incident_id': 'INC_1',
      'student_id': 'STU_1',
      'reason': 'timeout',
      'excluded_guard_id': 'GRD_01',
      'needs_admin_review': 'true',
    });
    expect(reviewPush, isNotNull);
    expect(reviewPush!.isNeedsAdminReviewAlert, isTrue);
    expect(reviewPush.shouldAlertGuard('GRD_01'), isFalse);
    expect(reviewPush.shouldAlertGuard('GRD_02'), isTrue);

    final duressPush = GuardLifecyclePush.tryParse({
      'type': 'ASAP_DURESS_ALERT',
      'incident_id': 'INC_1',
      'student_id': 'STU_1',
      'is_duress': 'true',
      'excluded_guard_id': 'GRD_01',
    });
    expect(duressPush, isNotNull);
    expect(duressPush!.isDuressAlert, isTrue);
    expect(duressPush.shouldAlertGuard('GRD_01'), isFalse);
    expect(duressPush.shouldAlertGuard('GRD_02'), isTrue);

    final mockClient = MockClient((request) async {
      if (request.url.path == '/api/v1/sos/INC_1/resolve-request') {
        return http.Response(
          jsonEncode({
            'incident_id': 'INC_1',
            'status': 'ACTIVE',
            'lifecycle_state': 'responding',
            'actor_id': 'GRD_01',
            'is_original_handler': true,
            'resolve_request_status': 'pending',
            'resolve_requested_by': 'GRD_01',
            'resolve_requested_outcome': 'handled',
          }),
          200,
        );
      }
      if (request.url.path == '/api/v1/sos/my-active') {
        expect(request.url.queryParameters['incident_id'], 'INC_1');
        return http.Response(
          jsonEncode({
            'has_active_incident': true,
            'explicitly_closed': false,
            'incident_id': 'INC_1',
            'status': 'ACTIVE',
            'visual_otp_color': '#FFBF00',
            'visual_otp_code': 'AMBER FALCON',
            'resolve_request': {
              'status': 'pending',
              'requested_at': '2026-12-21T10:01:00Z',
              'remaining_seconds': 95,
            },
          }),
          200,
        );
      }
      if (request.url.path == '/api/v1/sos/INC_1/resolve-request/respond') {
        final body = jsonDecode(request.body) as Map<String, dynamic>;
        if (body['decision'] == 'reject') {
          return http.Response(
            jsonEncode({
              'decision': 'reject',
              'action': 'REJECTED',
              'status': 'ACTIVE',
              'incident_id': 'INC_1',
            }),
            200,
          );
        }
        return http.Response(
          jsonEncode({
            'decision': 'confirm',
            'action': 'FAKE_CANCEL_CONTINUE_SILENTLY',
            'status': 'ACTIVE',
            'incident_id': 'INC_1',
          }),
          200,
          headers: {'x-asap-offline-bundle': '{"v":1}'},
        );
      }
      return http.Response('Not found', 404);
    });

    final reqRes = await ApiService.requestResolveIncident(
      'https://example.com',
      incidentId: 'INC_1',
      outcome: IncidentResolveOutcome.handled,
      note: 'Checking safety',
      authToken: 'grd_tok',
      client: mockClient,
    );
    expect(reqRes.status, 'ACTIVE');
    expect(reqRes.resolveRequestStatus, 'pending');

    final myActive = await ApiService.fetchMyActiveSos(
      'https://example.com',
      currentIncidentId: 'INC_1',
      authToken: 'stu_tok',
      client: mockClient,
    );
    expect(myActive.hasActiveIncident, isTrue);
    expect(myActive.resolveRequest?.isPending, isTrue);
    expect(myActive.resolveRequest?.remainingSeconds, 95);

    final rejRes = await ApiService.respondToResolveRequest(
      baseUrl: 'https://example.com',
      incidentId: 'INC_1',
      decision: 'reject',
      authToken: 'stu_tok',
      client: mockClient,
    );
    expect(rejRes.isRejected, isTrue);

    final duressRes = await ApiService.respondToResolveRequest(
      baseUrl: 'https://example.com',
      incidentId: 'INC_1',
      decision: 'confirm',
      pin: '7395',
      authToken: 'stu_tok',
      client: mockClient,
    );
    expect(duressRes.isDuressStealth, isTrue);
    expect(duressRes.enrolledOfflinePinBundle, '{"v":1}');
  });

  test('student FCM register and unregister endpoints use /api/v1/student/fcm-token', () async {
    final requests = <String>[];
    final mockClient = MockClient((request) async {
      requests.add('${request.method} ${request.url.path}?${request.url.query}');
      if (request.method == 'POST' && request.url.path == '/api/v1/student/fcm-token') {
        final body = jsonDecode(request.body) as Map<String, dynamic>;
        expect(body['campus_reg_id'], 'STU_101');
        expect(body['fcm_token'], 'fid-student-abc');
        expect(body['role'], 'student');
        expect(request.headers['Authorization'], 'Bearer stu_tok');
        return http.Response(
          jsonEncode({
            'status': 'registered',
            'campus_reg_id': 'STU_101',
            'role': 'student',
          }),
          200,
        );
      }
      if (request.method == 'DELETE' && request.url.path == '/api/v1/student/fcm-token') {
        expect(request.url.queryParameters['campus_reg_id'], 'STU_101');
        expect(request.headers['Authorization'], 'Bearer stu_tok');
        return http.Response(
          jsonEncode({
            'status': 'unregistered',
            'campus_reg_id': 'STU_101',
            'role': 'student',
          }),
          200,
        );
      }
      return http.Response('Not found', 404);
    });

    await ApiService.registerStudentFcmToken(
      baseUrl: 'https://example.com/',
      campusRegId: 'STU_101',
      fcmToken: 'fid-student-abc',
      authToken: 'stu_tok',
      client: mockClient,
    );

    await ApiService.unregisterStudentFcmToken(
      rawBaseUrl: 'https://example.com/',
      campusRegId: 'STU_101',
      authToken: 'stu_tok',
      client: mockClient,
    );

    expect(requests, [
      'POST /api/v1/student/fcm-token?',
      'DELETE /api/v1/student/fcm-token?campus_reg_id=STU_101',
    ]);
  });

  test('studentStatusMessageForLifecycle maps server-confirmed states and hides OFFLINE_ IDs', () {
    expect(
      studentStatusMessageForLifecycle('triggered', incidentId: 'INC_1'),
      'Alert sent',
    );
    expect(
      studentStatusMessageForLifecycle('acknowledged', incidentId: 'INC_1'),
      'Guard has seen your alert',
    );
    expect(
      studentStatusMessageForLifecycle('responding', incidentId: 'INC_1'),
      'Guard is on the way',
    );
    expect(
      studentStatusMessageForLifecycle('resolved', incidentId: 'INC_1'),
      'Resolved',
    );
    expect(
      studentStatusMessageForLifecycle('triggered', incidentId: 'OFFLINE_123'),
      isNull,
    );
    expect(
      studentStatusMessageForLifecycle('triggered', incidentId: null),
      isNull,
    );
    expect(
      studentStatusMessageForLifecycle(null, incidentId: 'INC_1'),
      isNull,
    );
  });

  test('StudentMyActiveSos parses lifecycle_state timestamps and ActiveIncident allows resolve under unacknowledged_timeout', () {
    final active = StudentMyActiveSos.fromJson({
      'has_active_incident': true,
      'incident_id': 'INC_88',
      'status': 'ACTIVE',
      'lifecycle_state': 'responding',
      'acknowledged_at': '2026-12-21T10:01:00Z',
      'responding_at': '2026-12-21T10:02:00Z',
    });
    expect(active.lifecycleState, 'responding');
    expect(active.acknowledgedAt, '2026-12-21T10:01:00Z');
    expect(active.respondingAt, '2026-12-21T10:02:00Z');

    Map<String, dynamic> baseIncident(String? reason) => {
          'incident_id': 'INC_88',
          'user_id': 'STU_101',
          'user_name': 'Student 101',
          'latitude': 26.78,
          'longitude': 80.99,
          'status': 'ACTIVE',
          'lifecycle_state': 'acknowledged',
          'needs_admin_review': reason != null,
          'needs_admin_review_reason': reason,
          'resolve_request_status': 'none',
          'created_at': '2026-12-21T10:00:00Z',
        };

    final unacked = ActiveIncident.fromJson(
      baseIncident('unacknowledged_timeout'),
    );
    expect(unacked.isBlockingAdminReview, isFalse);
    expect(unacked.canRequestResolve, isTrue);

    final rejected = ActiveIncident.fromJson(
      baseIncident('rejected_by_student'),
    );
    expect(rejected.isBlockingAdminReview, isTrue);
    expect(rejected.canRequestResolve, isFalse);

    final timedOut = ActiveIncident.fromJson(baseIncident('timeout'));
    expect(timedOut.isBlockingAdminReview, isTrue);
    expect(timedOut.canRequestResolve, isFalse);
  });

  test('GuardLifecyclePush parses multi-guard excluded_guard_ids for late_offline_duress', () {
    final push = GuardLifecyclePush.tryParse({
      'type': 'ASAP_DURESS_ALERT',
      'incident_id': 'INC_LATE_1',
      'student_id': 'STU_101',
      'lifecycle_state': 'responding',
      'is_duress': 'true',
      'needs_admin_review': 'true',
      'needs_admin_review_reason': 'late_offline_duress',
      'excluded_guard_id': 'GRD_01',
      'excluded_guard_ids': 'GRD_01,GRD_02,GRD_03',
    });
    expect(push, isNotNull);
    expect(push!.isDuressAlert, isTrue);
    expect(push.needsAdminReviewReason, 'late_offline_duress');
    expect(push.excludedGuardIds, ['GRD_01', 'GRD_02', 'GRD_03']);
    expect(push.shouldAlertGuard('GRD_01'), isFalse);
    expect(push.shouldAlertGuard('GRD_02'), isFalse);
    expect(push.shouldAlertGuard('GRD_03'), isFalse);
    expect(push.shouldAlertGuard('GRD_04'), isTrue);
  });
}
