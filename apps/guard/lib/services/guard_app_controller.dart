import 'dart:async';

import 'package:asap_core/asap_core.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import 'guard_alarm_platform.dart';
import 'guard_alert_deduplicator.dart';
import 'guard_fcm_service.dart';
import 'guard_incident_poller.dart';
import 'guard_session_service.dart';

/// Central state coordinator for ASAP Guard:
/// - Session persistence (`guard` role only) + native `guard_logged_in` sync
/// - Locked-screen STREAM_ALARM state, SILENCE vs ACKNOWLEDGE, 401 ring survival
/// - Lifecycle transitions (acknowledge -> en-route -> resolve) & 409 handling
/// - 5-second foreground polling fallback + push/poll deduplication
class GuardAppController extends ChangeNotifier {
  final GuardSessionService session;
  final GuardFcmService fcmService;
  final GuardIncidentPoller poller;
  final GuardAlarmPlatform alarmPlatform;
  final GuardAlertDeduplicator deduplicator;
  final http.Client? httpClient;

  final List<StreamSubscription<dynamic>> _alarmSubs =
      <StreamSubscription<dynamic>>[];
  StreamSubscription<GuardPushRegistrationState>? _fcmRegSub;
  bool _alarmListenersAttached = false;

  bool _initializing = true;
  bool _busy = false;
  bool _transitionBusy = false;
  bool _isLoggingOut = false;
  Future<void>? _unauthorizedFuture;

  CampusConfig? _campusConfig;
  List<ActiveIncident> _incidents = const <ActiveIncident>[];
  GuardAlertBanner? _activeBanner;
  String? _pendingOpenIncidentId;
  String? _pollError;
  String? _campusError;
  String? _sessionNotice;

  GuardAlarmState? _activeAlarm;
  bool _alarmOverlayDismissedForSilence = false;
  String? _pendingAcknowledgeIncidentId;
  String? _alarmActionError;
  String? _cancelledNoticeMessage;
  String? _lifecycleNoticeMessage;
  GuardSetupCheckStatus? _setupCheckStatus;
  bool _pollerBaselineDone = false;
  int _activeAlarmMissingPolls = 0;
  final Set<String> _alertedReviewIds = <String>{};
  final Set<String> _alertedDuressIds = <String>{};

  GuardAppController({
    required this.session,
    required this.fcmService,
    required this.poller,
    GuardAlarmPlatform? alarmPlatform,
    GuardAlertDeduplicator? deduplicator,
    this.httpClient,
  })  : alarmPlatform = alarmPlatform ?? MethodChannelGuardAlarmPlatform(),
        deduplicator = deduplicator ?? GuardAlertDeduplicator();

  bool get isInitializing => _initializing;
  bool get isBusy => _busy;
  bool get isTransitionBusy => _transitionBusy;
  bool get isAuthenticated => session.isAuthenticated;
  CampusConfig? get campusConfig => _campusConfig;
  List<ActiveIncident> get incidents => _incidents;
  GuardAlertBanner? get activeBanner => _activeBanner;
  String? get pendingOpenIncidentId => _pendingOpenIncidentId;
  String? get pollError => _pollError;
  String? get campusError => _campusError;
  String? get sessionNotice => _sessionNotice;

  GuardAlarmState? get activeAlarm => _activeAlarm;
  bool get alarmOverlayDismissedForSilence => _alarmOverlayDismissedForSilence;
  bool get shouldShowFullScreenAlarm =>
      isAuthenticated &&
      _activeAlarm != null &&
      !_alarmOverlayDismissedForSilence;
  String? get pendingAcknowledgeIncidentId => _pendingAcknowledgeIncidentId;
  String? get alarmActionError => _alarmActionError;
  String? get cancelledNoticeMessage => _cancelledNoticeMessage;
  String? get lifecycleNoticeMessage => _lifecycleNoticeMessage;
  GuardSetupCheckStatus? get setupCheckStatus => _setupCheckStatus;
  GuardPushRegistrationState get pushRegistrationState =>
      fcmService.registrationState;

  String get campusDisplayName =>
      _campusConfig?.name ?? session.campusName ?? session.campusId ?? 'Campus';

  void wireApiCallbacks() {
    ApiService.tokenProvider = () async => session.accessToken;
    ApiService.onUnauthorized = (source) {
      unawaited(handleUnauthorized(source: source));
    };
  }

