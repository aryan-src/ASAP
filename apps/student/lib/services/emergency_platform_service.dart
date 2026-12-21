import 'package:flutter/services.dart';

class IncomingGuardAlert {
  final String incidentId;
  final String studentId;
  final String havenName;
  final String distanceM;
  final String visualOtpColor;
  final String visualOtpCode;

  const IncomingGuardAlert({
    required this.incidentId,
    required this.studentId,
    required this.havenName,
    required this.distanceM,
    required this.visualOtpColor,
    required this.visualOtpCode,
  });

  factory IncomingGuardAlert.fromMap(Map<dynamic, dynamic> map) {
    return IncomingGuardAlert(
      incidentId: map['incident_id']?.toString() ?? 'INC_TEST',
      studentId: map['student_id']?.toString() ?? 'STU_101',
      havenName: map['haven_name']?.toString() ?? '24/7 Library Desk',
      distanceM: map['distance_m']?.toString() ?? '116.4',
      visualOtpColor: map['visual_otp_color']?.toString() ?? '#FFBF00',
      visualOtpCode: map['visual_otp_code']?.toString() ?? 'AMBER FALCON',
    );
  }

  Map<String, String> toMap() => {
        'incident_id': incidentId,
        'student_id': studentId,
        'haven_name': havenName,
        'distance_m': distanceM,
        'visual_otp_color': visualOtpColor,
        'visual_otp_code': visualOtpCode,
      };
}

/// Bridges Flutter to native Android Foreground Service, WakeLock, dynamic
/// lock-screen policy, and push notification state.
class EmergencyPlatformService {
  static const MethodChannel _channel =
      MethodChannel('com.asap.mobile_app/emergency');

  static void Function(IncomingGuardAlert alert)? _onEmergencyAlert;
  static void Function(Map<String, String> payload)? _onResolveRequest;
  static void Function(Map<String, String> payload)? _onStatusUpdated;
  static void Function(String incidentId, bool isDuress)? _onSosClosed;
  static bool _handlerAttached = false;

