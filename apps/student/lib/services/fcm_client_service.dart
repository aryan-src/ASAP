import 'dart:async';
import 'dart:io';

import 'package:asap_core/asap_core.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;

enum StudentPushRegistrationPhase {
  uninitialized,
  registering,
  registered,
  failed,
}

class StudentPushRegistrationState {
  final StudentPushRegistrationPhase phase;
  final bool tokenAcquired;
  final bool backendSynced;
  final String? errorMessage;

  const StudentPushRegistrationState({
    this.phase = StudentPushRegistrationPhase.uninitialized,
    this.tokenAcquired = false,
    this.backendSynced = false,
    this.errorMessage,
  });

  bool get isReady =>
      phase == StudentPushRegistrationPhase.registered &&
      tokenAcquired &&
      backendSynced;
}

class StudentPushResolveEvent {
  final String incidentId;
  final String? requestedBy;
  final String? requestedAt;
  final String? expiresAt;
  final String? outcome;
  final String? note;

  const StudentPushResolveEvent({
    required this.incidentId,
    this.requestedBy,
    this.requestedAt,
    this.expiresAt,
    this.outcome,
    this.note,
  });

  static StudentPushResolveEvent? tryParse(Map<String, dynamic> data) {
    if (data['type']?.toString() != 'ASAP_RESOLVE_REQUEST') {
      return null;
    }
    final incidentId = data['incident_id']?.toString().trim() ?? '';
    if (incidentId.isEmpty) {
      return null;
    }
    String? opt(String key) {
      final v = data[key]?.toString().trim();
      return (v == null || v.isEmpty) ? null : v;
    }

    return StudentPushResolveEvent(
      incidentId: incidentId,
      requestedBy: opt('requested_by'),
      requestedAt: opt('requested_at'),
      expiresAt: opt('expires_at'),
      outcome: opt('outcome'),
      note: opt('note'),
    );
  }
}

class StudentPushStatusEvent {
  final String incidentId;
  final String lifecycleState;
  final String statusMessage;
  final String? timestamp;

  const StudentPushStatusEvent({
    required this.incidentId,
    required this.lifecycleState,
    required this.statusMessage,
    this.timestamp,
  });

  static StudentPushStatusEvent? tryParse(Map<String, dynamic> data) {
    if (data['type']?.toString() != 'ASAP_STUDENT_STATUS') {
      return null;
    }
    final incidentId = data['incident_id']?.toString().trim() ?? '';
    final lifecycle =
        data['lifecycle_state']?.toString().trim().toLowerCase() ?? '';
    if (incidentId.isEmpty || lifecycle.isEmpty) {
      return null;
    }
    final msg = studentStatusMessageForLifecycle(
          lifecycle,
          incidentId: incidentId,
        ) ??
        (data['status_message']?.toString().trim() ?? '');
    if (msg.isEmpty) return null;
    final ts = data['timestamp']?.toString().trim();
    return StudentPushStatusEvent(
      incidentId: incidentId,
      lifecycleState: lifecycle,
      statusMessage: msg,
      timestamp: (ts == null || ts.isEmpty) ? null : ts,
    );
  }
}

class StudentPushClosedEvent {
  final String incidentId;
  final String? closedReason;
  final bool isDuress;
  final String? timestamp;

  const StudentPushClosedEvent({
    required this.incidentId,
    this.closedReason,
    this.isDuress = false,
    this.timestamp,
  });

  static StudentPushClosedEvent? tryParse(Map<String, dynamic> data) {
    if (data['type']?.toString() != 'ASAP_SOS_CLOSED') {
      return null;
    }
    final incidentId = data['incident_id']?.toString().trim() ?? '';
    if (incidentId.isEmpty) {
      return null;
    }
    String? opt(String key) {
      final v = data[key]?.toString().trim();
      return (v == null || v.isEmpty) ? null : v;
    }

    final rawDuress = data['is_duress']?.toString().trim().toLowerCase();
    return StudentPushClosedEvent(
      incidentId: incidentId,
      closedReason: opt('closed_reason'),
      isDuress: rawDuress == 'true',
      timestamp: opt('timestamp'),
    );
  }
}

/// Abstraction over FirebaseMessaging reusing Guard's FID registration flow.
abstract class StudentMessagingClient {
  Stream<Map<String, dynamic>> get onForegroundMessageData;
  Stream<Map<String, dynamic>> get onMessageOpenedAppData;
  Stream<String> get onRegistered;
  Future<Map<String, dynamic>?> getInitialMessageData();
  Future<void> register();
  Future<void> unregister();
  Future<void> requestPermission();
}

class FirebaseStudentMessagingClient implements StudentMessagingClient {
  final FirebaseMessaging _messaging;

