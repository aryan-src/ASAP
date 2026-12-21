# Project ASAP Features

Honest feature inventory for the Project ASAP monorepo (`backend`, `apps/student`, `apps/guard`, `web/console`, `packages/asap_core`).

Status rules:
- `tested on emulator`: Explicitly verified on Android emulator/console by the developer.
- `tested on real phone`: Explicitly verified on physical mobile hardware by the developer.
- `untested`: Not yet verified on emulator/real hardware (unit/widget/API automated tests are not listed as live emulator/phone verification).

## Built Features

| Feature | Summary | Status | Known Limits |
| :--- | :--- | :--- | :--- |
| Student login and JWT session | Authenticates seeded students with Argon2id passwords and stores Bearer JWTs in secure storage. | tested on emulator | No self-service sign-up or refresh tokens; expired JWTs require re-login once outside an active SOS. |
| Online SOS trigger & visual OTP | Starts a 5-second cancelable countdown, sends `POST /api/v1/sos/trigger` with idempotent `client_sos_id`, and displays Visual OTP + nearest Safe Haven. | tested on emulator | Requires backend reachability for immediate server incident creation; falls back to offline queue otherwise. |
| Chunked audio evidence recording | Records 30-second AAC `.m4a` clips with SHA-256 hashes and uploads them under immutable `chunk_index` keys. | untested | Uses a visible foreground service notification and triggers Android's system green microphone indicator while active. |
| Online real PIN & duress PIN cancel | Verifies student 4-digit PINs: real PIN closes the incident, while duress PIN shows a calm idle screen and marks the incident `DURESS_ACTIVE`. | tested on emulator | Requires prior login enrollment; wrong attempts are rate-limited on the server. |
| Offline SOS, cancel & duress queue | Queues SOS triggers, audio clips, and incident-scoped HMAC PIN proofs in SQLite without storing plaintext PINs, syncing automatically on reconnect. | untested | Requires opening or waking the app when offline (guest mode cannot attribute queue items without a prior user session); expired offline PIN bundles (>24h) require online re-enrollment. |
| SMS offline fallback launcher | Pre-fills an offline emergency SMS body containing Safe Haven proximity or honest GPS unavailable text. | untested | Opens the system SMS composer via `smsto:` rather than auto-sending silently in the background. |
| Guard alarm & lock-screen alerts | Receives high-priority `ASAP_SOS` FCM pushes via FID registration and displays full-screen lock-screen alerts with alarm audio. | tested on emulator | Requires Google Play Services on the device and full-screen intent permission on Android 14+. |
| Guard dispatch & card/banner sync | Displays active incidents, acknowledgment state, en-route transitions, and keeps Guard card/banner Safe Haven text consistent when GPS is unavailable. | untested | Guard incident receipt and Request Resolve ran on emulator, while the card/banner unavailable-GPS fix and multi-guard alerts to a second guard remain untested (`alerts to a second guard: untested`). |
| Guard resolve request workflow | Allows an acknowledging guard to request incident closure with an outcome and note while recording stays active. | tested on emulator | Guard builds older than migration `007` calling the removed direct resolve flow receive `410 Gone`. |
| Student confirmation prompt & reject | Prompts non-duress students via `/my-active` polling to confirm with PIN or tap "I still need help" to stay active and flag admin review. | tested on emulator | Live end-to-end delivery over push without active polling wait is tracked separately under Student Push Notifications. |
| Confirmation timeout escalation | Flags unanswered resolve requests as `needs_admin_review` after the deadline without auto-closing and alerts non-requesting guards/console. | tested on emulator | Timeout persistence across backend restarts on PostgreSQL (`007_guarded_resolve.sql`) is unit-tested; live alert receipt on a second guard phone is untested. |
| Duress confirmation masking | Masks the requesting guard's view to look like a normal resolution when a student enters their duress PIN while keeping the SOS active for admin/other guards. | tested on emulator | Masking applies to the resolve requester; the supervisor web console always sees active duress truth. |
| Admin web console supervision | Lists active, duress, and `needs_admin_review` incidents with prominent review banners, incident timelines, signed audio playback, and reason-required admin close. | tested on emulator | Browser Web Audio warning chimes and live multi-client concurrent supervision beyond emulator validation remain untested. |
| Immutable evidence triggers | Blocks updates or deletes to `incident_events` and `audio_evidence` rows (except controlled cleanup hooks) and rejects overwriting existing audio chunks (`409`). | untested | Live trigger behavior on hosted Supabase (beyond migration/unit checks and mock tests) has not been exercised manually. |
| App restart & reboot SOS recovery | Persists active SOS state (`active_sos_session`) before server reply, resumes active or covert recording at `next_chunk_index`, and tolerates expired tokens / `401` responses. | untested | Android prevents starting microphone/location foreground services silently from the background after reboot or force-stop; force-stopped apps do not run until opened manually, and Android keeps the green mic indicator and a neutral `"ASAP Campus Service — Active"` notification visible during covert recording. |
| Student push notifications | Registers student FIDs via `/api/v1/student/fcm-token` and wakes locked/backgrounded non-duress phones on `ASAP_RESOLVE_REQUEST` while handling silent `ASAP_SOS_CLOSED`. | untested | Requires valid Firebase configuration (`google-services.json`, backend credentials) and notification permission; suppressed completely during duress. |
| Dynamic student lock-screen gate | Allows `MainActivity` to appear over the lock screen only during an active non-duress SOS or a pending non-duress resolve confirmation. | untested | Requires Android API 27+ `setShowWhenLocked` / `setTurnScreenOn` (deprecated window flags on API 24–26). |
| Covert duress logout survival | Returns the UI to an identical LoginScreen (hiding offline queue counts) when logging out after duress while preserving covert token, queue, offline PIN verification, and recording until explicit close. | untested | Android hardware permits one active microphone capture stream at a time; if another user signs in on the same device and triggers a new SOS, the new login also takes over the single backend FCM token per device while covert audio uploads/polling continue via the saved covert token. |

## Planned Features

- **Status messages**: Real-time reassurance updates shown to the student while an active SOS awaits responders.
- **Auto-escalation**: Multi-stage escalation timers beyond the guard resolve-confirmation timeout.
- **Live GPS**: Continuous background coordinate streaming after the initial SOS trigger.