  void _attachAlarmPlatformListeners() {
    if (_alarmListenersAttached) return;
    _alarmListenersAttached = true;

    _fcmRegSub ??= fcmService.onRegistrationStateChanged.listen((_) {
      notifyListeners();
    });

    _alarmSubs.add(
      alarmPlatform.onAlarmStateChanged.listen((state) {
        if (!session.isAuthenticated) return;
        final isNew = _activeAlarm?.incidentId != state.incidentId;
        _activeAlarm = state;
        if (isNew) {
          _alarmOverlayDismissedForSilence = state.silenced;
          _alarmActionError = null;
        }
        deduplicator.markAlarmed(state.incidentId);
        deduplicator.onPushReceived(
          GuardPushAlert(
            type: 'ASAP_SOS',
            incidentId: state.incidentId,
            studentId: state.studentId,
            visualOtpCode: state.visualOtpCode,
            visualOtpColor: state.visualOtpColor,
            nearestHavenName: state.nearestHavenName,
            locationStatus: state.locationStatus,
            locationAgeSeconds: state.locationAgeSeconds,
            isDuress: state.isDuress,
          ),
        );
        notifyListeners();
        unawaited(poller.pollOnce());
      }),
    );

    _alarmSubs.add(
      alarmPlatform.onAlarmStopped.listen((event) {
        if (_activeAlarm != null &&
            (event.incidentId.isEmpty ||
                event.incidentId == _activeAlarm!.incidentId)) {
          _activeAlarm = null;
          _alarmOverlayDismissedForSilence = false;
          _alarmActionError = null;
          if (_pendingAcknowledgeIncidentId == event.incidentId) {
            _pendingAcknowledgeIncidentId = null;
          }
          if (event.reason.startsWith('update:')) {
            final parts = event.reason.split(':');
            final ackBy = parts.length >= 3 ? parts[2] : '';
            if (ackBy.isNotEmpty && ackBy != session.userId) {
              _lifecycleNoticeMessage = 'Taken by $ackBy';
            }
          }
          notifyListeners();
        }
        if (session.isAuthenticated) {
          unawaited(poller.pollOnce());
        }
      }),
    );

    _alarmSubs.add(
      alarmPlatform.onCancelledNotice.listen((event) {
        _cancelledNoticeMessage =
            'Cancelled by student (${event.studentId.isEmpty ? event.incidentId : event.studentId}) with PIN';
        if (_activeAlarm?.incidentId == event.incidentId) {
          _activeAlarm = null;
          _alarmOverlayDismissedForSilence = false;
        }
        if (_pendingAcknowledgeIncidentId == event.incidentId) {
          _pendingAcknowledgeIncidentId = null;
        }
        notifyListeners();
      }),
    );
  }

  /// Loads saved guard session, restores any unstopped native alarm or student
  /// cancel banner, syncs `guard_logged_in`, and starts FCM + 5s polling.
  Future<void> initialize() async {
    _initializing = true;
    wireApiCallbacks();
    _attachAlarmPlatformListeners();
    notifyListeners();

    await session.load();
    await alarmPlatform.setGuardLoggedIn(session.isAuthenticated);

    final restoredAlarm = await alarmPlatform.getActiveAlarmState();
    if (session.isAuthenticated && restoredAlarm != null) {
      _activeAlarm = restoredAlarm;
      _alarmOverlayDismissedForSilence = restoredAlarm.silenced;
      deduplicator.markAlarmed(restoredAlarm.incidentId);
      deduplicator.onPushReceived(
        GuardPushAlert(
          type: 'ASAP_SOS',
          incidentId: restoredAlarm.incidentId,
          studentId: restoredAlarm.studentId,
          visualOtpCode: restoredAlarm.visualOtpCode,
          visualOtpColor: restoredAlarm.visualOtpColor,
          nearestHavenName: restoredAlarm.nearestHavenName,
          locationStatus: restoredAlarm.locationStatus,
          locationAgeSeconds: restoredAlarm.locationAgeSeconds,
          isDuress: restoredAlarm.isDuress,
        ),
      );
    }

    final pendingCancelled = await alarmPlatform.popPendingCancelledNotice();
    if (session.isAuthenticated && pendingCancelled != null) {
      _cancelledNoticeMessage =
          'Cancelled by student (${pendingCancelled.studentId.isEmpty ? pendingCancelled.incidentId : pendingCancelled.studentId}) with PIN';
    }

    _initializing = false;
    notifyListeners();

    if (session.isAuthenticated) {
      await _activateAuthenticatedSession();
      unawaited(refreshSetupCheck());
    }
  }

