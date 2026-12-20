import 'dart:async';

import 'package:asap_core/asap_core.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart';

import '../services/guard_app_controller.dart';
import '../services/guard_audio_controller.dart';
import 'guard_incidents_screen.dart';

class GuardIncidentDetailScreen extends StatefulWidget {
  final GuardAppController controller;
  final ActiveIncident initialIncident;
  final TileProvider? mapTileProvider;
  final GuardAudioPlayerAdapter Function()? audioPlayerFactory;
  final DateTime Function()? nowUtc;

  const GuardIncidentDetailScreen({
    super.key,
    required this.controller,
    required this.initialIncident,
    this.mapTileProvider,
    this.audioPlayerFactory,
    this.nowUtc,
  });

  @override
  State<GuardIncidentDetailScreen> createState() =>
      _GuardIncidentDetailScreenState();
}

class _GuardIncidentDetailScreenState extends State<GuardIncidentDetailScreen> {
  late final GuardAudioController _audioController;
  late ActiveIncident _incident;
  bool _incidentResolvedRemotely = false;
  int _lastKnownAudioCount = 0;

  @override
  void initState() {
    super.initState();
    _incident = widget.initialIncident;
    _lastKnownAudioCount = _incident.audioEvidence.length;
    _audioController = GuardAudioController(
      baseUrl: widget.controller.session.baseUrl,
      incidentId: _incident.incidentId,
      authTokenProvider: () async => widget.controller.session.accessToken,
      player: widget.audioPlayerFactory?.call(),
      httpClient: widget.controller.httpClient,
      nowUtc: widget.nowUtc,
    );
    _audioController.addListener(_onAudioStateChanged);
    widget.controller.addListener(_onControllerUpdated);

    unawaited(_refreshAudioSafely());
  }

  @override
  void dispose() {
    widget.controller.removeListener(_onControllerUpdated);
    _audioController.removeListener(_onAudioStateChanged);
    _audioController.dispose();
    super.dispose();
  }

  void _onAudioStateChanged() {
    if (!mounted) return;
    setState(() {});
  }

  void _onControllerUpdated() {
    if (!mounted) return;
    final updated = widget.controller.findIncidentById(_incident.incidentId);
    if (updated == null) {
      if (!_incidentResolvedRemotely) {
        setState(() {
          _incidentResolvedRemotely = true;
        });
      }
      return;
    }

    final newAudioCount = updated.audioEvidence.length;
    final shouldRefreshAudio = newAudioCount > _lastKnownAudioCount;
    setState(() {
      _incident = updated;
      _incidentResolvedRemotely = false;
      _lastKnownAudioCount = newAudioCount;
    });

    if (shouldRefreshAudio) {
      unawaited(_refreshAudioSafely());
    }
  }

  Future<void> _refreshAudioSafely() async {
    try {
      await _audioController.refreshChunks();
    } on ApiUnauthorizedException {
      // Handled globally by GuardAppController.handleUnauthorized().
    }
  }

  @override
  Widget build(BuildContext context) {
    final campus = widget.controller.campusConfig;
    final haven = _incident.nearestHaven;
    final batteryText = _incident.batteryLevel != null
        ? '${_incident.batteryLevel}%'
        : 'N/A';

    return Scaffold(
      appBar: AppBar(
        backgroundColor: const Color(0xFF0F172A),
        title: Text(
          _incident.userId,
          style: const TextStyle(fontWeight: FontWeight.bold),
        ),
        actions: [
          Padding(
            padding: const EdgeInsets.only(right: 12),
            child: Center(child: LocationStatusChip(incident: _incident)),
          ),
        ],
      ),
      body: ListView(
        key: const ValueKey('guard_detail_listview'),
        padding: const EdgeInsets.all(14),
        children: [
          if (_incidentResolvedRemotely)
            Container(
              margin: const EdgeInsets.only(bottom: 12),
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: const Color(0xFF14532D).withValues(alpha: 0.45),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: const Color(0xFF22C55E)),
              ),
              child: const Text(
                'This incident is no longer active (cancelled or resolved by student).',
                style: TextStyle(color: Color(0xFFBBF7D0), fontSize: 13),
              ),
            ),
          if (_incident.isDuress)
            Container(
              margin: const EdgeInsets.only(bottom: 12),
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: const Color(0xFF78350F).withValues(alpha: 0.55),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: const Color(0xFFF59E0B)),
              ),
              child: const Row(
                children: [
                  Icon(Icons.warning_amber_rounded, color: Color(0xFFFBBF24)),
                  SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      'DURESS ALERT: Student entered duress PIN. Do not assume stand-down.',
                      style: TextStyle(
                        color: Color(0xFFFDE68A),
                        fontWeight: FontWeight.w600,
                        fontSize: 13,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          _DetailSummaryCard(
            incident: _incident,
            havenText: haven == null
                ? 'Unavailable (no GPS)'
                : '${haven.name} (${haven.distanceM.round()} m)',
            batteryText: batteryText,
          ),
          const SizedBox(height: 12),
          _IncidentMapCard(
            incident: _incident,
            campus: campus,
            mapTileProvider: widget.mapTileProvider,
          ),
          const SizedBox(height: 12),
          _AudioEvidenceCard(
            incident: _incident,
            audioController: _audioController,
            onRefresh: () => unawaited(_refreshAudioSafely()),
          ),
        ],
      ),
    );
  }
}