  FirebaseStudentMessagingClient({FirebaseMessaging? messaging})
      : _messaging = messaging ?? FirebaseMessaging.instance;

  @override
  Stream<Map<String, dynamic>> get onForegroundMessageData =>
      FirebaseMessaging.onMessage.map((msg) => msg.data);

  @override
  Stream<Map<String, dynamic>> get onMessageOpenedAppData =>
      FirebaseMessaging.onMessageOpenedApp.map((msg) => msg.data);

  @override
  Stream<String> get onRegistered => _messaging.onRegistered;

  @override
  Future<Map<String, dynamic>?> getInitialMessageData() async {
    final msg = await _messaging.getInitialMessage();
    return msg?.data;
  }

  @override
  Future<void> register() => _messaging.register();

  @override
  Future<void> unregister() => _messaging.unregister();

  @override
  Future<void> requestPermission() async {
    await _messaging.requestPermission(
      alert: true,
      badge: true,
      sound: true,
    );
  }
}

/// Registers the authenticated student's Firebase Installation ID via `register()`
/// and `onRegistered`, handles resolve/close pushes, and unregisters on logout.
class StudentFcmService {
  static final StudentFcmService instance = StudentFcmService();
  static bool _firebaseInitialized = false;

  final StudentMessagingClient Function()? messagingFactory;
  final http.Client? httpClient;
  final Duration registrationTimeout;

  StudentMessagingClient? _messaging;
  StreamSubscription<Map<String, dynamic>>? _onMessageSub;
  StreamSubscription<Map<String, dynamic>>? _onOpenedSub;
  StreamSubscription<String>? _onRegisteredSub;
  Timer? _registrationTimer;

  bool _running = false;
  int _generation = 0;
  bool _tokenReceivedForAttempt = false;
  String? _baseUrl;
  String? _userId;
  String? _authToken;
  String? _lastAcquiredToken;
  void Function(StudentPushResolveEvent event)? _onResolveRequest;
  void Function(StudentPushStatusEvent event)? _onStatusUpdated;
  void Function(StudentPushClosedEvent event)? _onSosClosed;

  StudentPushRegistrationState _registrationState =
      const StudentPushRegistrationState();
  final StreamController<StudentPushRegistrationState> _regStateCtrl =
      StreamController<StudentPushRegistrationState>.broadcast();

  StudentFcmService({
    StudentMessagingClient? messagingClient,
    this.messagingFactory,
    this.httpClient,
    this.registrationTimeout = const Duration(seconds: 20),
  }) : _messaging = messagingClient;

  StudentPushRegistrationState get registrationState => _registrationState;
  Stream<StudentPushRegistrationState> get onRegistrationStateChanged =>
      _regStateCtrl.stream;
  String? get lastAcquiredToken => _lastAcquiredToken;

  static Future<bool> initializeFirebaseOnce() async {
    if (_firebaseInitialized) return true;
    if (Platform.environment['FLUTTER_TEST'] == 'true') {
      return false;
    }
    try {
      await Firebase.initializeApp().timeout(const Duration(seconds: 5));
      _firebaseInitialized = true;
      return true;
    } catch (_) {
      return false;
    }
  }

  void _setRegistrationState(StudentPushRegistrationState next) {
    _registrationState = next;
    if (!_regStateCtrl.isClosed) {
      _regStateCtrl.add(next);
    }
  }

  String _describeRegistrationError(Object error) {
    if (error is ApiHttpException) {
      return 'HTTP ${error.statusCode}: ${error.message}';
    }
    if (error is FirebaseException) {
      final msg = error.message?.trim();
      return msg != null && msg.isNotEmpty
          ? '${error.code}: $msg'
          : error.code;
    }
    if (error is PlatformException) {
      final msg = error.message?.trim();
      return msg != null && msg.isNotEmpty
          ? '${error.code}: $msg'
          : error.code;
    }
    return '${error.runtimeType}';
  }