  Future<void> login({
    required String userId,
    required String password,
    required String baseUrl,
  }) async {
    _busy = true;
    _sessionNotice = null;
    notifyListeners();

    try {
      final normalizedUrl = ApiService.normalizeBaseUrl(baseUrl);
      if (normalizedUrl.isEmpty) {
        throw Exception('Enter a valid backend URL first.');
      }

      final authSession = await ApiService.login(
        rawBaseUrl: normalizedUrl,
        userId: userId,
        password: password,
        client: httpClient,
      );

      // Enforces guard-only policy before persisting any credentials.
      await session.saveSession(authSession, baseUrl: normalizedUrl);
      await alarmPlatform.setGuardLoggedIn(true);

      deduplicator.reset();
      _pollerBaselineDone = false;
      _incidents = const <ActiveIncident>[];
      _activeBanner = null;
      _pollError = null;
      _campusError = null;
      _pendingOpenIncidentId = null;

      await _activateAuthenticatedSession();
      unawaited(refreshSetupCheck());

      // Change B: If guard hit 401 while acknowledging a ringing alarm, finish it now.
      final pendingAckId = _pendingAcknowledgeIncidentId;
      if (pendingAckId != null) {
        _pendingAcknowledgeIncidentId = null;
        await _completePostLoginAcknowledge(pendingAckId);
      }
    } finally {
      _busy = false;
      notifyListeners();
    }
  }

  Future<void> _completePostLoginAcknowledge(String incidentId) async {
    try {
      await acknowledgeIncident(incidentId, openDetailOnSuccess: true);
    } on ApiUnauthorizedException {
      // Unlikely on a fresh login; handled globally.
    } catch (_) {
      // Alarm stays active & visible on GuardAlarmScreen for retry.
    }
  }

  Future<void> _activateAuthenticatedSession() async {
    final token = session.accessToken;
    final guardId = session.userId;
    final baseUrl = session.baseUrl;
    if (token == null || guardId == null || !session.isAuthenticated) return;

    unawaited(
      fcmService.start(
        baseUrl: baseUrl,
        userId: guardId,
        authToken: token,
        onForegroundAlert: _handleForegroundPush,
        onLifecyclePush: _handleLifecyclePush,
        onOpenIncident: requestOpenIncident,
      ),
    );

    unawaited(refreshCampusConfig());

    poller.start(
      baseUrl: baseUrl,
      authToken: token,
      onIncidents: _handlePolledIncidents,
      onError: _handlePollError,
    );
  }

  Future<void> refreshSetupCheck() async {
    _setupCheckStatus = await alarmPlatform.getSetupCheckStatus();
    notifyListeners();
  }

  Future<void> retryPushRegistration() async {
    if (!session.isAuthenticated) return;
    await fcmService.retryRegistration();
  }

  Future<void> refreshCampusConfig() async {
    final token = session.accessToken;
    if (!session.isAuthenticated || token == null) return;
    try {
      final config = await ApiService.fetchCampusConfig(
        session.baseUrl,
        authToken: token,
        client: httpClient,
      );
      if (!session.isAuthenticated) return;
      _campusConfig = config;
      _campusError = null;
      await session.saveCampusConfig(config);
    } on ApiUnauthorizedException {
      // Handled centrally by handleUnauthorized().
    } catch (e) {
      _campusError = 'Unable to load campus map config (${e.runtimeType}).';
    }
    notifyListeners();
  }

  Future<void> refreshIncidentsNow() => poller.pollOnce();

  void _handleForegroundPush(GuardPushAlert alert) {
    if (!session.isAuthenticated) return;

    final banner = deduplicator.onPushReceived(alert);
    final shouldRing = deduplicator.markAlarmed(alert.incidentId);
    if (banner != null) {
      _activeBanner = banner;
    }
    if (shouldRing) {
      final newState = GuardAlarmState.fromPushAlert(alert);
      if (_activeAlarm == null || _activeAlarm!.incidentId != alert.incidentId) {
        _activeAlarm = newState;
        _alarmOverlayDismissedForSilence = false;
        _alarmActionError = null;
        _activeAlarmMissingPolls = 0;
        unawaited(alarmPlatform.triggerAlarmNow(newState));
      }
    }
    if (banner != null || shouldRing) {
      notifyListeners();
    }

    unawaited(poller.pollOnce());
  }

