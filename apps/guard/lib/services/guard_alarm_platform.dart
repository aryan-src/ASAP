import 'dart:async';

import 'package:asap_core/asap_core.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Immutable non-coordinate snapshot of the currently active/silenced/timed-out
/// native locked-screen alarm. Never holds JWTs or raw lat/lon coordinates.
class GuardAlarmState {
  final String incidentId;
  final String studentId;
  final String nearestHavenName;
  final String locationStatus;
  final int? locationAgeSeconds;
  final String locationSummary;
  final String visualOtpCode;
  final String visualOtpColor;
  final bool isDuress;
  final bool silenced;
  final bool timedOut;
  final String ringPhase;
  final int startedAtMs;

  const GuardAlarmState({
    required this.incidentId,
    required this.studentId,
    required this.nearestHavenName,
    required this.locationStatus,
    this.locationAgeSeconds,
    required this.locationSummary,
    required this.visualOtpCode,
    required this.visualOtpColor,
    required this.isDuress,
    this.silenced = false,
    this.timedOut = false,
    this.ringPhase = 'initial_ring',
    this.startedAtMs = 0,
  });

  String get honestLocationText => formatLocationStatusSummary(
        locationStatus: locationStatus,
        locationAgeSeconds: locationAgeSeconds,
      );

  GuardAlarmState copyWith({
    bool? silenced,
    bool? timedOut,
    String? ringPhase,
  }) {
    return GuardAlarmState(
      incidentId: incidentId,
      studentId: studentId,
      nearestHavenName: nearestHavenName,
      locationStatus: locationStatus,
      locationAgeSeconds: locationAgeSeconds,
      locationSummary: locationSummary,
      visualOtpCode: visualOtpCode,
      visualOtpColor: visualOtpColor,
      isDuress: isDuress,
      silenced: silenced ?? this.silenced,
      timedOut: timedOut ?? this.timedOut,
      ringPhase: ringPhase ?? this.ringPhase,
      startedAtMs: startedAtMs,
    );
  }

  Map<String, String> toNativeMap() => {
        'incident_id': incidentId,
        'student_id': studentId,
        'nearest_haven_name': nearestHavenName,
        'location_status': locationStatus,
        'location_age_seconds':
            locationAgeSeconds == null ? '' : locationAgeSeconds.toString(),
        'location_summary': honestLocationText,
        'visual_otp_code': visualOtpCode,
        'visual_otp_color': visualOtpColor,
        'is_duress': isDuress ? 'true' : 'false',
      };

  static GuardAlarmState? fromNativeMap(Map<dynamic, dynamic>? raw) {
    if (raw == null) return null;
    final incidentId = raw['incident_id']?.toString().trim() ?? '';
    if (incidentId.isEmpty) return null;

    final rawStatus = raw['location_status']?.toString().trim() ?? '';
    final normalizedStatus =
        (rawStatus == 'live' || rawStatus == 'stale' || rawStatus == 'unavailable')
            ? rawStatus
            : SosLocationFix.sourceUnavailable;

    final rawAge = raw['location_age_seconds']?.toString().trim() ?? '';
    final parsedAge = rawAge.isNotEmpty ? int.tryParse(rawAge) : null;

    final rawHaven = raw['nearest_haven_name']?.toString().trim() ?? '';
    final cleanHaven = rawHaven
        .replaceAll(
          RegExp(
            r'\s*\((?:location unavailable|stale location (?:\([^)]*\)|[^)])*)\)\s*$',
          ),
          '',
        )
        .trim();

    return GuardAlarmState(
      incidentId: incidentId,
      studentId: raw['student_id']?.toString().trim() ?? 'Student',
      nearestHavenName:
          cleanHaven.isEmpty ? 'Campus Security Dispatch' : cleanHaven,
      locationStatus: normalizedStatus,
      locationAgeSeconds: parsedAge,
      locationSummary: raw['location_summary']?.toString().trim() ??
          formatLocationStatusSummary(
            locationStatus: normalizedStatus,
            locationAgeSeconds: parsedAge,
          ),
      visualOtpCode: raw['visual_otp_code']?.toString().trim() ?? '',
      visualOtpColor: raw['visual_otp_color']?.toString().trim() ?? '#FFBF00',
      isDuress: raw['is_duress']?.toString().toLowerCase() == 'true',
      silenced: raw['silenced']?.toString().toLowerCase() == 'true',
      timedOut: raw['timed_out']?.toString().toLowerCase() == 'true',
      ringPhase: raw['ring_phase']?.toString().trim() ?? 'initial_ring',
      startedAtMs:
          int.tryParse(raw['started_at_ms']?.toString().trim() ?? '') ?? 0,
    );
  }