  Future<void> start({
    required String baseUrl,
    required String userId,
    required String authToken,
    required void Function(StudentPushResolveEvent event) onResolveRequest,
    void Function(StudentPushStatusEvent event)? onStatusUpdated,
    required void Function(StudentPushClosedEvent event) onSosClosed,
  }) async {
    await _cancelSubscriptions();
    _registrationTimer?.cancel();
    _registrationTimer = null;

    final gen = ++_generation;
    _running = true;
    _baseUrl = baseUrl;
    _userId = userId;
    _authToken = authToken;
    _lastAcquiredToken = null;
    _tokenReceivedForAttempt = false;
    _onResolveRequest = onResolveRequest;
    _onStatusUpdated = onStatusUpdated;
    _onSosClosed = onSosClosed;

    _setRegistrationState(
      const StudentPushRegistrationState(
        phase: StudentPushRegistrationPhase.registering,
      ),
    );

    if (messagingFactory == null && _messaging == null) {
      final ok = await initializeFirebaseOnce();
      if (!ok || !_running || gen != _generation) {
        if (_running && gen == _generation) {
          _setRegistrationState(
            const StudentPushRegistrationState(
              phase: StudentPushRegistrationPhase.failed,
              errorMessage: 'Firebase unavailable on device.',
            ),
          );
        }
        return;
      }
    }

    try {
      _messaging ??=
          messagingFactory?.call() ?? FirebaseStudentMessagingClient();
      final messaging = _messaging!;

      await messaging.requestPermission();
      if (!_running || gen != _generation) return;

      _onMessageSub = messaging.onForegroundMessageData.listen((data) {
        if (!_running || gen != _generation) return;
        final closed = StudentPushClosedEvent.tryParse(data);
        if (closed != null) {
          _onSosClosed?.call(closed);
          return;
        }
        final statusEvent = StudentPushStatusEvent.tryParse(data);
        if (statusEvent != null) {
          _onStatusUpdated?.call(statusEvent);
          return;
        }
        final resolveEvent = StudentPushResolveEvent.tryParse(data);
        if (resolveEvent != null) {
          _onResolveRequest?.call(resolveEvent);
        }
      });

      _onOpenedSub = messaging.onMessageOpenedAppData.listen((data) {
        if (!_running || gen != _generation) return;
        final closed = StudentPushClosedEvent.tryParse(data);
        if (closed != null) {
          _onSosClosed?.call(closed);
          return;
        }
        final statusEvent = StudentPushStatusEvent.tryParse(data);
        if (statusEvent != null) {
          _onStatusUpdated?.call(statusEvent);
          return;
        }
        final resolveEvent = StudentPushResolveEvent.tryParse(data);
        if (resolveEvent != null) {
          _onResolveRequest?.call(resolveEvent);
        }
      });

      _onRegisteredSub = messaging.onRegistered.listen((newToken) {
        if (!_running || gen != _generation) return;
        final trimmed = newToken.trim();
        if (trimmed.isEmpty) return;
        _tokenReceivedForAttempt = true;
        _registrationTimer?.cancel();
        _registrationTimer = null;
        _lastAcquiredToken = trimmed;
        _setRegistrationState(
          const StudentPushRegistrationState(
            phase: StudentPushRegistrationPhase.registering,
            tokenAcquired: true,
            backendSynced: false,
          ),
        );
        unawaited(
          _syncToken(
            gen: gen,
            baseUrl: baseUrl,
            userId: userId,
            authToken: authToken,
            fcmToken: trimmed,
          ),
        );
      });
    } catch (e) {
      if (!_running || gen != _generation) return;
      final desc = _describeRegistrationError(e);
      debugPrint('[ASAP Student FCM] Setup failed ($desc).');
      _setRegistrationState(
        StudentPushRegistrationState(
          phase: StudentPushRegistrationPhase.failed,
          tokenAcquired: false,
          backendSynced: false,
          errorMessage: 'Push setup failed ($desc).',
        ),
      );
      return;
    }

    await _performRegister(gen);

    if (!_running || gen != _generation) return;
    try {
      final messaging = _messaging;
      if (messaging != null) {
        final initialData = await messaging.getInitialMessageData();
        if (_running && gen == _generation && initialData != null) {
          final closed = StudentPushClosedEvent.tryParse(initialData);
          if (closed != null) {
            _onSosClosed?.call(closed);
            return;
          }
          final statusEvent = StudentPushStatusEvent.tryParse(initialData);
          if (statusEvent != null) {
            _onStatusUpdated?.call(statusEvent);
            return;
          }
          final resolveEvent = StudentPushResolveEvent.tryParse(initialData);
          if (resolveEvent != null) {
            _onResolveRequest?.call(resolveEvent);
          }
        }
      }
    } catch (e) {
      debugPrint(
        '[ASAP Student FCM] Launch message check skipped (${e.runtimeType}).',
      );
    }
  }