  void _handleLifecyclePush(GuardLifecyclePush push) {
    if (!session.isAuthenticated) return;

    if (push.isStudentCancelled) {
      unawaited(
        alarmPlatform.stopAlarm(
          incidentId: push.incidentId,
          reason: 'student_cancelled',
        ),
      );
      if (_activeAlarm?.incidentId == push.incidentId) {
        _activeAlarm = null;
        _alarmOverlayDismissedForSilence = false;
        _alarmActionError = null;
      }
      if (_pendingAcknowledgeIncidentId == push.incidentId) {
        _pendingAcknowledgeIncidentId = null;
      }
      if (_activeBanner?.incidentId == push.incidentId) {
        _activeBanner = null;
      }
      _cancelledNoticeMessage =
          'Cancelled by student (${push.studentId}) with PIN';
      notifyListeners();
      unawaited(poller.pollOnce());
      return;
    }

    if (push.isNeedsAdminReviewAlert) {
      if (push.shouldAlertGuard(session.userId) &&
          _alertedReviewIds.add(push.incidentId)) {
        final reasonText = switch (push.needsAdminReviewReason) {
          'timeout' => 'Confirmation timed out',
          'unacknowledged_timeout' => 'No guard acknowledged within timeout',
          _ => 'Student still needs help',
        };
        final suffix = push.needsAdminReviewReason == 'unacknowledged_timeout'
            ? 'Acknowledge immediately or await admin review'
            : 'Other guards alerted; admin closure required';
        _activeBanner = GuardAlertBanner(
          incidentId: push.incidentId,
          title: 'NEEDS ADMIN REVIEW: ${push.studentId}',
          body: '$reasonText — $suffix',
          isDuress: false,
        );
        _lifecycleNoticeMessage =
            'Needs Admin Review on ${push.incidentId} ($reasonText)';
        unawaited(
          fcmService.notifyUrgentAlert(
            GuardPushAlert(
              type: push.type,
              incidentId: push.incidentId,
              studentId: push.studentId,
              visualOtpCode: push.visualOtpCode ?? 'ADMIN REVIEW',
              visualOtpColor: push.visualOtpColor ?? '#F59E0B',
              nearestHavenName:
                  push.nearestHavenName ?? 'Needs Admin Review ($reasonText)',
              locationStatus:
                  push.locationStatus ?? SosLocationFix.sourceUnavailable,
              locationAgeSeconds: push.locationAgeSeconds,
              isDuress: false,
            ),
          ),
        );
        notifyListeners();
      }
      unawaited(poller.pollOnce());
      return;
    }

    if (push.isDuressAlert) {
      if (push.shouldAlertGuard(session.userId) &&
          _alertedDuressIds.add(push.incidentId)) {
        final bool isLateOfflineDuress =
            push.needsAdminReviewReason == 'late_offline_duress';
        _activeBanner = GuardAlertBanner(
          incidentId: push.incidentId,
          title: 'DURESS ALERT: ${push.studentId}',
          body: isLateOfflineDuress
              ? 'Late offline duress PIN synced — Admin review & closure required'
              : 'Covert duress PIN entered — Only an admin can close',
          isDuress: true,
        );
        _lifecycleNoticeMessage = isLateOfflineDuress
            ? 'Late offline duress on ${push.incidentId} — Admin closure required'
            : 'Duress alert on ${push.incidentId} — Admin closure required';
        unawaited(
          fcmService.notifyUrgentAlert(
            GuardPushAlert(
              type: push.type,
              incidentId: push.incidentId,
              studentId: push.studentId,
              visualOtpCode: push.visualOtpCode ?? 'DURESS',
              visualOtpColor: push.visualOtpColor ?? '#F59E0B',
              nearestHavenName:
                  push.nearestHavenName ?? 'Campus Security Dispatch',
              locationStatus:
                  push.locationStatus ?? SosLocationFix.sourceUnavailable,
              locationAgeSeconds: push.locationAgeSeconds,
              isDuress: true,
            ),
          ),
        );
        notifyListeners();
      }
      unawaited(poller.pollOnce());
      return;
    }

    if (push.resolveRequestStatus == 'pending') {
      _incidents = _incidents.map((inc) {
        if (inc.incidentId != push.incidentId) return inc;
        return ActiveIncident(
          incidentId: inc.incidentId,
          userId: inc.userId,
          userName: inc.userName,
          campusId: inc.campusId,
          latitude: inc.latitude,
          longitude: inc.longitude,
          locationStatus: inc.locationStatus,
          locationSource: inc.locationSource,
          locationAgeSeconds: inc.locationAgeSeconds,
          locationAccuracyM: inc.locationAccuracyM,
          batteryLevel: inc.batteryLevel,
          status: inc.status,
          lifecycleState: push.lifecycleState,
          acknowledgedBy: push.acknowledgedBy ?? inc.acknowledgedBy,
          acknowledgedAt: inc.acknowledgedAt,
          respondingBy: inc.respondingBy,
          respondingAt: inc.respondingAt,
          resolvedBy: inc.resolvedBy,
          resolvedAt: inc.resolvedAt,
          resolvedOutcome: inc.resolvedOutcome,
          resolvedNote: inc.resolvedNote,
          resolveRequestStatus: 'pending',
          resolveRequestedBy: push.resolveRequestedBy ?? push.actorId,
          resolveRequestedAt: push.timestamp ?? inc.resolveRequestedAt,
          resolveRequestExpiresAt:
              push.resolveRequestExpiresAt ?? inc.resolveRequestExpiresAt,
          resolveRequestedOutcome: inc.resolveRequestedOutcome,
          resolveRequestedNote: inc.resolveRequestedNote,
          resolveRespondedAt: inc.resolveRespondedAt,
          needsAdminReview: push.needsAdminReview,
          needsAdminReviewReason: push.needsAdminReviewReason,
          needsAdminReviewAt: inc.needsAdminReviewAt,
          adminClosedBy: inc.adminClosedBy,
          adminClosedAt: inc.adminClosedAt,
          adminCloseReason: inc.adminCloseReason,
          isDuress: inc.isDuress,
          visualOtpColor: inc.visualOtpColor,
          visualOtpCode: inc.visualOtpCode,
          nearestHaven: inc.nearestHaven,
          createdAt: inc.createdAt,
          audioEvidence: inc.audioEvidence,
        );
      }).toList();
      notifyListeners();
      unawaited(poller.pollOnce());
      return;
    }

    if (push.lifecycleState != 'triggered') {
      unawaited(
        alarmPlatform.stopAlarm(
          incidentId: push.incidentId,
          reason: 'update:${push.lifecycleState}:${push.acknowledgedBy ?? ""}',
        ),
      );
      if (_activeAlarm?.incidentId == push.incidentId) {
        _activeAlarm = null;
        _alarmOverlayDismissedForSilence = false;
        _alarmActionError = null;
      }
      if (_pendingAcknowledgeIncidentId == push.incidentId) {
        _pendingAcknowledgeIncidentId = null;
      }
      if (push.acknowledgedBy != null &&
          push.acknowledgedBy!.isNotEmpty &&
          push.acknowledgedBy != session.userId) {
        _lifecycleNoticeMessage = push.lifecycleState == 'resolved'
            ? 'Resolved by ${push.actorId ?? push.acknowledgedBy}'
            : 'Taken by ${push.acknowledgedBy}';
      }
      notifyListeners();
      unawaited(poller.pollOnce());
    }
  }

