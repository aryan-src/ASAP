import 'package:asap_core/asap_core.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_map/flutter_map.dart';

import '../services/guard_app_controller.dart';
import '../services/guard_audio_controller.dart';
import '../services/guard_fcm_service.dart';
import 'guard_incident_detail_screen.dart';
import 'guard_setup_check_screen.dart';

class GuardIncidentsScreen extends StatefulWidget {
  final GuardAppController controller;
  final TileProvider? mapTileProvider;
  final GuardAudioPlayerAdapter Function()? audioPlayerFactory;

  const GuardIncidentsScreen({
    super.key,
    required this.controller,
    this.mapTileProvider,
    this.audioPlayerFactory,
  });

  @override
  State<GuardIncidentsScreen> createState() => _GuardIncidentsScreenState();
}

class _GuardIncidentsScreenState extends State<GuardIncidentsScreen> {
  String? _lastAutoOpenedIncidentId;

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_handleControllerChange);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _maybeNavigateToPendingIncident();
    });
  }

  @override
  void didUpdateWidget(covariant GuardIncidentsScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.removeListener(_handleControllerChange);
      widget.controller.addListener(_handleControllerChange);
    }
  }

  @override
  void dispose() {
    widget.controller.removeListener(_handleControllerChange);
    super.dispose();
  }

  void _handleControllerChange() {
    if (!mounted) return;
    _maybeNavigateToPendingIncident();
  }

  void _maybeNavigateToPendingIncident() {
    final pendingId = widget.controller.pendingOpenIncidentId;
    if (pendingId == null || pendingId == _lastAutoOpenedIncidentId) return;

    final match = widget.controller.findIncidentById(pendingId);
    if (match == null) return;

    _lastAutoOpenedIncidentId = pendingId;
    widget.controller.clearPendingOpenIncident();
    _openDetail(match);
  }

  void _openDetail(ActiveIncident incident) {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => GuardIncidentDetailScreen(
          controller: widget.controller,
          initialIncident: incident,
          mapTileProvider: widget.mapTileProvider,
          audioPlayerFactory: widget.audioPlayerFactory,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final controller = widget.controller;
    final incidents = controller.incidents;
    final banner = controller.activeBanner;
    final cancelledNotice = controller.cancelledNoticeMessage;
    final lifecycleNotice = controller.lifecycleNoticeMessage;
    final unackAlarm = controller.activeAlarm;
    final setupStatus = controller.setupCheckStatus;
    final pushState = controller.pushRegistrationState;
    final missingSetup =
        (setupStatus?.missingCount ?? 0) + (pushState.isReady ? 0 : 1);
    final guardId = controller.session.userId ?? 'Guard';
    final campusName = controller.campusDisplayName;

    return Scaffold(
      appBar: AppBar(
        backgroundColor: const Color(0xFF0F172A),
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              'ASAP Guard',
              style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
            ),
            Text(
              '$campusName • $guardId',
              style: const TextStyle(
                fontSize: 12,
                color: Color(0xFF94A3B8),
              ),
            ),
          ],
        ),
        actions: [
          IconButton(
            key: const ValueKey('guard_setup_check_button'),
            tooltip: missingSetup > 0
                ? 'Alarm readiness ($missingSetup issue(s))'
                : 'Alarm readiness check',
            onPressed: () {
              Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) => GuardSetupCheckScreen(controller: controller),
                ),
              );
            },
            icon: Stack(
              clipBehavior: Clip.none,
              children: [
                Icon(
                  Icons.verified_user_outlined,
                  color: missingSetup > 0
                      ? const Color(0xFFFBBF24)
                      : const Color(0xFF4ADE80),
                ),
                if (missingSetup > 0)
                  Positioned(
                    right: -4,
                    top: -4,
                    child: Container(
                      padding: const EdgeInsets.all(3),
                      decoration: const BoxDecoration(
                        color: Color(0xFFEF4444),
                        shape: BoxShape.circle,
                      ),
                      child: Text(
                        '$missingSetup',
                        style: const TextStyle(
                          fontSize: 9,
                          fontWeight: FontWeight.bold,
                          color: Colors.white,
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
          IconButton(
            key: const ValueKey('guard_refresh_button'),
            tooltip: 'Refresh active alerts',
            onPressed: () => controller.refreshIncidentsNow(),
            icon: const Icon(Icons.refresh),
          ),
          IconButton(
            key: const ValueKey('guard_logout_button'),
            tooltip: 'Sign out',
            onPressed: controller.isBusy ? null : () => controller.logout(),
            icon: const Icon(Icons.logout),
          ),
        ],
      ),
      body: Column(
        children: [
          _PollingStatusBar(
            isPolling: controller.poller.isRunning,
            activeCount: incidents.length,
            pollError: controller.pollError,
            campusError: controller.campusError,
          ),
          if (pushState.phase == GuardPushRegistrationPhase.failed)
            Container(
              key: const ValueKey('guard_push_failed_banner'),
              width: double.infinity,
              margin: const EdgeInsets.fromLTRB(12, 8, 12, 2),
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              decoration: BoxDecoration(
                color: const Color(0xFF7F1D1D).withValues(alpha: 0.75),
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: const Color(0xFFF87171)),
              ),
              child: Row(
                children: [
                  const Icon(
                    Icons.notifications_off_outlined,
                    color: Color(0xFFFCA5A5),
                    size: 18,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      pushState.errorMessage ??
                          'Push alerts not registered — locked-screen wake unavailable.',
                      style: const TextStyle(
                        color: Color(0xFFFEE2E2),
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  TextButton(
                    onPressed: () {
                      Navigator.of(context).push(
                        MaterialPageRoute<void>(
                          builder: (_) =>
                              GuardSetupCheckScreen(controller: controller),
                        ),
                      );
                    },
                    child: const Text('Setup Check'),
                  ),
                ],
              ),
            ),
          if (cancelledNotice != null)
            Container(
              key: const ValueKey('guard_cancelled_banner'),
              width: double.infinity,
              margin: const EdgeInsets.fromLTRB(12, 10, 12, 2),
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: const Color(0xFF1E293B),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: const Color(0xFF38BDF8)),
              ),
              child: Row(
                children: [
                  const Icon(Icons.cancel_outlined, color: Color(0xFF38BDF8)),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      cancelledNotice,
                      style: const TextStyle(
                        color: Colors.white,
                        fontWeight: FontWeight.w600,
                        fontSize: 13,
                      ),
                    ),
                  ),
                  TextButton(
                    key: const ValueKey('guard_cancelled_dismiss_button'),
                    onPressed: controller.dismissCancelledNotice,
                    child: const Text('DISMISS'),
                  ),
                ],
              ),
            ),
          if (lifecycleNotice != null)
            Container(
              key: const ValueKey('guard_lifecycle_notice_banner'),
              width: double.infinity,
              margin: const EdgeInsets.fromLTRB(12, 8, 12, 2),
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              decoration: BoxDecoration(
                color: const Color(0xFF0F172A),
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: const Color(0xFF60A5FA)),
              ),
              child: Row(
                children: [
                  const Icon(Icons.info_outline, color: Color(0xFF60A5FA), size: 18),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      lifecycleNotice,
                      style: const TextStyle(
                        color: Color(0xFFE2E8F0),
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  IconButton(
                    tooltip: 'Dismiss notice',
                    onPressed: controller.dismissLifecycleNotice,
                    icon: const Icon(Icons.close, size: 16),
                  ),
                ],
              ),
            ),
          if (unackAlarm != null)
            Container(
              key: ValueKey('guard_unacknowledged_alarm_bar_${unackAlarm.incidentId}'),
              width: double.infinity,
              margin: const EdgeInsets.fromLTRB(12, 8, 12, 2),
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: const Color(0xFF78350F).withValues(alpha: 0.75),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: const Color(0xFFF59E0B)),
              ),
              child: Row(
                children: [
                  const Icon(Icons.volume_off, color: Color(0xFFFBBF24)),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      unackAlarm.silenced
                          ? 'Alarm silenced — ${unackAlarm.studentId} SOS still UNACKNOWLEDGED'
                          : 'Unacknowledged SOS alarm active — ${unackAlarm.studentId}',
                      style: const TextStyle(
                        color: Color(0xFFFEF3C7),
                        fontWeight: FontWeight.bold,
                        fontSize: 12,
                      ),
                    ),
                  ),
                  FilledButton(
                    onPressed: controller.reopenSilencedAlarm,
                    style: FilledButton.styleFrom(
                      backgroundColor: const Color(0xFF16A34A),
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                    ),
                    child: const Text('OPEN ALARM', style: TextStyle(fontSize: 11)),
                  ),
                ],
              ),
            ),
          if (banner != null)
            Container(
              key: ValueKey('guard_urgent_banner_${banner.incidentId}'),
              width: double.infinity,
              margin: const EdgeInsets.fromLTRB(12, 10, 12, 4),
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: const Color(0xFF7F1D1D),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: const Color(0xFFF87171)),
              ),
              child: Row(
                children: [
                  const Icon(
                    Icons.notifications_active,
                    color: Color(0xFFFCA5A5),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          banner.title,
                          style: const TextStyle(
                            fontWeight: FontWeight.bold,
                            color: Colors.white,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          banner.body,
                          style: const TextStyle(
                            color: Color(0xFFFEE2E2),
                            fontSize: 12,
                          ),
                        ),
                      ],
                    ),
                  ),
                  TextButton(
                    onPressed: () {
                      final inc = controller.findIncidentById(banner.incidentId);
                      controller.dismissBanner();
                      if (inc != null) {
                        _openDetail(inc);
                      } else {
                        controller.requestOpenIncident(banner.incidentId);
                      }
                    },
                    child: const Text(
                      'VIEW',
                      style: TextStyle(color: Colors.white),
                    ),
                  ),
                  IconButton(
                    tooltip: 'Dismiss alert banner',
                    onPressed: controller.dismissBanner,
                    icon: const Icon(
                      Icons.close,
                      color: Color(0xFFFCA5A5),
                      size: 18,
                    ),
                  ),
                ],
              ),
            ),
          Expanded(
            child: RefreshIndicator(
              onRefresh: controller.refreshIncidentsNow,
              child: incidents.isEmpty
                  ? ListView(
                      physics: const AlwaysScrollableScrollPhysics(),
                      padding: const EdgeInsets.all(24),
                      children: [
                        const SizedBox(height: 60),
                        const Icon(
                          Icons.verified_user_outlined,
                          size: 56,
                          color: Color(0xFF22C55E),
                        ),
                        const SizedBox(height: 16),
                        Text(
                          'No active SOS alerts for $campusName',
                          textAlign: TextAlign.center,
                          style: const TextStyle(
                            fontSize: 17,
                            fontWeight: FontWeight.w600,
                            color: Colors.white,
                          ),
                        ),
                        const SizedBox(height: 8),
                        const Text(
                          'Listening for push alerts and polling every 5 seconds while open.',
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            color: Color(0xFF94A3B8),
                            fontSize: 13,
                          ),
                        ),
                      ],
                    )
                  : ListView.separated(
                      padding: const EdgeInsets.all(12),
                      itemCount: incidents.length,
                      separatorBuilder: (_, _) => const SizedBox(height: 10),
                      itemBuilder: (context, index) {
                        final incident = incidents[index];
                        return _IncidentCard(
                          incident: incident,
                          onTap: () => _openDetail(incident),
                        );
                      },
                    ),
            ),
          ),
        ],
      ),
    );
  }
}