  factory GuardAlarmState.fromPushAlert(GuardPushAlert alert) {
    return GuardAlarmState(
      incidentId: alert.incidentId,
      studentId: alert.studentId,
      nearestHavenName: alert.nearestHavenName.isEmpty
          ? 'Campus Security Dispatch'
          : alert.nearestHavenName,
      locationStatus: alert.locationStatus,
      locationAgeSeconds: alert.locationAgeSeconds,
      locationSummary: alert.locationStatusText,
      visualOtpCode: alert.visualOtpCode,
      visualOtpColor: alert.visualOtpColor,
      isDuress: alert.isDuress,
    );
  }

  factory GuardAlarmState.fromActiveIncident(ActiveIncident inc) {
    return GuardAlarmState(
      incidentId: inc.incidentId,
      studentId: inc.userId,
      nearestHavenName: inc.nearestHaven?.name ?? 'Campus Security Dispatch',
      locationStatus: inc.locationStatus,
      locationAgeSeconds: inc.locationAgeSeconds,
      locationSummary: inc.locationSummaryText,
      visualOtpCode: inc.visualOtpCode,
      visualOtpColor: inc.visualOtpColor,
      isDuress: inc.isDuress,
    );
  }
}

/// 5-point readiness diagnostic state for ASAP Guard locked-screen alarms.
class GuardSetupCheckStatus {
  final bool notificationsGranted;
  final bool fullScreenIntentGranted;
  final bool batteryOptimizationIgnored;
  final int alarmVolumePercent;
  final bool dndPolicyAccessGranted;
  final String interruptionFilter;

  const GuardSetupCheckStatus({
    required this.notificationsGranted,
    required this.fullScreenIntentGranted,
    required this.batteryOptimizationIgnored,
    required this.alarmVolumePercent,
    required this.dndPolicyAccessGranted,
    required this.interruptionFilter,
  });

  factory GuardSetupCheckStatus.fromMap(Map<dynamic, dynamic> map) {
    return GuardSetupCheckStatus(
      notificationsGranted: (map['notificationsGranted'] as bool?) ?? false,
      fullScreenIntentGranted: (map['fullScreenIntentGranted'] as bool?) ?? false,
      batteryOptimizationIgnored:
          (map['batteryOptimizationIgnored'] as bool?) ?? false,
      alarmVolumePercent: (map['alarmVolumePercent'] as num?)?.toInt() ?? 0,
      dndPolicyAccessGranted:
          (map['dndPolicyAccessGranted'] as bool?) ?? false,
      interruptionFilter:
          (map['interruptionFilter'] as String?) ?? 'unknown',
    );
  }

  bool get alarmVolumeReady =>
      alarmVolumePercent >= 20 && interruptionFilter != 'none';

  bool get isAllReady =>
      notificationsGranted &&
      fullScreenIntentGranted &&
      batteryOptimizationIgnored &&
      alarmVolumeReady &&
      dndPolicyAccessGranted;

  int get missingCount {
    var count = 0;
    if (!notificationsGranted) count++;
    if (!fullScreenIntentGranted) count++;
    if (!batteryOptimizationIgnored) count++;
    if (!alarmVolumeReady) count++;
    if (!dndPolicyAccessGranted) count++;
    return count;
  }
}

typedef AlarmStopEvent = ({String incidentId, String reason});
typedef CancelledNoticeEvent = ({String incidentId, String studentId});

abstract class GuardAlarmPlatform {
  Stream<GuardAlarmState> get onAlarmStateChanged;
  Stream<AlarmStopEvent> get onAlarmStopped;
  Stream<CancelledNoticeEvent> get onCancelledNotice;

  Future<void> setGuardLoggedIn(bool loggedIn);
  Future<GuardAlarmState?> getActiveAlarmState();
  Future<CancelledNoticeEvent?> popPendingCancelledNotice();
  Future<void> triggerAlarmNow(GuardAlarmState state);
  Future<void> silenceAlarm();
  Future<void> stopAlarm({String? incidentId, String reason = 'stopped'});
  Future<GuardSetupCheckStatus> getSetupCheckStatus();
  Future<bool> requestNotificationPermission();
  Future<void> openFullScreenIntentSettings();
  Future<void> openBatteryOptimizationSettings();
  Future<void> openAlarmVolumeSettings();
  Future<void> openDndPolicySettings();
  Future<void> dispose();
}

class MethodChannelGuardAlarmPlatform implements GuardAlarmPlatform {
  static const MethodChannel _channel = MethodChannel('com.asap.guard/alarm');

  final StreamController<GuardAlarmState> _alarmCtrl =
      StreamController<GuardAlarmState>.broadcast();
  final StreamController<AlarmStopEvent> _stopCtrl =
      StreamController<AlarmStopEvent>.broadcast();
  final StreamController<CancelledNoticeEvent> _cancelCtrl =
      StreamController<CancelledNoticeEvent>.broadcast();

  MethodChannelGuardAlarmPlatform() {
    _channel.setMethodCallHandler(_handleNativeCall);
  }