  void _handlePolledIncidents(List<ActiveIncident> fetched) {
    if (!session.isAuthenticated) return;
    final prevById = {for (final inc in _incidents) inc.incidentId: inc};
    _incidents = fetched;
    _pollError = null;

    // Reconcile any active alarm against polled lifecycle state.
    // Wait 2 consecutive missing polls before stopping for `poll_missing` so an
    // in-flight poll or slight DB replication lag after ASAP_SOS never kills a fresh alarm.
    final ringing = _activeAlarm;
    if (ringing != null) {
      final matching = findIncidentById(ringing.incidentId);
      if (matching == null) {
        _activeAlarmMissingPolls++;
        if (_activeAlarmMissingPolls >= 2) {
          unawaited(
            alarmPlatform.stopAlarm(
              incidentId: ringing.incidentId,
              reason: 'poll_missing',
            ),
          );
          _activeAlarm = null;
          _alarmOverlayDismissedForSilence = false;
          _activeAlarmMissingPolls = 0;
        }
      } else if (!matching.isTriggered) {
        _activeAlarmMissingPolls = 0;
        unawaited(
          alarmPlatform.stopAlarm(
            incidentId: ringing.incidentId,
            reason: 'poll_taken:${matching.acknowledgedBy ?? ""}',
          ),
        );
        if (matching.acknowledgedBy != null &&
            matching.acknowledgedBy != session.userId) {
          _lifecycleNoticeMessage = 'Taken by ${matching.acknowledgedBy}';
        }
        _activeAlarm = null;
        _alarmOverlayDismissedForSilence = false;
      } else {
        _activeAlarmMissingPolls = 0;
      }
    }

    final newBanners = deduplicator.onPolledIncidents(fetched);
    if (_pollerBaselineDone && newBanners.isNotEmpty) {
      _activeBanner = newBanners.last;
      // Fallback: if FCM push was missed for a brand-new triggered incident, ring once.
      for (final inc in fetched) {
        if (inc.incidentId == newBanners.last.incidentId &&
            inc.isTriggered &&
            _activeAlarm?.incidentId != inc.incidentId &&
            deduplicator.markAlarmed(inc.incidentId)) {
          final fallbackAlarm = GuardAlarmState.fromActiveIncident(inc);
          _activeAlarm = fallbackAlarm;
          _alarmOverlayDismissedForSilence = false;
          _alarmActionError = null;
          unawaited(alarmPlatform.triggerAlarmNow(fallbackAlarm));
          break;
        }
      }
    }
    for (final inc in fetched) {
      final isRequester = inc.resolveRequestedBy != null &&
          inc.resolveRequestedBy == session.userId;
      if (inc.needsAdminReview &&
          !isRequester &&
          _alertedReviewIds.add(inc.incidentId) &&
          _pollerBaselineDone) {
        final reasonText = switch (inc.needsAdminReviewReason) {
          'timeout' => 'Confirmation timed out',
          'unacknowledged_timeout' => 'No guard acknowledged within timeout',
          'late_offline_duress' => 'Late offline duress PIN synced',
          _ => 'Student still needs help',
        };
        final suffix = inc.needsAdminReviewReason == 'unacknowledged_timeout'
            ? 'Acknowledge immediately'
            : 'Admin closure required';
        _activeBanner = GuardAlertBanner(
          incidentId: inc.incidentId,
          title: 'NEEDS ADMIN REVIEW: ${inc.userId}',
          body: '$reasonText — $suffix',
          isDuress: inc.isDuress,
        );
      } else if (inc.needsAdminReview && !_pollerBaselineDone) {
        _alertedReviewIds.add(inc.incidentId);
      }

      final prevInc = prevById[inc.incidentId];
      if ((prevInc == null || !prevInc.isDuress) &&
          inc.isDuress &&
          !isRequester &&
          _alertedDuressIds.add(inc.incidentId) &&
          _pollerBaselineDone &&
          (prevInc != null ||
              inc.needsAdminReviewReason == 'late_offline_duress')) {
        _activeBanner = GuardAlertBanner(
          incidentId: inc.incidentId,
          title: 'DURESS ALERT: ${inc.userId}',
          body: inc.needsAdminReviewReason == 'late_offline_duress'
              ? 'Late offline duress PIN synced — Admin closure required'
              : 'Covert duress active — Only an admin can close',
          isDuress: true,
        );
      } else if (inc.isDuress && !_pollerBaselineDone) {
        _alertedDuressIds.add(inc.incidentId);
      }
    }
    _pollerBaselineDone = true;
    notifyListeners();
  }