class _DetailSummaryCard extends StatelessWidget {
  final ActiveIncident incident;
  final String havenText;
  final String batteryText;

  const _DetailSummaryCard({
    required this.incident,
    required this.havenText,
    required this.batteryText,
  });

  @override
  Widget build(BuildContext context) {
    return Card(
      color: const Color(0xFF0F172A),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: const BorderSide(color: Color(0xFF1E293B)),
      ),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        incident.userName != null &&
                                incident.userName!.trim().isNotEmpty
                            ? '${incident.userId} • ${incident.userName}'
                            : incident.userId,
                        style: const TextStyle(
                          fontSize: 17,
                          fontWeight: FontWeight.bold,
                          color: Colors.white,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        'Triggered: ${formatIncidentTimestamp(incident.createdAt)}',
                        style: const TextStyle(
                          color: Color(0xFF94A3B8),
                          fontSize: 12,
                        ),
                      ),
                    ],
                  ),
                ),
                VisualOtpBadge(
                  code: incident.visualOtpCode,
                  hexColor: incident.visualOtpColor,
                ),
              ],
            ),
            const Divider(height: 20, color: Color(0xFF1E293B)),
            _InfoRow(label: 'Battery', value: batteryText),
            const SizedBox(height: 6),
            _InfoRow(label: 'Nearest Safe Haven', value: havenText),
            const SizedBox(height: 6),
            _InfoRow(
              label: 'Location Status',
              value: incident.locationAccuracyM != null &&
                      incident.locationStatus != SosLocationFix.sourceUnavailable
                  ? '${incident.locationSummaryText} (±${incident.locationAccuracyM!.round()} m)'
                  : incident.locationSummaryText,
            ),
          ],
        ),
      ),
    );
  }
}

class _InfoRow extends StatelessWidget {
  final String label;
  final String value;

  const _InfoRow({required this.label, required this.value});

  @override
  Widget build(BuildContext context) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(
          width: 140,
          child: Text(
            label,
            style: const TextStyle(color: Color(0xFF94A3B8), fontSize: 13),
          ),
        ),
        Expanded(
          child: Text(
            value,
            style: const TextStyle(
              color: Color(0xFFE2E8F0),
              fontSize: 13,
              fontWeight: FontWeight.w600,
            ),
          ),
        ),
      ],
    );
  }
}

class _IncidentMapCard extends StatelessWidget {
  final ActiveIncident incident;
  final CampusConfig? campus;
  final TileProvider? mapTileProvider;

  const _IncidentMapCard({
    required this.incident,
    required this.campus,
    this.mapTileProvider,
  });

