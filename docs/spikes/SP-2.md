# SP-2 · Watch capture and delivery

The 2026-11-30 and 2026-12-01 sitting used a development-signed build on an Apple Watch Ultra 2 and iPhone 17 Pro, with watchOS 27.2, iOS 27.2, and Xcode 27.2. The [code-half note](../notes/SP-2.md) records the simulator and SDK checks. The spike app stays on `spike/watch-delivery`. The two rounds below use the phone's delivery CSVs and both devices' event logs. The owner supplied the observations of the controls, gestures, lock state, and app launches.

## Complication and recording intents

The complication opened the Watch app through `widgetURL` (`sp2://record?source=complication`) and started the recorder from the foreground app in all four trials. All four saved and reached the phone. One ended on a logged audio interruption. All four in-app button starts in round 1 and the one in round 2 also saved and reached the phone.

| Watch interval | Samples | Range (ms) | Median (ms) | p95 (ms) |
|---|---:|---:|---:|---:|
| Cold complication URL handler to first sample | 1 | 401–401 | 401 | 401 |
| Cold process start to first sample | 1 | 717–717 | 717 | 717 |
| Warm complication URL handler to first sample | 3 | 236–450 | 433 | 450 |
| Foreground recording intent trigger to first sample | 7 | 240–456 | 384 | 456 |

The cold trial, `AA4DDC8B`, handled the URL 316 ms into a fresh process. Warm trials `6EF4D391`, `74730FF0`, and `7DC00B2F` took 236, 433, and 450 ms. The internal intervals fit the 1.5 s cold and 700 ms warm budgets. The physical tap and the system's work before process start were outside the measurement. The owner did not film the tap. The table uses nearest-rank p95 throughout.

| Entry point | Result |
|---|---|
| Double Tap in the app, row 4 | Started and stopped the recorder with `handGestureShortcut(.primaryAction)` on the record button. |
| Double Tap in the Smart Stack, row 5 | Selected the card. The recorder did not start. |
| Smart Stack tap, foreground Control Center control, and foreground Siri, rows 5, 6, and 8 | Three Smart Stack taps, one control tap, and three Siri invocations ran `RecordIntent` in the active Watch app (`app-state=0`). All seven started `AVAudioEngine` and captured a first sample. Zero reached `record.stopped` or queued a completed recording. |
| Background Control Center control, row 6 | The control turned blue for about 2 s and returned to gray. The owner saw no microphone indicator and felt no haptic. Neither process logged `RecordInBackgroundIntent.perform()`. |
| Background Siri, row 8 | Siri recognized the request and refused it with a camera-related response. Neither process logged `RecordInBackgroundIntent.perform()`. |
| Ultra Action Button, rows 0 and 7 | Watch Settings offered neither SP-2 control for binding. There was no binding to try. |

Both recording intents used `allowedExecutionTargets = .main`. On the foreground path the recording began and then stopped almost immediately, according to the owner. The missing stops and fresh process at each next invocation are consistent with watchOS ending the process after `perform()` returned. The logs do not identify the system's termination reason. watchOS has no Live Activities to sustain the iPhone's intent-recording design. A plain foreground `AppIntent` or `OpenIntent` used only to hand off to the Watch app remains a device check for WP-19 PR 3.

## Recording with the wrist down

In row 11, `CB56B274` started from the app's record button and ended at `limit` after 1,800.584 s. It captured 1,800.400 s of audio. The Watch app was inactive for 1,699.373 s with the wrist down and screen off, during which it captured 1,699.200 s. The largest sample-time gap was 0.000 s at the recorded precision. The similarly started `AE9B0FEE` ran for 624.715 s and captured 624.600 s, with 594.985 s inactive, 595.000 s of audio counted while inactive, and a 0.000 s largest gap. The recorder counts whole buffers in the inactive audio total. Foreground-started recording continued through both wrist-down intervals.

The 30-minute file was 14,819,393 bytes. Attempt 1 ended in 1.267 s in the event log with `NSCocoaErrorDomain 4097` (`NSXPCConnectionInterrupted`). The outbox retained the file. Attempt 2 was queued about 24 minutes later and took 48.195 s to iPhone receipt across the two clocks, 48.576 s to sender completion, and 48.475 s to acknowledgement in the CSV. The Watch logged the acknowledgement 90 ms before `watch.finished` and 71 ms before the delegate logged its finish progress. The file passed its checksum and transcribed 4,110 words in 43.178 s. The shorter wrist-down file passed its checksum and transcribed 1,300 words in 17.760 s.

## File delivery and acknowledgement