  Future<void> _handlePollError(Object error) async {
    if (!session.isAuthenticated) return;
    if (error is ApiUnauthorizedException) {
      await handleUnauthorized(source: 'active_incidents');
      return;
    }
    _pollError = error.toString();
    notifyListeners();
  }

  Future<void> acknowledgeActiveAlarm() async {
    final alarm = _activeAlarm;
    if (alarm == null) return;
    try {
      await acknowledgeIncident(alarm.incidentId, openDetailOnSuccess: true);
    } catch (_) {
      // Unauthorized, ConflictException, and network retry messages are handled
      // in _runLifecycleAction / handleUnauthorized and exposed cleanly to UI.
    }
  }

  Future<void> silenceActiveAlarm() async {
    final alarm = _activeAlarm;
    if (alarm == null) return;
    await alarmPlatform.silenceAlarm();
    _activeAlarm = alarm.copyWith(silenced: true, ringPhase: 'silenced');
    _alarmOverlayDismissedForSilence = true;
    notifyListeners();
  }

  void reopenSilencedAlarm() {
    if (_activeAlarm == null) return;
    _alarmOverlayDismissedForSilence = false;
    notifyListeners();
  }

  Future<IncidentTransitionResult?> acknowledgeIncident(
    String incidentId, {
    bool openDetailOnSuccess = false,
  }) async {
    return _runLifecycleAction(
      incidentId: incidentId,
      onInvoke: () => ApiService.acknowledgeIncident(
        session.baseUrl,
        incidentId: incidentId,
        authToken: session.accessToken,
        client: httpClient,
      ),
      onSuccess: (res) async {
        if (_activeAlarm?.incidentId == incidentId) {
          await alarmPlatform.stopAlarm(
            incidentId: incidentId,
            reason: 'acknowledged_self',
          );
          _activeAlarm = null;
          _alarmOverlayDismissedForSilence = false;
        }
        _alarmActionError = null;
        if (openDetailOnSuccess) {
          _pendingOpenIncidentId = incidentId;
        }
      },
      onConflict: (e) async {
        if (_activeAlarm?.incidentId == incidentId) {
          await alarmPlatform.stopAlarm(
            incidentId: incidentId,
            reason: e.conflictReason ?? 'conflict',
          );
          _activeAlarm = null;
          _alarmOverlayDismissedForSilence = false;
        }
        _alarmActionError = null;
      },
      isAcknowledgeCall: true,
    );
  }

  Future<IncidentTransitionResult?> markIncidentEnRoute(
    String incidentId,
  ) async {
    return _runLifecycleAction(
      incidentId: incidentId,
      onInvoke: () => ApiService.markIncidentEnRoute(
        session.baseUrl,
        incidentId: incidentId,
        authToken: session.accessToken,
        client: httpClient,
      ),
      onSuccess: (res) async {
        if (!res.isOriginalHandler) {
          _lifecycleNoticeMessage =
              'Marked en route by ${res.actorId} (originally acknowledged by ${res.acknowledgedBy ?? "another guard"}).';
        }
      },
    );
  }