  @override
  Widget build(BuildContext context) {
    final tileUrl = campus?.map?.tileUrl?.trim();
    final hasTiles = tileUrl != null && tileUrl.isNotEmpty;
    final attributionText = (campus?.map?.attribution.trim().isNotEmpty ?? false)
        ? campus!.map!.attribution.trim()
        : 'Map tiles';
    final maxZoom = campus?.map?.maxZoom ?? 19;

    final hasCoords = incident.hasUsableCoordinates;
    final LatLng? center = hasCoords
        ? LatLng(incident.latitude!, incident.longitude!)
        : (campus != null ? LatLng(campus!.centerLat, campus!.centerLon) : null);

    final markers = <Marker>[
      if (campus != null)
        for (final haven in campus!.sanctuaries)
          Marker(
            key: ValueKey('haven_marker_${haven.id}'),
            point: LatLng(haven.latitude, haven.longitude),
            width: 34,
            height: 34,
            child: Tooltip(
              message: haven.name,
              child: const CircleAvatar(
                backgroundColor: Color(0xFF0F766E),
                child: Icon(Icons.shield, color: Colors.white, size: 18),
              ),
            ),
          ),
      if (hasCoords && incident.locationStatus == 'live')
        Marker(
          key: ValueKey('sos_marker_live_${incident.incidentId}'),
          point: LatLng(incident.latitude!, incident.longitude!),
          width: 44,
          height: 44,
          child: Container(
            decoration: BoxDecoration(
              color: const Color(0xFFEF4444).withValues(alpha: 0.28),
              shape: BoxShape.circle,
              border: Border.all(color: const Color(0xFFEF4444), width: 2.5),
            ),
            child: const Center(
              child: Icon(Icons.emergency_share, color: Colors.white, size: 22),
            ),
          ),
        ),
    ];

    final circles = <CircleMarker>[
      if (hasCoords && incident.locationStatus == 'stale')
        CircleMarker(
          key: ValueKey('sos_marker_stale_${incident.incidentId}'),
          point: LatLng(incident.latitude!, incident.longitude!),
          radius: 18,
          color: const Color(0xFFF59E0B).withValues(alpha: 0.20),
          borderColor: const Color(0xFFF59E0B),
          borderStrokeWidth: 3,
        ),
    ];

    return Card(
      color: const Color(0xFF0F172A),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: const BorderSide(color: Color(0xFF1E293B)),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (!hasTiles)
            Container(
              key: const ValueKey('guard_map_tiles_unconfigured_banner'),
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              color: const Color(0xFF334155),
              child: const Text(
                'Map tiles not configured',
                style: TextStyle(
                  color: Color(0xFFE2E8F0),
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          if (incident.locationStatus == SosLocationFix.sourceUnavailable ||
              !hasCoords)
            Container(
              key: const ValueKey('guard_map_gps_unavailable_banner'),
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              color: const Color(0xFF78350F).withValues(alpha: 0.6),
              child: const Text(
                'GPS unavailable — dispatch patrol using student profile & audio',
                style: TextStyle(
                  color: Color(0xFFFDE68A),
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                ),
              ),
            )
          else if (incident.locationStatus == 'stale')
            Container(
              key: const ValueKey('guard_map_gps_stale_banner'),
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              color: const Color(0xFF78350F).withValues(alpha: 0.6),
              child: Text(
                '${incident.locationSummaryText} — shown as amber ring',
                style: const TextStyle(
                  color: Color(0xFFFDE68A),
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          SizedBox(
            height: 260,
            child: center == null
                ? const Center(
                    child: Text(
                      'Campus coordinates unavailable',
                      style: TextStyle(color: Color(0xFF94A3B8)),
                    ),
                  )
                : FlutterMap(
                    key: const ValueKey('guard_incident_map'),
                    options: MapOptions(
                      initialCenter: center,
                      initialZoom: hasCoords ? 16.0 : 15.0,
                      maxZoom: maxZoom.toDouble(),
                      backgroundColor: const Color(0xFF1E293B),
                    ),
                    children: [
                      if (hasTiles)
                        TileLayer(
                          urlTemplate: tileUrl,
                          maxNativeZoom: maxZoom,
                          maxZoom: maxZoom.toDouble(),
                          userAgentPackageName: 'com.asap.guard',
                          tileProvider: mapTileProvider,
                        ),
                      if (circles.isNotEmpty) CircleLayer(circles: circles),
                      if (markers.isNotEmpty) MarkerLayer(markers: markers),
                      if (hasTiles)
                        SimpleAttributionLayer(
                          builder: (_) => Text(
                            attributionText,
                            style: const TextStyle(fontSize: 11),
                          ),
                        ),
                    ],
                  ),
          ),
        ],
      ),
    );
  }
}

class _AudioEvidenceCard extends StatelessWidget {
  final ActiveIncident incident;
  final GuardAudioController audioController;
  final VoidCallback onRefresh;

  const _AudioEvidenceCard({
    required this.incident,
    required this.audioController,
    required this.onRefresh,
  });

  @override
  Widget build(BuildContext context) {
    final chunks = audioController.chunks;

    return Card(
      color: const Color(0xFF0F172A),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: const BorderSide(color: Color(0xFF1E293B)),
      ),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Icon(
                  Icons.graphic_eq,
                  color: Color(0xFF38BDF8),
                  size: 20,
                ),
                const SizedBox(width: 8),
                const Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'Audio Evidence',
                        style: TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.bold,
                          color: Colors.white,
                        ),
                      ),
                      Text(
                        'Private signed URLs auto-refresh (10m expiry)',
                        style: TextStyle(
                          fontSize: 11,
                          color: Color(0xFF94A3B8),
                        ),
                      ),
                    ],
                  ),
                ),
                IconButton(
                  key: const ValueKey('guard_audio_refresh_button'),
                  tooltip: 'Refresh signed audio links',
                  onPressed: audioController.loading ? null : onRefresh,
                  icon: audioController.loading
                      ? const SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.refresh),
                ),
              ],
            ),
            if (audioController.error != null) ...[
              const SizedBox(height: 8),
              Text(
                audioController.error!,
                style: const TextStyle(color: Color(0xFFFCA5A5), fontSize: 12),
              ),
            ],
            const SizedBox(height: 10),
            if (chunks.isEmpty && !audioController.loading)
              Text(
                incident.audioEvidence.isEmpty
                    ? 'No audio chunks uploaded yet.'
                    : 'Loading signed audio links...',
                style: const TextStyle(color: Color(0xFF94A3B8), fontSize: 13),
              )
            else
              for (final chunk in chunks)
                _AudioChunkTile(
                  chunk: chunk,
                  isActive:
                      audioController.activeChunkIndex == chunk.chunkIndex,
                  isPlaying: audioController.isPlaying &&
                      audioController.activeChunkIndex == chunk.chunkIndex,
                  position: audioController.activeChunkIndex == chunk.chunkIndex
                      ? audioController.position
                      : Duration.zero,
                  duration: audioController.activeChunkIndex == chunk.chunkIndex
                      ? audioController.duration
                      : Duration.zero,
                  onToggle: () => audioController.toggleChunkPlayback(chunk),
                ),
          ],
        ),
      ),
    );
  }
}