Round 1 delivered 109 files and round 2 added one recording. Across both rounds the phone received 110 unique files totaling 210,124,184 bytes, with zero bad checksums and zero duplicates. The Watch logged 111 attempts, including the failed first send of the 30-minute recording. The phone received every queued generated sequence in order within its run. In `7A8ABC31` the phone's callback counter reset between sequences 2 and 3. The JSONL receipt sequence was still 1 through 5. The final 15 MB run advertised five files but logged only one send. Its other four sequences have no send or receipt in the sitting logs.

Cells show min / median / p95 / max in seconds. Receipt uses the two device clocks. Sender completion (`didFinish`) and acknowledgement use the Watch clock. The table uses the CSV timing of each delivered attempt. The last column counts 30 s watchdog readings and finish errors from the Watch log, including the failed attempt.

| Run | Delivered / queued | Queue to receipt | Queue to completion | Queue to ack | Stalls / errors |
|---|---:|---:|---:|---:|---:|
| Nearby, sequential 250 KB, `7868BF3A` | 30/30 | 0.706 / 0.8245 / 1.311 / 1.567 | 0.777 / 0.911 / 1.396 / 1.640 | 0.823 / 0.9525 / 1.443 / 1.676 | 0 / 0 |
| Airplane Mode, 250 KB, `4C72A91F` | 30/30 | 299.180 / 306.4655 / 311.238 / 311.367 | 299.348 / 306.5475 / 311.294 / 311.454 | 299.293 / 306.585 / 311.318 / 311.493 | 30 / 0 |
| Airplane Mode, 250 KB, `2D3D26A5` | 30/30 | 311.440 / 312.901 / 314.089 / 314.126 | 311.484 / 312.873 / 314.123 / 314.164 | 311.507 / 312.9855 / 314.145 / 314.191 | 30 / 0 |
| 15 MB burst, `7A8ABC31` | 5/5 | 47.476 / 201.883 / 208.560 / 208.560 | 60.614 / 138.365 / 203.028 / 203.028 | 60.620 / 202.019 / 208.662 / 208.662 | 3 / 0 |
| 15 MB burst, `10D4074B` | 5/5 | 239.046 / 307.309 / 364.508 / 364.508 | 239.108 / 307.366 / 364.571 / 364.571 | 239.163 / 307.441 / 364.612 / 364.612 | 5 / 0 |
| 15 MB burst, `78E8A1F7` | 1/1 | 404.266 / 404.266 / 404.266 / 404.266 | 404.356 / 404.356 / 404.356 / 404.356 | 404.435 / 404.435 / 404.435 / 404.435 | 1 / 0 |
| Recordings, both rounds | 9/9 | 1.566 / 48.195 / 3588.645 / 3588.645 | 0.750 / 2.133 / 304.904 / 304.904 | 1.710 / 48.475 / 3599.796 / 3599.796 | 1 / 1 |

| Recording | Duration (s) | Bytes | Queue to receipt (s) | Queue to completion (s) | Queue to ack (s) | Transcribe (s) | Stop to transcript (s) |
|---|---:|---:|---:|---:|---:|---:|---:|
| `9A05FCC0` | 4.281 | 93,919 | 216.272 | 0.750 | 235.092 | 0.634 | 216.976 |
| `74730FF0` | 114.468 | 959,594 | 6.307 | 6.421 | 6.470 | 3.985 | 10.340 |
| `AA4DDC8B` | 32.372 | 322,931 | 1.702 | 1.757 | 1.819 | 1.487 | 3.226 |
| `6EF4D391` | 37.833 | 369,066 | 1.924 | 2.133 | 2.194 | 1.334 | 3.292 |
| `185E8880` | 14.538 | 179,542 | 1.566 | 1.678 | 1.710 | 0.557 | 2.154 |
| `7DC00B2F` | 49.080 | 451,954 | 304.791 | 304.904 | 304.943 | 2.239 | 307.065 |
| `AE9B0FEE` | 624.715 | 5,120,604 | 3588.645 | 14.969 | 3599.796 | 17.760 | 3606.473 |
| `CB56B274`, attempt 2 | 1800.584 | 14,819,393 | 48.195 | 48.576 | 48.475 | 43.178 | 1537.919 |
| `837ED18D` | 31.018 | 307,181 | 279.692 | 1.902 | 280.042 | 1.347 | 281.119 |

All 60 files queued during the Airplane Mode exercise crossed the spike's 30 s watchdog once. The Watch logged `isReachable=true` at those polls, so the flag alone did not establish that files were flowing. After Airplane Mode was off and the iPhone app was open, the 60 receipts spanned 22.174 s, about 0.37 s per file once delivery began. They resumed without a Bluetooth toggle. The sitting measured the watchdog and recovery, with cancellation and requeue disabled for the observed stalls. The 15 MB transfers show why a production timeout must leave room for large files that end successfully.