  Future<dynamic> _handleNativeCall(MethodCall call) async {
    switch (call.method) {
      case 'onAlarmStateChanged':
        final raw = call.arguments as Map<dynamic, dynamic>?;
        final parsed = GuardAlarmState.fromNativeMap(raw);
        if (parsed != null && !_alarmCtrl.isClosed) {
          _alarmCtrl.add(parsed);
        }
        return null;
      case 'onAlarmStopped':
        final raw = call.arguments as Map<dynamic, dynamic>?;
        final incidentId = raw?['incident_id']?.toString() ?? '';
        final reason = raw?['reason']?.toString() ?? 'stopped';
        if (!_stopCtrl.isClosed) {
          _stopCtrl.add((incidentId: incidentId, reason: reason));
        }
        return null;
      case 'onCancelledNotice':
        final raw = call.arguments as Map<dynamic, dynamic>?;
        final incidentId = raw?['incident_id']?.toString() ?? '';
        final studentId = raw?['student_id']?.toString() ?? 'Student';
        if (incidentId.isNotEmpty && !_cancelCtrl.isClosed) {
          _cancelCtrl.add((incidentId: incidentId, studentId: studentId));
        }
        return null;
      default:
        return null;
    }
  }

  @override
  Stream<GuardAlarmState> get onAlarmStateChanged => _alarmCtrl.stream;

  @override
  Stream<AlarmStopEvent> get onAlarmStopped => _stopCtrl.stream;

  @override
  Stream<CancelledNoticeEvent> get onCancelledNotice => _cancelCtrl.stream;

  @override
  Future<void> setGuardLoggedIn(bool loggedIn) async {
    try {
      await _channel.invokeMethod<void>(
        'setGuardLoggedIn',
        {'loggedIn': loggedIn},
      );
    } catch (e) {
      debugPrint('[ASAP Guard Alarm] setGuardLoggedIn skipped (${e.runtimeType}).');
    }
  }

  @override
  Future<GuardAlarmState?> getActiveAlarmState() async {
    try {
      final raw =
          await _channel.invokeMethod<Map<dynamic, dynamic>>('getActiveAlarmState');
      return GuardAlarmState.fromNativeMap(raw);
    } catch (_) {
      return null;
    }
  }

  @override
  Future<CancelledNoticeEvent?> popPendingCancelledNotice() async {
    try {
      final raw = await _channel
          .invokeMethod<Map<dynamic, dynamic>>('popPendingCancelledNotice');
      if (raw == null) return null;
      final incidentId = raw['incident_id']?.toString().trim() ?? '';
      final studentId = raw['student_id']?.toString().trim() ?? 'Student';
      if (incidentId.isEmpty) return null;
      return (incidentId: incidentId, studentId: studentId);
    } catch (_) {
      return null;
    }
  }

  @override
  Future<void> triggerAlarmNow(GuardAlarmState state) async {
    try {
      await _channel.invokeMethod<void>('triggerAlarmNow', state.toNativeMap());
    } catch (e) {
      debugPrint('[ASAP Guard Alarm] triggerAlarmNow failed (${e.runtimeType}).');
    }
  }

  @override
  Future<void> silenceAlarm() async {
    try {
      await _channel.invokeMethod<void>('silenceAlarm');
    } catch (_) {}
  }

  @override
  Future<void> stopAlarm({String? incidentId, String reason = 'stopped'}) async {
    try {
      await _channel.invokeMethod<void>('stopAlarm', {
        'incidentId': ?incidentId,
        'reason': reason,
      });
    } catch (_) {}
  }

  @override
  Future<GuardSetupCheckStatus> getSetupCheckStatus() async {
    try {
      final raw =
          await _channel.invokeMethod<Map<dynamic, dynamic>>('getSetupCheckStatus');
      if (raw != null) {
        return GuardSetupCheckStatus.fromMap(raw);
      }
    } catch (_) {}
    return const GuardSetupCheckStatus(
      notificationsGranted: false,
      fullScreenIntentGranted: false,
      batteryOptimizationIgnored: false,
      alarmVolumePercent: 0,
      dndPolicyAccessGranted: false,
      interruptionFilter: 'unknown',
    );
  }

  @override
  Future<bool> requestNotificationPermission() async {
    try {
      return await _channel
              .invokeMethod<bool>('requestNotificationPermission') ??
          false;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<void> openFullScreenIntentSettings() async {
    try {
      await _channel.invokeMethod<void>('openFullScreenIntentSettings');
    } catch (_) {}
  }

  @override
  Future<void> openBatteryOptimizationSettings() async {
    try {
      await _channel.invokeMethod<void>('openBatteryOptimizationSettings');
    } catch (_) {}
  }

  @override
  Future<void> openAlarmVolumeSettings() async {
    try {
      await _channel.invokeMethod<void>('openAlarmVolumeSettings');
    } catch (_) {}
  }

  @override
  Future<void> openDndPolicySettings() async {
    try {
      await _channel.invokeMethod<void>('openDndPolicySettings');
    } catch (_) {}
  }

  @override
  Future<void> dispose() async {
    _channel.setMethodCallHandler(null);
    await _alarmCtrl.close();
    await _stopCtrl.close();
    await _cancelCtrl.close();
  }
}