class _AudioChunkTile extends StatelessWidget {
  final AudioSignedChunk chunk;
  final bool isActive;
  final bool isPlaying;
  final Duration position;
  final Duration duration;
  final VoidCallback onToggle;

  const _AudioChunkTile({
    required this.chunk,
    required this.isActive,
    required this.isPlaying,
    required this.position,
    required this.duration,
    required this.onToggle,
  });

  @override
  Widget build(BuildContext context) {
    final progress = (isActive && duration.inMilliseconds > 0)
        ? (position.inMilliseconds / duration.inMilliseconds).clamp(0.0, 1.0)
        : 0.0;

    return Container(
      key: ValueKey('audio_chunk_${chunk.chunkIndex}'),
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: const Color(0xFF1E293B),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Column(
        children: [
          Row(
            children: [
              IconButton(
                key: ValueKey('audio_play_button_${chunk.chunkIndex}'),
                onPressed: onToggle,
                icon: Icon(
                  isPlaying ? Icons.pause_circle : Icons.play_circle,
                  color: const Color(0xFF38BDF8),
                  size: 32,
                ),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Chunk #${chunk.chunkIndex}',
                      style: const TextStyle(
                        color: Colors.white,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    Text(
                      formatIncidentTimestamp(chunk.recordedAt),
                      style: const TextStyle(
                        color: Color(0xFF94A3B8),
                        fontSize: 11,
                      ),
                    ),
                  ],
                ),
              ),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(
                  color: chunk.hashVerified
                      ? const Color(0xFF14532D)
                      : const Color(0xFF78350F),
                  borderRadius: BorderRadius.circular(999),
                ),
                child: Text(
                  chunk.hashVerified ? 'SHA-256 Verified' : 'Unverified',
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                    color: chunk.hashVerified
                        ? const Color(0xFFBBF7D0)
                        : const Color(0xFFFDE68A),
                  ),
                ),
              ),
            ],
          ),
          if (isActive) ...[
            const SizedBox(height: 6),
            LinearProgressIndicator(value: progress),
          ],
        ],
      ),
    );
  }
}