  Future<void> _performRegister(int gen) async {
    final messaging = _messaging;
    final baseUrl = _baseUrl;
    final userId = _userId;
    final authToken = _authToken;
    if (!_running ||
        gen != _generation ||
        messaging == null ||
        baseUrl == null ||
        userId == null ||
        authToken == null) {
      return;
    }

    _registrationTimer?.cancel();
    _registrationTimer = null;
    _tokenReceivedForAttempt = false;
    _setRegistrationState(
      StudentPushRegistrationState(
        phase: StudentPushRegistrationPhase.registering,
        tokenAcquired: _lastAcquiredToken != null,
        backendSynced: false,
      ),
    );

    try {
      await messaging.register();
    } catch (e) {
      if (!_running || gen != _generation) return;
      final desc = _describeRegistrationError(e);
      debugPrint('[ASAP Student FCM] Firebase register() failed ($desc).');
      _setRegistrationState(
        StudentPushRegistrationState(
          phase: StudentPushRegistrationPhase.failed,
          tokenAcquired: false,
          backendSynced: false,
          errorMessage: 'Push registration failed ($desc).',
        ),
      );
      return;
    }

    if (!_running || gen != _generation) return;
    await Future<void>.delayed(Duration.zero);
    if (!_running || gen != _generation || _tokenReceivedForAttempt) return;

    final existingToken = _lastAcquiredToken;
    if (existingToken != null) {
      _setRegistrationState(
        const StudentPushRegistrationState(
          phase: StudentPushRegistrationPhase.registering,
          tokenAcquired: true,
          backendSynced: false,
        ),
      );
      await _syncToken(
        gen: gen,
        baseUrl: baseUrl,
        userId: userId,
        authToken: authToken,
        fcmToken: existingToken,
      );
      return;
    }

    _registrationTimer = Timer(registrationTimeout, () {
      if (!_running || gen != _generation || _tokenReceivedForAttempt) return;
      debugPrint('[ASAP Student FCM] Timed out waiting for onRegistered FID.');
      _setRegistrationState(
        const StudentPushRegistrationState(
          phase: StudentPushRegistrationPhase.failed,
          tokenAcquired: false,
          backendSynced: false,
          errorMessage:
              'Push registration timed out — no FID received from Firebase.',
        ),
      );
    });
  }

  Future<void> _syncToken({
    required int gen,
    required String baseUrl,
    required String userId,
    required String authToken,
    required String fcmToken,
  }) async {
    if (!_running || gen != _generation) return;
    try {
      await ApiService.registerStudentFcmToken(
        baseUrl: baseUrl,
        campusRegId: userId,
        fcmToken: fcmToken,
        authToken: authToken,
        client: httpClient,
      );
      if (!_running || gen != _generation) return;
      _setRegistrationState(
        const StudentPushRegistrationState(
          phase: StudentPushRegistrationPhase.registered,
          tokenAcquired: true,
          backendSynced: true,
        ),
      );
    } catch (e) {
      if (!_running || gen != _generation) return;
      final desc = _describeRegistrationError(e);
      debugPrint('[ASAP Student FCM] Token sync failed ($desc).');
      _setRegistrationState(
        StudentPushRegistrationState(
          phase: StudentPushRegistrationPhase.failed,
          tokenAcquired: true,
          backendSynced: false,
          errorMessage: 'Student FCM upload failed ($desc).',
        ),
      );
    }
  }

  Future<void> stop({
    bool unregisterFromBackend = false,
    String? baseUrl,
    String? authToken,
  }) async {
    _running = false;
    _generation++;
    _registrationTimer?.cancel();
    _registrationTimer = null;
    _tokenReceivedForAttempt = false;
    _baseUrl = null;
    _userId = null;
    _authToken = null;
    _lastAcquiredToken = null;
    _onResolveRequest = null;
    _onStatusUpdated = null;
    _onSosClosed = null;
    await _cancelSubscriptions();
    _setRegistrationState(const StudentPushRegistrationState());

    if (unregisterFromBackend) {
      if (baseUrl != null &&
          baseUrl.trim().isNotEmpty &&
          authToken != null &&
          authToken.trim().isNotEmpty) {
        try {
          await ApiService.unregisterStudentFcmToken(
            rawBaseUrl: baseUrl,
            authToken: authToken,
            client: httpClient,
          );
        } catch (e) {
          debugPrint(
            '[ASAP Student FCM] Backend unregister failed (${e.runtimeType}).',
          );
        }
      }

      try {
        await _messaging?.unregister();
      } catch (e) {
        debugPrint(
          '[ASAP Student FCM] Local unregister failed (${e.runtimeType}).',
        );
      }
    }
  }

  Future<void> _cancelSubscriptions() async {
    final subs = <StreamSubscription<dynamic>?>[
      _onMessageSub,
      _onOpenedSub,
      _onRegisteredSub,
    ];
    _onMessageSub = null;
    _onOpenedSub = null;
    _onRegisteredSub = null;
    final futures = <Future<void>>[
      for (final sub in subs)
        if (sub != null) sub.cancel().then((_) {}, onError: (_) {}),
    ];
    if (futures.isEmpty) return;
    await Future.wait(futures).timeout(
      const Duration(milliseconds: 50),
      onTimeout: () => const <void>[],
    );
  }

  Future<void> dispose() async {
    await stop(unregisterFromBackend: false);
    if (!_regStateCtrl.isClosed) {
      await _regStateCtrl.close();
    }
  }
}