  Future<IncidentTransitionResult?> requestResolveIncident(
    String incidentId, {
    required IncidentResolveOutcome outcome,
    String? note,
  }) async {
    return _runLifecycleAction(
      incidentId: incidentId,
      onInvoke: () => ApiService.requestResolveIncident(
        session.baseUrl,
        incidentId: incidentId,
        outcome: outcome,
        note: note,
        authToken: session.accessToken,
        client: httpClient,
      ),
      onSuccess: (res) async {
        _lifecycleNoticeMessage =
            'Resolve confirmation sent (${outcome.label}) — waiting on student PIN.';
      },
    );
  }

  Future<IncidentTransitionResult?> _runLifecycleAction({
    required String incidentId,
    required Future<IncidentTransitionResult> Function() onInvoke,
    Future<void> Function(IncidentTransitionResult res)? onSuccess,
    Future<void> Function(ConflictException err)? onConflict,
    bool isAcknowledgeCall = false,
  }) async {
    if (_transitionBusy) return null;
    _transitionBusy = true;
    _alarmActionError = null;
    notifyListeners();

    try {
      final res = await onInvoke();
      _applyTransitionLocally(res);
      if (onSuccess != null) {
        await onSuccess(res);
      }
      unawaited(poller.pollOnce());
      return res;
    } on ApiUnauthorizedException {
      if (isAcknowledgeCall && _activeAlarm?.incidentId == incidentId) {
        // Change B: Ensure pending acknowledge ID stays recorded cleanly even if
        // onUnauthorized listener already ran before this catch executes.
        _pendingAcknowledgeIncidentId ??= incidentId;
      }
      rethrow;
    } on ConflictException catch (e) {
      if (onConflict != null) {
        await onConflict(e);
      }
      _lifecycleNoticeMessage = e.toGuardFriendlyMessage();
      unawaited(poller.pollOnce());
      rethrow;
    } catch (e) {
      _alarmActionError = 'Request failed — check connection and retry.';
      rethrow;
    } finally {
      _transitionBusy = false;
      notifyListeners();
    }
  }

  void _applyTransitionLocally(IncidentTransitionResult res) {
    if (res.lifecycleState == 'resolved') {
      _incidents = _incidents
          .where((inc) => inc.incidentId != res.incidentId)
          .toList();
      return;
    }
    _incidents = _incidents.map((inc) {
      if (inc.incidentId != res.incidentId) return inc;
      return ActiveIncident(
        incidentId: inc.incidentId,
        userId: inc.userId,
        userName: inc.userName,
        campusId: inc.campusId,
        latitude: inc.latitude,
        longitude: inc.longitude,
        locationStatus: inc.locationStatus,
        locationSource: inc.locationSource,
        locationAgeSeconds: inc.locationAgeSeconds,
        locationAccuracyM: inc.locationAccuracyM,
        batteryLevel: inc.batteryLevel,
        status: res.status,
        lifecycleState: res.lifecycleState,
        acknowledgedBy: res.acknowledgedBy ?? inc.acknowledgedBy,
        acknowledgedAt: res.acknowledgedAt ?? inc.acknowledgedAt,
        respondingBy: res.respondingBy ?? inc.respondingBy,
        respondingAt: res.respondingAt ?? inc.respondingAt,
        resolvedBy: res.resolvedBy ?? inc.resolvedBy,
        resolvedAt: res.resolvedAt ?? inc.resolvedAt,
        resolvedOutcome: res.resolvedOutcome ?? inc.resolvedOutcome,
        resolvedNote: res.resolvedNote ?? inc.resolvedNote,
        resolveRequestStatus: res.resolveRequestStatus,
        resolveRequestedBy: res.resolveRequestedBy ?? inc.resolveRequestedBy,
        resolveRequestedAt: res.resolveRequestedAt ?? inc.resolveRequestedAt,
        resolveRequestExpiresAt:
            res.resolveRequestExpiresAt ?? inc.resolveRequestExpiresAt,
        resolveRequestedOutcome:
            res.resolveRequestedOutcome ?? inc.resolveRequestedOutcome,
        resolveRequestedNote:
            res.resolveRequestedNote ?? inc.resolveRequestedNote,
        resolveRespondedAt: res.resolveRespondedAt ?? inc.resolveRespondedAt,
        needsAdminReview: res.needsAdminReview,
        needsAdminReviewReason:
            res.needsAdminReviewReason ?? inc.needsAdminReviewReason,
        needsAdminReviewAt: res.needsAdminReviewAt ?? inc.needsAdminReviewAt,
        adminClosedBy: res.adminClosedBy ?? inc.adminClosedBy,
        adminClosedAt: res.adminClosedAt ?? inc.adminClosedAt,
        adminCloseReason: res.adminCloseReason ?? inc.adminCloseReason,
        isDuress: inc.isDuress,
        visualOtpColor: inc.visualOtpColor,
        visualOtpCode: inc.visualOtpCode,
        nearestHaven: inc.nearestHaven,
        createdAt: inc.createdAt,
        audioEvidence: inc.audioEvidence,
      );
    }).toList();
  }