class _PollingStatusBar extends StatelessWidget {
  final bool isPolling;
  final int activeCount;
  final String? pollError;
  final String? campusError;

  const _PollingStatusBar({
    required this.isPolling,
    required this.activeCount,
    this.pollError,
    this.campusError,
  });

  @override
  Widget build(BuildContext context) {
    final err = pollError ?? campusError;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
      color: err != null
          ? const Color(0xFF78350F).withValues(alpha: 0.45)
          : const Color(0xFF0F172A),
      child: Row(
        children: [
          Icon(
            err != null
                ? Icons.warning_amber_rounded
                : (isPolling ? Icons.sensors : Icons.pause_circle_outline),
            size: 16,
            color: err != null
                ? const Color(0xFFFBBF24)
                : const Color(0xFF4ADE80),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              err ??
                  'Active alerts: $activeCount • '
                      '${isPolling ? "Live polling (5s)" : "Polling paused"}',
              style: TextStyle(
                fontSize: 12,
                color: err != null
                    ? const Color(0xFFFDE68A)
                    : const Color(0xFFCBD5E1),
              ),
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ],
      ),
    );
  }
}

class _IncidentCard extends StatelessWidget {
  final ActiveIncident incident;
  final VoidCallback onTap;

  const _IncidentCard({
    required this.incident,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final havenText =
        incident.locationStatus == SosLocationFix.sourceUnavailable ||
                incident.nearestHaven == null
            ? 'Unavailable (no GPS)'
            : '${incident.nearestHaven!.name} (${_formatDistance(incident.nearestHaven!.distanceM)})';
    final batteryText = incident.batteryLevel != null
        ? '${incident.batteryLevel}%'
        : 'N/A';

    return Card(
      key: ValueKey('incident_card_${incident.incidentId}'),
      color: const Color(0xFF0F172A),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(
          color: incident.isDuress
              ? const Color(0xFFF59E0B)
              : const Color(0xFF1E293B),
        ),
      ),
      child: InkWell(
        borderRadius: BorderRadius.circular(14),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  Expanded(
                    child: Text(
                      incident.userName != null &&
                              incident.userName!.trim().isNotEmpty
                          ? '${incident.userId} (${incident.userName})'
                          : incident.userId,
                      style: const TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.bold,
                        color: Colors.white,
                      ),
                    ),
                  ),
                  Wrap(
                    spacing: 6,
                    runSpacing: 4,
                    children: [
                      if (incident.isDuress)
                        const _BadgeChip(
                          label: 'DURESS',
                          backgroundColor: Color(0xFF78350F),
                          borderColor: Color(0xFFF59E0B),
                          textColor: Color(0xFFFDE68A),
                        ),
                      if (incident.needsAdminReview)
                        const _BadgeChip(
                          label: 'NEEDS ADMIN REVIEW',
                          backgroundColor: Color(0xFF7F1D1D),
                          borderColor: Color(0xFFF87171),
                          textColor: Color(0xFFFECACA),
                        ),
                      if (incident.isResolvePending)
                        const _BadgeChip(
                          label: 'CONFIRM PENDING',
                          backgroundColor: Color(0xFF0C4A6E),
                          borderColor: Color(0xFF38BDF8),
                          textColor: Color(0xFFBAE6FD),
                        ),
                      LifecycleStateChip(incident: incident),
                      LocationStatusChip(incident: incident),
                    ],
                  ),
                ],
              ),
              const SizedBox(height: 6),
              Text(
                formatHandlerLine(incident),
                style: const TextStyle(
                  color: Color(0xFF93C5FD),
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 10),
              Wrap(
                spacing: 14,
                runSpacing: 6,
                children: [
                  _MetaText(
                    icon: Icons.access_time,
                    text: formatIncidentTimestamp(incident.createdAt),
                  ),
                  _MetaText(
                    icon: Icons.battery_std,
                    text: 'Battery $batteryText',
                  ),
                  _MetaText(
                    icon: Icons.audiotrack,
                    text: '${incident.audioEvidence.length} audio',
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Row(
                children: [
                  const Icon(
                    Icons.shield_outlined,
                    size: 16,
                    color: Color(0xFF38BDF8),
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      'Nearest Safe Haven: $havenText',
                      style: const TextStyle(
                        color: Color(0xFFE2E8F0),
                        fontSize: 13,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  VisualOtpBadge(
                    code: incident.visualOtpCode,
                    hexColor: incident.visualOtpColor,
                  ),
                  const Row(
                    children: [
                      Text(
                        'Inspect',
                        style: TextStyle(
                          color: Color(0xFF93C5FD),
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      SizedBox(width: 4),
                      Icon(
                        Icons.chevron_right,
                        size: 18,
                        color: Color(0xFF93C5FD),
                      ),
                    ],
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class LocationStatusChip extends StatelessWidget {
  final ActiveIncident incident;

  const LocationStatusChip({super.key, required this.incident});

  @override
  Widget build(BuildContext context) {
    final bool isAmber = incident.locationStatus == 'stale' ||
        incident.locationStatus == SosLocationFix.sourceUnavailable;

    return _BadgeChip(
      label: incident.locationSummaryText,
      backgroundColor: isAmber
          ? const Color(0xFF78350F).withValues(alpha: 0.7)
          : const Color(0xFF14532D).withValues(alpha: 0.7),
      borderColor:
          isAmber ? const Color(0xFFF59E0B) : const Color(0xFF22C55E),
      textColor:
          isAmber ? const Color(0xFFFDE68A) : const Color(0xFFBBF7D0),
    );
  }
}

class LifecycleStateChip extends StatelessWidget {
  final ActiveIncident incident;

  const LifecycleStateChip({super.key, required this.incident});

  @override
  Widget build(BuildContext context) {
    final String label;
    final Color bg;
    final Color border;
    final Color fg;

    switch (incident.lifecycleState) {
      case 'acknowledged':
        label = 'ACKNOWLEDGED';
        bg = const Color(0xFF0C4A6E);
        border = const Color(0xFF38BDF8);
        fg = const Color(0xFFBAE6FD);
      case 'responding':
        label = 'EN ROUTE';
        bg = const Color(0xFF064E3B);
        border = const Color(0xFF34D399);
        fg = const Color(0xFFA7F3D0);
      case 'resolved':
        label = 'RESOLVED';
        bg = const Color(0xFF1E293B);
        border = const Color(0xFF94A3B8);
        fg = const Color(0xFFE2E8F0);
      default:
        label = 'TRIGGERED';
        bg = const Color(0xFF7F1D1D);
        border = const Color(0xFFF87171);
        fg = const Color(0xFFFECACA);
    }

    return _BadgeChip(
      label: label,
      backgroundColor: bg,
      borderColor: border,
      textColor: fg,
    );
  }
}

String formatHandlerLine(ActiveIncident incident) {
  final ackBy = incident.acknowledgedBy?.trim() ?? '';
  final respBy = incident.respondingBy?.trim() ?? '';
  if (incident.isResponding && respBy.isNotEmpty) {
    if (ackBy.isNotEmpty && ackBy != respBy) {
      return 'En route: $respBy (originally acknowledged by $ackBy)';
    }
    return 'En route: $respBy';
  }
  if (ackBy.isNotEmpty) {
    return 'Acknowledged by $ackBy';
  }
  return 'Awaiting guard acknowledgement';
}

class VisualOtpBadge extends StatelessWidget {
  final String code;
  final String hexColor;

  const VisualOtpBadge({
    super.key,
    required this.code,
    required this.hexColor,
  });

  @override
  Widget build(BuildContext context) {
    final swatch = parseHexColor(hexColor);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      decoration: BoxDecoration(
        color: const Color(0xFF1E293B),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: swatch.withValues(alpha: 0.7)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 10,
            height: 10,
            decoration: BoxDecoration(
              color: swatch,
              shape: BoxShape.circle,
            ),
          ),
          const SizedBox(width: 6),
          Text(
            code.isEmpty ? 'OTP N/A' : code,
            style: const TextStyle(
              color: Colors.white,
              fontSize: 12,
              fontWeight: FontWeight.w600,
              letterSpacing: 0.4,
            ),
          ),
        ],
      ),
    );
  }
}

class _BadgeChip extends StatelessWidget {
  final String label;
  final Color backgroundColor;
  final Color borderColor;
  final Color textColor;

  const _BadgeChip({
    required this.label,
    required this.backgroundColor,
    required this.borderColor,
    required this.textColor,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: backgroundColor,
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: borderColor),
      ),
      child: Text(
        label,
        style: TextStyle(
          color: textColor,
          fontSize: 11,
          fontWeight: FontWeight.w700,
        ),
      ),
    );
  }
}

class _MetaText extends StatelessWidget {
  final IconData icon;
  final String text;

  const _MetaText({required this.icon, required this.text});

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, size: 14, color: const Color(0xFF94A3B8)),
        const SizedBox(width: 4),
        Text(
          text,
          style: const TextStyle(color: Color(0xFFCBD5E1), fontSize: 12),
        ),
      ],
    );
  }
}

Color parseHexColor(String hex) {
  final clean = hex.trim().replaceFirst('#', '');
  if (clean.length == 6) {
    final parsed = int.tryParse('FF$clean', radix: 16);
    if (parsed != null) return Color(parsed);
  }
  return const Color(0xFFF59E0B);
}

String _formatDistance(double meters) {
  if (meters >= 1000) {
    return '${(meters / 1000).toStringAsFixed(2)} km';
  }
  return '${meters.round()} m';
}

String formatIncidentTimestamp(String rawIso) {
  final parsed = DateTime.tryParse(rawIso);
  if (parsed == null) return rawIso;
  final local = parsed.toLocal();
  final hh = local.hour.toString().padLeft(2, '0');
  final mm = local.minute.toString().padLeft(2, '0');
  final ss = local.second.toString().padLeft(2, '0');
  return '$hh:$mm:$ss';
}