All 70 stall readings showed progress at 0/100. At finish the 110 successes read 100/100 and the XPC failure read 0/100. The spike recorded no intermediate progress value. Use elapsed time for the stall rule. The Watch ran four connectivity background tasks. The two in round 1 ended after 0.259 s and 0.004 s. The two in round 2 ended after 0.535 s and 0.002 s. Both rounds began one task with content pending and ended both with none.

A nil-error `didFinish` can precede phone receipt by minutes. On the Watch clock, acknowledgement followed completion by 278.140 s in `837ED18D`, 3,584.827 s in `AE9B0FEE`, and 234.342 s in `9A05FCC0`. In `7A8ABC31`, sequences 3 and 4 completed 138.365 and 171.186 s after queueing. Their queue-to-receipt times were 208.560 and 201.883 s across the two clocks, with both receipts at relaunch. The Watch log also puts five acknowledgements ahead of `watch.finished`, including the 90 ms lead in the 30-minute case. The outbox can settle on a verified acknowledgement in either callback order.

## Locked iPhone and transcription

For the clean row 10 repeat, the owner swiped the iPhone app away and locked the phone. The Watch stopped `837ED18D` at 18:41 local time and reported completion 1.902 s after queueing, with zero stalls. The app stayed terminated while the phone was locked. At 18:45 the owner opened the app. It went through `inactive` to `active`, receiving the file at 0.133 s process uptime. The 279.692 s queue-to-receipt interval includes the wait for that manual launch. The receipt-to-ack estimate was 350 ms across clocks. Transcription started during activation, finished in 1.347 s with 35 words and no expiry or error, and took 281.119 s from Watch stop across the two clocks. This clean repeat logged one recording and no 30-file batch.

Across both rounds there were 105 receipts while active, five while inactive on launch or resume, and zero while in the background. The suspended app received `AE9B0FEE` on resume about an hour after queueing. The three round 1 expiration intervals in the CSV were 679.545, 469.233, and 328.105 s, measured from grants started during foreground transitions with `backgroundTimeRemaining` reading `DBL_MAX`. Round 2 also started a grant during foreground launch and recorded no expiry. Those intervals include time in the foreground. In the clean locked test the transfer yielded zero observed background execution before the owner opened Knot, so there was no locked background window in which to transcribe. All nine recordings transcribed after receipt, with zero logged transcription errors or expiries.

## Device installation

1. Use pinned Xcode 27.2 and XcodeGen 2.47.0. Enable Developer Mode on both paired devices. Give `KNOT_LOCAL_CONFIG` the local team signing configuration linked at `.build/config/Local.xcconfig`. If the Watch has yet to be registered for development signing, build the `SP2-watchOS` scheme once for its Watch destination with provisioning and device registration allowed.
2. On the spike branch, generate the project and build the Debug `SP2-iOS` scheme with `-destination "generic/platform=iOS" -allowProvisioningUpdates` and the local config. The spike's `Spikes/SP-2/build.sh device` runs this step and checks team signing. Its product is `SP2.app` with `Watch/SP2.app` inside.
3. Unlock both devices. Get their identifiers from `xcrun devicectl list devices` and set `SP2_PHONE` and `SP2_WATCH` when running the spike script. It runs `xcrun devicectl device install app --device "$SP2_PHONE" "$app"` first, then `xcrun devicectl device install app --device "$SP2_WATCH" "$app/Watch/SP2.app"`, where `app` is the built iPhone app. A locked install failed with `CoreDeviceError 10003`.
4. Check for an activated, paired session and **watch app yes**, then verify a recording reaches the phone. Installing the iPhone app after the Watch app changed the session to **watch app no**. Reinstall the embedded app on the Watch or tap **Install** in the iPhone's Watch app to recover.

## Changes this asks of the architecture