  void dismissBanner() {
    if (_activeBanner == null) return;
    _activeBanner = null;
    notifyListeners();
  }

  void dismissCancelledNotice() {
    if (_cancelledNoticeMessage == null) return;
    _cancelledNoticeMessage = null;
    notifyListeners();
  }

  void dismissLifecycleNotice() {
    if (_lifecycleNoticeMessage == null) return;
    _lifecycleNoticeMessage = null;
    notifyListeners();
  }

  void requestOpenIncident(String incidentId) {
    final trimmed = incidentId.trim();
    if (trimmed.isEmpty || !session.isAuthenticated) return;
    _pendingOpenIncidentId = trimmed;
    notifyListeners();
    unawaited(poller.pollOnce());
  }

  void clearPendingOpenIncident() {
    if (_pendingOpenIncidentId == null) return;
    _pendingOpenIncidentId = null;
    notifyListeners();
  }

  ActiveIncident? findIncidentById(String incidentId) {
    for (final inc in _incidents) {
      if (inc.incidentId == incidentId) return inc;
    }
    return null;
  }

  Future<void> logout() async {
    if (_isLoggingOut) return;
    _isLoggingOut = true;
    _busy = true;
    notifyListeners();

    final baseUrl = session.baseUrl;
    final authToken = session.accessToken;

    try {
      poller.stop();
      await alarmPlatform.setGuardLoggedIn(false);
      await alarmPlatform.stopAlarm(reason: 'logout');
      await fcmService.stop(
        unregisterFromBackend: true,
        baseUrl: baseUrl,
        authToken: authToken,
      );
      await session.clearSession();
      _resetVolatileState(clearAlarm: true);
      _pendingAcknowledgeIncidentId = null;
      _sessionNotice = 'Signed out cleanly.';
    } finally {
      _isLoggingOut = false;
      _busy = false;
      notifyListeners();
    }
  }

  Future<void> handleUnauthorized({String source = ''}) {
    if (_isLoggingOut) return Future<void>.value();
    if (_unauthorizedFuture != null) return _unauthorizedFuture!;
    if (!session.isAuthenticated && _incidents.isEmpty && !poller.isRunning) {
      return Future<void>.value();
    }

    final preserveAlarmForAck =
        source == 'acknowledge_sos' && _activeAlarm != null;
    if (preserveAlarmForAck) {
      _pendingAcknowledgeIncidentId = _activeAlarm!.incidentId;
    }

    poller.stop();
    session.clearInMemory();
    _resetVolatileState(clearAlarm: !preserveAlarmForAck);
    _sessionNotice = preserveAlarmForAck
        ? 'Session expired — sign in to finish acknowledging the ringing SOS alarm.'
        : 'Session expired. Please sign in again.';
    notifyListeners();

    final future = () async {
      try {
        final fcmStopFuture = fcmService.stop(unregisterFromBackend: false);
        await alarmPlatform.setGuardLoggedIn(false);
        if (!preserveAlarmForAck) {
          await alarmPlatform.stopAlarm(reason: 'unauthorized');
        }
        await session.clearSession();
        await fcmStopFuture;
      } finally {
        _unauthorizedFuture = null;
      }
    }();
    _unauthorizedFuture = future;
    return future;
  }

  void clearSessionNotice() {
    if (_sessionNotice == null) return;
    _sessionNotice = null;
    notifyListeners();
  }

  void _resetVolatileState({required bool clearAlarm}) {
    deduplicator.reset();
    _pollerBaselineDone = false;
    _alertedReviewIds.clear();
    _alertedDuressIds.clear();
    _incidents = const <ActiveIncident>[];
    _campusConfig = null;
    _activeBanner = null;
    _pendingOpenIncidentId = null;
    _pollError = null;
    _campusError = null;
    _cancelledNoticeMessage = null;
    _lifecycleNoticeMessage = null;
    if (clearAlarm) {
      _activeAlarm = null;
      _alarmOverlayDismissedForSilence = false;
      _alarmActionError = null;
      _activeAlarmMissingPolls = 0;
    }
  }

  @override
  void dispose() {
    poller.stop();
    for (final sub in _alarmSubs) {
      unawaited(sub.cancel());
    }
    _alarmSubs.clear();
    unawaited(_fcmRegSub?.cancel());
    _fcmRegSub = null;
    unawaited(alarmPlatform.dispose());
    unawaited(fcmService.dispose());
    super.dispose();
  }
}
