import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../services/guard_app_controller.dart';

/// Readiness check verifying all 5 Android prerequisites for reliable
/// locked-screen SOS alarm delivery.
class GuardSetupCheckScreen extends StatefulWidget {
  final GuardAppController controller;

  const GuardSetupCheckScreen({super.key, required this.controller});

  @override
  State<GuardSetupCheckScreen> createState() => _GuardSetupCheckScreenState();
}

class _GuardSetupCheckScreenState extends State<GuardSetupCheckScreen>
    with WidgetsBindingObserver {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(widget.controller.refreshSetupCheck());
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      unawaited(widget.controller.refreshSetupCheck());
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: widget.controller,
      builder: (context, _) {
        final status = widget.controller.setupCheckStatus;

        return Scaffold(
          appBar: AppBar(
            backgroundColor: const Color(0xFF0F172A),
            title: const Text('Alarm Readiness Check'),
            actions: [
              IconButton(
                key: const ValueKey('setup_check_refresh_button'),
                tooltip: 'Re-check permissions',
                onPressed: () => widget.controller.refreshSetupCheck(),
                icon: const Icon(Icons.refresh),
              ),
            ],
          ),
          body: status == null
              ? const Center(child: CircularProgressIndicator())
              : ListView(
                  padding: const EdgeInsets.all(14),
                  children: [
                    Container(
                      padding: const EdgeInsets.all(14),
                      decoration: BoxDecoration(
                        color: status.isAllReady
                            ? const Color(0xFF14532D).withValues(alpha: 0.45)
                            : const Color(0xFF78350F).withValues(alpha: 0.55),
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(
                          color: status.isAllReady
                              ? const Color(0xFF22C55E)
                              : const Color(0xFFF59E0B),
                        ),
                      ),
                      child: Row(
                        children: [
                          Icon(
                            status.isAllReady
                                ? Icons.verified_user
                                : Icons.warning_amber_rounded,
                            color: status.isAllReady
                                ? const Color(0xFF4ADE80)
                                : const Color(0xFFFBBF24),
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Text(
                              status.isAllReady
                                  ? 'All 5 locked-screen alarm checks passed.'
                                  : '${status.missingCount} item(s) need attention before relying on locked-screen alarms.',
                              style: const TextStyle(
                                color: Colors.white,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 14),
                    _CheckTile(
                      itemKey: const ValueKey('setup_item_notifications'),
                      title: '1. Notifications Permission',
                      subtitle: status.notificationsGranted
                          ? 'Allowed — incoming SOS pushes can alert immediately.'
                          : 'Required on Android 13+ so incoming SOS alarms can surface.',
                      ready: status.notificationsGranted,
                      buttonLabel: 'Grant',
                      onFix: () async {
                        await widget.controller.alarmPlatform
                            .requestNotificationPermission();
                        await widget.controller.refreshSetupCheck();
                      },
                    ),
                    _CheckTile(
                      itemKey: const ValueKey('setup_item_fullscreen'),
                      title: '2. Full-Screen Lock-Screen Alerts',
                      subtitle: status.fullScreenIntentGranted
                          ? 'Allowed — alarms wake and appear directly over the lock screen.'
                          : 'Required on Android 14+ to pop the alarm over a locked phone.',
                      ready: status.fullScreenIntentGranted,
                      buttonLabel: 'Open Settings',
                      onFix: () => widget.controller.alarmPlatform
                          .openFullScreenIntentSettings(),
                    ),
                    _CheckTile(
                      itemKey: const ValueKey('setup_item_battery'),
                      title: '3. Battery Optimization Exemption',
                      subtitle: status.batteryOptimizationIgnored
                          ? 'Unrestricted — Doze will not defer alarm services.'
                          : 'Restricted — Doze/OEM battery savers may delay background alerts. Also enable AutoStart on Xiaomi/Vivo/Oppo devices.',
                      ready: status.batteryOptimizationIgnored,
                      buttonLabel: 'Unrestrict',
                      onFix: () => widget.controller.alarmPlatform
                          .openBatteryOptimizationSettings(),
                    ),
                    _CheckTile(
                      itemKey: const ValueKey('setup_item_volume'),
                      title: '4. Alarm Volume & DND Filter',
                      subtitle: status.interruptionFilter == 'none'
                          ? 'Warning: Device is in Total Silence DND (alarms muted). Alarm volume: ${status.alarmVolumePercent}%.'
                          : 'Alarm stream volume: ${status.alarmVolumePercent}% (DND filter: ${status.interruptionFilter}).',
                      ready: status.alarmVolumeReady,
                      buttonLabel: 'Adjust Volume',
                      onFix: () => widget.controller.alarmPlatform
                          .openAlarmVolumeSettings(),
                    ),
                    _CheckTile(
                      itemKey: const ValueKey('setup_item_dnd_override'),
                      title: '5. Do Not Disturb Override',
                      subtitle: status.dndPolicyAccessGranted
                          ? 'Granted — emergency alarms are permitted to override DND policy.'
                          : 'Grant Notification Policy access so emergency alarms can bypass Do Not Disturb.',
                      ready: status.dndPolicyAccessGranted,
                      buttonLabel: 'Allow Override',
                      onFix: () => widget.controller.alarmPlatform
                          .openDndPolicySettings(),
                    ),
                  ],
                ),
        );
      },
    );
  }
}

class _CheckTile extends StatelessWidget {
  final Key itemKey;
  final String title;
  final String subtitle;
  final bool ready;
  final String buttonLabel;
  final Future<void> Function() onFix;

  const _CheckTile({
    required this.itemKey,
    required this.title,
    required this.subtitle,
    required this.ready,
    required this.buttonLabel,
    required this.onFix,
  });

  @override
  Widget build(BuildContext context) {
    return Card(
      key: itemKey,
      margin: const EdgeInsets.only(bottom: 10),
      color: const Color(0xFF0F172A),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(
          color: ready ? const Color(0xFF1E293B) : const Color(0xFFF59E0B),
        ),
      ),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(
              ready ? Icons.check_circle : Icons.error_outline,
              color:
                  ready ? const Color(0xFF22C55E) : const Color(0xFFFBBF24),
              size: 24,
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 15,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    subtitle,
                    style: const TextStyle(
                      color: Color(0xFF94A3B8),
                      fontSize: 12,
                    ),
                  ),
                ],
              ),
            ),
            if (!ready) ...[
              const SizedBox(width: 8),
              FilledButton(
                onPressed: onFix,
                style: FilledButton.styleFrom(
                  backgroundColor: const Color(0xFFD97706),
                  foregroundColor: Colors.white,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 8,
                  ),
                ),
                child: Text(buttonLabel, style: const TextStyle(fontSize: 12)),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