- [Architecture §5](../architecture.md#5-ports) and [§12](../architecture.md#12-watch-link). Map `NSCocoaErrorDomain 4097` and unclassified transport failures to a retryable delivery attempt. Retain the file through failures and sender completion. Accept a verified acknowledgement even if `didFinish` is still pending. Test both callback orders and preserve idempotent ingest by capture ID. Keep the time-based stall rule for activated, reachable sessions and set its threshold with large-file hardware runs. Continue to adopt outstanding transfers before retry and drain pending content on Watch connectivity refresh.
- [Architecture §13](../architecture.md#13-processes-and-extensions) and [§14](../architecture.md#14-intents-and-system-surfaces). Keep recording in the foreground Watch app. Define a handoff from the complication to the app's recorder. The spike used a recording URL, so reconcile the trusted complication handoff with §14's navigation-only URL rule before shipping. Keep widgets and controls free of recorder and storage code. Record the observed failure of the Watch recording intents and keep a plain foreground intent as a device check for Control Center, Siri, and Shortcuts. Reflect the confirmed entry points and the Action Button and Smart Stack limits in [product spec §6](../product-spec.md#6-entry-points). Surface or scope decisions go to the owner.
- [Architecture §20](../architecture.md#20-platform-facts). Mark foreground-started wrist-down recording as measured on 27.2 hardware. Record the unreplicated Bluetooth-toggle stall, the XPC failure and explicit retry, the progress readings, the callback order, and the locked-phone delivery result. Retain the simulator findings with their simulator labels.
- [Product spec §14](../product-spec.md#14-speed-and-durability-targets) and the [M3 checklist](../checklists/M3.md). State the active-phone condition for the 60 s target. Give the locked, terminated case its own expectation of delivery on next open. Bring the system-entry rows into line with the owner's ruling.
- [Device install script](../../scripts/install.sh). Carry forward the iPhone-first and embedded-Watch-second installation order, the unlocked-device requirement, and the companion installation check.

## SDK declarations read

The code half and report used the pinned iOS and watchOS 27.2 SDKs through `scripts/sdk-path.sh`.

- WatchConnectivity. `WCSession.h`, `WCSessionFile.h`, `WCSessionUserInfoTransfer.h`, and `WCError.h`. The declarations cover activation, reachability, `hasContentPending`, `transferFile`, `outstandingFileTransfers`, file progress and cancellation, the finish and receive delegates, `transferUserInfo`, `receivedApplicationContext`, and `WCErrorCode`.
- App Intents. `AudioRecordingIntent` is available on watchOS 11. `AppIntent.supportedModes` and `IntentModes` include `.background` and `.foreground(.immediate)` from watchOS 26. `AppIntent.allowedExecutionTargets` is available from watchOS 27. The SDK also declares `OpenIntent`.
- WidgetKit and SwiftUI. `ControlWidgetButton` accepts an `AppIntent` from watchOS 26. The declarations also cover `widgetURL`, `handGestureShortcut(.primaryAction)`, and `BackgroundTask.watchConnectivity`.
- AVFAudio and Foundation. `AVAudioEngine.inputNode` and `start()`, `AVAudioNode.installAudioTap(onBus:bufferSize:format:tapProvider:)`, `AVAudioSession` with the record category and activation, and `NSXPCConnectionInterrupted` in `FoundationErrors.h`.
- Speech. `SpeechTranscriber` with its file transcription preset, `SpeechAnalyzer`, and `AssetInventory.assetInstallationRequest(supporting:)`. The SDK marks `SpeechTranscriber` unavailable on watchOS.

## Gate G3 and M3

With the nearby phone unlocked and Knot active, the two 32–38 s recordings reached it in 1.702–1.924 s from queueing and transcribed in 1.334–1.487 s. Stop to transcript was 3.226–3.292 s. Keep the 60 s estimate for a 30 s Watch recording **with the nearby iPhone unlocked and Knot awake and active**. The clean locked trial waited for the owner to open Knot, then finished about 1.5 s after process start. If Knot is closed or suspended, the estimate applies after the app is opened, with about 2 s allowed for a short recording once delivery can run. The stopwatch from Watch stop includes the wait for that open.

M3 measures the active-phone target and repeats the locked, terminated case for delivery and transcription on open. The owner confirmed Gate G3 on 2026-12-01, keeping external complication tap-to-live timing for WP-42 and the plain foreground intent hardware check for WP-19 PR 3. WP-42 still needs at least 20 measurements per speed target. [SP-2 brief](../plan/SP-2.md) · [M3 checklist](../checklists/M3.md) · [Speed targets](../product-spec.md#14-speed-and-durability-targets)

## Decision for WP-17 PR 2, WP-19 PR 3, and WP-32 PR 2

- [WP-17 PR 2](../plan/WP-17.md#pr-2). Use `transferFile` with the durable Watch outbox and the phone's explicit acknowledgement after verified, durable receipt. Retry the interrupted XPC transfer and reconcile outstanding attempts. Use a time-based stall rule while activated and reachable. Make foreground phone delivery and resume work before relying on any background wake.
- [WP-19 PR 3](../plan/WP-19.md#pr-3). Use a foreground handoff to the Watch app, which starts its recorder once active. Exclude `AudioRecordingIntent` from the Watch recording path. If Control Center, Siri, or Shortcuts should launch it, check `OpenIntent` or a plain foreground `AppIntent` without `AudioRecordingIntent` on hardware before treating that entry as working. Keep the background control and background Siri paths out of the recording design on 27.2.
- [WP-32 PR 2](../plan/WP-32.md#pr-2). Build the measured complication-to-app flow and the in-app record control with Double Tap to start and stop. Keep the outbox waiting and failed counts visible. Bring the unbindable Ultra control and the Smart Stack gesture result to the owner before changing those promises.
