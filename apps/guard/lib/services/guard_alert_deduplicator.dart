import 'package:asap_core/asap_core.dart';

/// Non-coordinate urgent alert banner displayed in the Guard UI.
class GuardAlertBanner {
  final String incidentId;
  final String title;
  final String body;
  final bool isDuress;

  const GuardAlertBanner({
    required this.incidentId,
    required this.title,
    required this.body,
    required this.isDuress,
  });

  factory GuardAlertBanner.fromPush(GuardPushAlert alert) {
    return GuardAlertBanner(
      incidentId: alert.incidentId,
      title: alert.notificationTitle,
      body: alert.notificationBody,
      isDuress: alert.isDuress,
    );
  }

  factory GuardAlertBanner.fromIncident(ActiveIncident incident) {
    final title = incident.isDuress
        ? 'DURESS SOS: ${incident.userId}'
        : 'SOS Alert: ${incident.userId}';
    final havenText =
        incident.locationStatus == SosLocationFix.sourceUnavailable ||
                incident.nearestHaven == null
            ? 'Nearest Safe Haven: Unavailable'
            : 'Nearest Safe Haven: ${incident.nearestHaven!.name}';
    return GuardAlertBanner(
      incidentId: incident.incidentId,
      title: title,
      body: '$havenText • ${incident.locationSummaryText}',
      isDuress: incident.isDuress,
    );
  }
}

/// Coordinates foreground FCM pushes and 5-second active-incident polls so the
/// Guard app never raises duplicate banners or notifications for the same
/// incident ID regardless of arrival order.
class GuardAlertDeduplicator {
  final Set<String> _alertedIncidentIds = <String>{};
  bool _initialBaselineCaptured = false;

  bool hasAlerted(String incidentId) =>
      _alertedIncidentIds.contains(incidentId);

  /// Records a foreground FCM push. Returns a [GuardAlertBanner] if this
  /// `incidentId` has not yet been surfaced; returns `null` if suppressed.
  GuardAlertBanner? onPushReceived(GuardPushAlert alert) {
    if (!_alertedIncidentIds.add(alert.incidentId)) {
      return null;
    }
    return GuardAlertBanner.fromPush(alert);
  }

  /// Processes a polled list of active incidents.
  ///
  /// The first poll (`seedBaseline: true` on launch/login) records currently
  /// active IDs without popping an unexpected banner for pre-existing incidents
  /// unless desired, preventing delayed pushes from duplicating already-loaded
  /// rows. Subsequent polls emit banners only for newly discovered IDs that were
  /// not already surfaced by an FCM push.
  List<GuardAlertBanner> onPolledIncidents(
    List<ActiveIncident> incidents, {
    bool emitOnInitialPoll = false,
  }) {
    final newlyDiscovered = <GuardAlertBanner>[];
    final shouldEmit = _initialBaselineCaptured || emitOnInitialPoll;
    _initialBaselineCaptured = true;

    for (final incident in incidents) {
      if (_alertedIncidentIds.add(incident.incidentId) && shouldEmit) {
        newlyDiscovered.add(GuardAlertBanner.fromIncident(incident));
      }
    }
    return newlyDiscovered;
  }

  void reset() {
    _alertedIncidentIds.clear();
    _initialBaselineCaptured = false;
  }
}