  static void _ensureHandlerAttached() {
    if (_handlerAttached) return;
    _handlerAttached = true;
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'onEmergencyAlert' && call.arguments is Map) {
        _onEmergencyAlert?.call(
          IncomingGuardAlert.fromMap(call.arguments as Map),
        );
      } else if (call.method == 'onResolveRequest' && call.arguments is Map) {
        final raw = call.arguments as Map;
        final mapped = raw.map(
          (k, v) => MapEntry(k.toString(), v?.toString() ?? ''),
        );
        _onResolveRequest?.call(mapped);
      } else if (call.method == 'onStudentStatus' && call.arguments is Map) {
        final raw = call.arguments as Map;
        final mapped = raw.map(
          (k, v) => MapEntry(k.toString(), v?.toString() ?? ''),
        );
        _onStatusUpdated?.call(mapped);
      } else if (call.method == 'onSosClosed' && call.arguments is Map) {
        final raw = call.arguments as Map;
        final id = raw['incident_id']?.toString() ?? '';
        final rawDuress = raw['is_duress'];
        final isDuress = rawDuress == true ||
            rawDuress?.toString().trim().toLowerCase() == 'true';
        _onSosClosed?.call(id, isDuress);
      }
    });
  }

  static void listenForIncomingAlerts(
    void Function(IncomingGuardAlert alert) onAlert,
  ) {
    _onEmergencyAlert = onAlert;
    _ensureHandlerAttached();
  }

  static void listenForStudentPushEvents({
    void Function(Map<String, String> payload)? onResolveRequest,
    void Function(Map<String, String> payload)? onStatusUpdated,
    void Function(String incidentId, bool isDuress)? onSosClosed,
  }) {
    _onResolveRequest = onResolveRequest;
    _onStatusUpdated = onStatusUpdated;
    _onSosClosed = onSosClosed;
    _ensureHandlerAttached();
  }

  static Future<void> syncStudentPushState({
    required bool loggedIn,
    required bool activeSos,
    required bool stealthDuress,
    required bool covertActive,
    required bool pendingResolveConfirm,
    String? activeIncidentId,
    String? covertIncidentId,
    List<String> covertIncidentIds = const [],
    List<String> unsyncedDuressIds = const [],
    bool wakeScreen = false,
  }) async {
    try {
      await _channel.invokeMethod<void>('syncStudentPushState', {
        'logged_in': loggedIn,
        'active_sos': activeSos,
        'stealth_duress': stealthDuress,
        'covert_active': covertActive,
        'pending_resolve_confirm': pendingResolveConfirm,
        'active_incident_id': activeIncidentId,
        'covert_incident_id': covertIncidentId,
        'covert_incident_ids': covertIncidentIds,
        'unsynced_duress_ids': unsyncedDuressIds,
        'wake_screen': wakeScreen,
      });
    } on MissingPluginException {
      // Ignore in widget tests
    }
  }

  static Future<void> setLockScreenEnabled(
    bool enabled, {
    bool wakeScreen = false,
  }) async {
    try {
      await _channel.invokeMethod<void>('setLockScreenEnabled', {
        'enabled': enabled,
        'wake_screen': wakeScreen,
      });
    } on MissingPluginException {
      // Ignore in widget tests
    }
  }

  static Future<Map<String, String>?> consumePendingResolveRequest() async {
    try {
      final result = await _channel.invokeMethod<Map<dynamic, dynamic>>(
        'consumePendingResolveRequest',
      );
      if (result != null) {
        return result.map(
          (k, v) => MapEntry(k.toString(), v?.toString() ?? ''),
        );
      }
    } on MissingPluginException {
      // Ignore in widget tests
    }
    return null;
  }

  static Future<void> cancelResolveRequestNotification() async {
    try {
      await _channel.invokeMethod<void>('cancelResolveRequestNotification');
    } on MissingPluginException {
      // Ignore in widget tests
    }
  }

  static Future<void> syncStudentStatusNotification({
    required String incidentId,
    required String lifecycleState,
    String? statusMessage,
  }) async {
    try {
      await _channel.invokeMethod<void>('syncStudentStatusNotification', {
        'incident_id': incidentId,
        'lifecycle_state': lifecycleState,
        'status_message': ?statusMessage,
      });
    } on MissingPluginException {
      // Ignore in widget tests
    }
  }

  static Future<void> clearStudentStatusNotification() async {
    try {
      await _channel.invokeMethod<void>('clearStudentStatusNotification');
    } on MissingPluginException {
      // Ignore in widget tests
    }
  }

  static Future<Map<String, String>?> consumePendingStatusEvent() async {
    try {
      final result = await _channel.invokeMethod<Map<dynamic, dynamic>>(
        'consumePendingStatusEvent',
      );
      if (result != null) {
        return result.map(
          (k, v) => MapEntry(k.toString(), v?.toString() ?? ''),
        );
      }
    } on MissingPluginException {
      // Ignore in widget tests
    }
    return null;
  }

  static Future<bool> consumePendingClosedIncident([String? incidentId]) async {
    try {
      final result = await _channel.invokeMethod<bool>(
        'consumePendingClosedIncident',
        {'incident_id': ?incidentId},
      );
      return result ?? false;
    } on MissingPluginException {
      return false;
    }
  }

  static Future<IncomingGuardAlert?> consumePendingEmergencyAlert() async {
    try {
      final result =
          await _channel.invokeMethod<Map<dynamic, dynamic>>('getPendingEmergencyAlert');
      if (result != null) {
        return IncomingGuardAlert.fromMap(result);
      }
    } on MissingPluginException {
      // Ignore in widget tests
    }
    return null;
  }

  static Future<bool> requestNotificationPermission() async {
    try {
      final granted =
          await _channel.invokeMethod<bool>('requestNotificationPermission');
      return granted ?? true;
    } on MissingPluginException {
      return true;
    }
  }

  static Future<bool> canUseFullScreenIntent() async {
    try {
      final allowed =
          await _channel.invokeMethod<bool>('canUseFullScreenIntent');
      return allowed ?? true;
    } on MissingPluginException {
      return true;
    }
  }

  static Future<void> openFullScreenIntentSettings() async {
    try {
      await _channel.invokeMethod<void>('openFullScreenIntentSettings');
    } on MissingPluginException {
      // Ignore in widget tests
    }
  }

  static Future<void> startForegroundService() async {
    try {
      await requestNotificationPermission();
      await _channel.invokeMethod<void>('startForegroundService');
    } on MissingPluginException {
      // Ignore in widget tests
    }
  }

  static Future<void> stopForegroundService() async {
    try {
      await _channel.invokeMethod<void>('stopForegroundService');
    } on MissingPluginException {
      // Ignore in widget tests
    }
  }

  static Future<void> scheduleLockScreenAlarm({
    Duration delay = const Duration(seconds: 5),
    required IncomingGuardAlert alert,
  }) async {
    try {
      await _channel.invokeMethod<void>('scheduleLockScreenAlarm', {
        'delayMs': delay.inMilliseconds,
        ...alert.toMap(),
      });
    } on MissingPluginException {
      // Ignore in widget tests
    }
  }

  /// Direct trigger hook (reused by Firebase FCM push receiver in Phase 4 Step 2B).
  static Future<void> triggerEmergencyAlarmNow(IncomingGuardAlert alert) async {
    try {
      await _channel.invokeMethod<void>('triggerEmergencyAlarmNow', alert.toMap());
    } on MissingPluginException {
      // Ignore in widget tests
    }
  }

  static Future<void> silenceEmergencyAlarm() async {
    try {
      await _channel.invokeMethod<void>('silenceEmergencyAlarm');
    } on MissingPluginException {
      // Ignore in widget tests
    }
  }
}
