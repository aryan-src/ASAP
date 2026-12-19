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
    expect(missingPhoneHaven.contactPhone, '+919999000112');

    expect(
      LocalGeoMath.resolveSmsRecipient(haven: haven),
      '+000000000001',
    );
    expect(
      LocalGeoMath.resolveSmsRecipient(haven: null),
      '+919999000112',
    );

    final smsUri = LocalGeoMath.buildOfflineSmsUri(
      recipientPhone: '+919999000112',
      smsBody: 'ASAP_SOS|STU_101|10.000000,10.000000|MoveTo:TEST_SANC_01 Help Now',
    );
    expect(smsUri.scheme, 'sms');
    expect(smsUri.path, '+919999000112');
    expect(smsUri.toString(), startsWith('sms:+919999000112?body='));
    expect(smsUri.query.contains('Help%20Now'), isTrue);
    expect(smsUri.query.contains('Help+Now'), isFalse);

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

  test('ApiService normalizes URLs and handles health & trigger responses',
      () async {
    expect(
      ApiService.normalizeBaseUrl('  https://example.com/// '),
      'https://example.com',
    );

    final mockClient = MockClient((http.Request request) async {
      if (request.url.path == '/health') {
        return http.Response(
          jsonEncode({'status': 'ASAP backend alive'}),
          200,
        );
      }
      if (request.url.path == '/api/v1/sos/trigger') {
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
      return http.Response('Not found', 404);
    });

    final health = await ApiService.checkHealth(
      'https://example.com/',
      client: mockClient,
    );
    expect(health, 'ASAP backend alive');

    final sos = await ApiService.triggerSos(
      rawBaseUrl: 'https://example.com',
      userId: 'STU_101',
      latitude: 10.0,
      longitude: 10.0,
      client: mockClient,
    );
    expect(sos.incidentId, 'INC_CORE_1');
    expect(sos.status, 'ACTIVE');
  });
}
