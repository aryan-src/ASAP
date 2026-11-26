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

/// Bridges Flutter to native Android Foreground Service, WakeLock, and STREAM_ALARM lock-screen alerts.
class EmergencyPlatformService {
  static const MethodChannel _channel =
      MethodChannel('com.asap.mobile_app/emergency');

  static void listenForIncomingAlerts(
    void Function(IncomingGuardAlert alert) onAlert,
  ) {
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'onEmergencyAlert' && call.arguments is Map) {
        onAlert(IncomingGuardAlert.fromMap(call.arguments as Map));
      }
    });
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
