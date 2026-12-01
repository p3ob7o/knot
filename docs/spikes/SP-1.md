# SP-1 · Recording from a locked iPhone

The 2026-12-01 sitting used a development-signed build on iPhone 17 Pro with iOS 27.2, built with Xcode 27.2. The Action Button started recording without Face ID with the phone locked and the app terminated. The Lock Screen and Control Center controls also started recordings while locked, with the app process already running. The [code-half note](../notes/SP-1.md) records the SDK and packaging checks. The spike app stays on `spike/locked-recording`.

## Recording starts and latency

The first foreground attempt failed with `NSOSStatusErrorDomain#-50` (`paramErr`). The `.spokenAudio` mode is invalid with `.record`. Changing to `.record` with `.default` fixed row 1. In row 2 the session still failed in the background with `NSOSStatusErrorDomain#560557684` (`!int`, `AVAudioSession.ErrorCode.cannotInterruptOthers`). It failed with iOS Screen Recording on and again with Screen Recording off and no other audio playing. With `.playAndRecord`, `.default`, and `[.mixWithOthers]`, every normal start in rows 2–9 and the post-unlock start in row 12 worked.

The matrix pairs the owner's checklist with the 305-event export. Row 1 and the failed audio-session attempts preceded that export. The timing columns use the spike's `recorder.first-buffer` event, timed at the first buffer write. Process timing is shown for a new process. A dash means the interval does not apply or there was no measurement.

| Row | iPhone and app at entry | Trigger | Process start to first buffer (ms) | `perform()` to first buffer (ms) | Result |
|---|---|---|---:|---:|---|
| 1 | Unlocked, foreground | In-app microphone | — | — | Recorded after the mode fix. Transcription 237 ms, cleanup 1,708 ms. Compact digit formatting gave two words and 13 cleaned characters. |
| 2 | Unlocked, background | Action Button | — | 376 | Recorded after the category change. The second press stopped it. |
| 3 | Locked, terminated | Action Button | 444 | 333 | Recorded without Face ID. The log shows a toggle stop. |
| 4 | Locked, background | Lock Screen Toggle | — | 333 | Recorded without Face ID. The Live Activity's Stop control stopped it in the app process. The start reused row 3's process. |
| 5 | Locked, background | Control Center Probe, then Press | — | 330 | Probe ran in the widget extension. Press started and stopped the recording in the app. |
| 6 | Locked, terminated | Action Button | 429 | 337 | Saved 12.4 s of audio. The continued-processing submission was refused. |
| 7 | Locked, terminated | Action Button | 425 | 330 | Saved 10.8 s of audio. The UIKit background grant covered processing. |
| 8 | Locked, terminated | Action Button twice quickly | 431 | 333 | The owner saw the second press ignored. There is no separate intent event for it. The log shows one 16.4 s recording and one Live Activity. |
| 9 | Unlocked, background, then force-quit and locked | Action Button before and after the force quit | — / 441 | 326 / 322 | Relaunch recovered a 1,136,896-byte orphan, ended one dead Live Activity, cleared the stale state, and started a new recording. |
| 10 | Locked, background on first attempt and terminated on retry | Action Button, Live Activities off | — | — | Neither attempt captured audio. Each left a 4,096-byte header with no recorded frames. |
| 11 | Locked, terminated | Action Button, microphone denied | — | — | Returned the microphone denial without a file or Live Activity. |
| 12 | Restarted, before first unlock, then after first unlock | Action Button | — / 1,017 | — / 389 | iOS required the passcode. The pre-unlock press left no event. A fresh press after first unlock saved 9.7 s of audio. |

Physical press to first captured sample was unmeasured. iOS stopped Screen Recording on lock, and the sitting supplied no synchronized press timestamp for either row 2 or row 3. The iPhone intent supplied no `IntentSystemContext.preciseTimestamp`. The logged interval starts at process launch or at entry to `perform()` and ends at first-buffer delivery and write. It excludes the OS dispatch before launch and includes buffer accumulation and writing. The ordinary locked process launches took 425–444 ms on that measure. The first launch after reboot and unlock took 1,017 ms. Keep the 1 s Action Button target open for WP-42 and time the physical press and first sample separately from the visible indicator. [Product spec §14](../product-spec.md#14-speed-and-durability-targets)

## Intent delivery, recording state and file protection

Both app and widget metadata contain `ToggleRecordingIntent` and `StopRecordingIntent`, as recorded in the code half. Both ran in the app with `allowedExecutionTargets = [.main]`. The unpinned `PressRecordingIntent`, which adopts `AudioRecordingIntent` and `LiveActivityIntent`, also ran in the app and found the live host. The unpinned plain `ProbeIntent` ran in the widget extension. Keep both recording intents in both targets and pin their execution to the app. The sitting exercised that packaging. It did not remove an intent from either target or deliberately end the Live Activity mid-recording to check the system's stop rule.

Every successful background start created the Live Activity before the recorder started and kept it through stop or process death. The two attempts without an activity in row 10 reported an engine start but delivered no buffer. Keep Apple's requirement that an intent-started background recording has an activity for its whole length.

The toggle control passes a Boolean through `SetValueIntent`. On ordinary presses the logged value was `true` when idle and `false` when recording. After row 9's recovery it passed `shownValue=false` even though the recorder was idle. Use the recorder phase to decide whether to start, stop, or ignore a press.

Class C (`completeUntilFirstUserAuthentication`, logged as `NSFileProtectionCompleteUntilFirstUserAuthentication`) worked on the post-first-unlock starts, including locked launches, and the app-group state was readable on those launches. Keep Class C for iOS writes. The short probe also reported success for the other classes at the sampled times. The sitting exercised Class C on the recording path. The system blocked the pre-first-unlock press before the app could test file protection or read the defaults. [Architecture §7](../architecture.md#7-storage)

## Work after stop

| Runner | Rows | Transcription (ms) | On-device cleanup (ms) | Total runner time (ms) |
|---|---|---:|---:|---:|
| `LongRunningIntent.performBackgroundTask` | 2, 3, 4, 5, 8, 12 | 226, 412, 196, 331, 285, 316 | 1,639, 1,243, 895, 960, 899, 2,932 | 1,925, 1,668, 1,103, 1,310, 1,201, 3,280 |
| `LongRunningIntent.performBackgroundTask` | 9, new recording | 252 | Skipped, zero words | 270 |
| `BGContinuedProcessingTask` | 6 | — | — | Refused |
| `UIApplication.beginBackgroundTask` | 7 | 387 | 1,163 | 1,559 |

Row 6 registered successfully (`ok=true`). `submitTaskRequest` then returned `BGTaskSchedulerErrorDomain#1` (`unavailable`) from the locked background stop. The recording reached **Saved**. There was no system continued-processing banner and neither processing step ran. Row 7 logged a valid UIKit grant and `bgRemaining=unlimited`. That value gives no guarantee of future grants or of their duration. The short recordings show that speech and cleanup can complete in background time. A long recording across several runs is an M2 check.

## Feedback at each entry

| Entry state | Feedback and behavior to build |
|---|---|
| Unlocked, in the app | Show the in-app recording state once audio is live. Stop in the app and acknowledge **Saved** after the durable write. |
| Unlocked in the background, or locked after first unlock, with microphone access and Live Activities on | Start without opening Knot. Show the Live Activity timer and Stop. A deliberate later toggle stops the recording. Acknowledge **Saved** after the durable write, even if processing has to wait. |
| Live Activities off | Explain that Knot needs to open to record. Require authentication on the locked path and use a confirmed foreground continuation. Use `needsToContinueInForegroundError`, `continueInForeground` with `alwaysConfirm: true`, or an explicit open-app flow. Wait for `UIApplication.shared.applicationState == .active` and recheck permissions before starting without an activity. If opening is refused or cancelled, report that recording did not start. |
| Microphone denied | Open Knot through the confirmed foreground flow and explain how to enable the microphone in Settings. Report the typed denial and leave the recorder idle. |
| Microphone undetermined | Open Knot, wait until active, and ask for microphone permission. Start only after a grant. On denial, explain the Settings path. This is the proposed flow. The sitting exercised denial. |
| Restarted, before first unlock | Let iOS request the passcode. After first unlock, a fresh press can start and show the normal recording state. |
| Force quit during recording | On the next press, recover any saved audio, end the dead activity, and clear stale state. Start a new recording and show its own timer. |
| Rapid double press on launch | Ignore a press during the start or stop transition. Keep one recording and one Live Activity. Keep Stop available once recording is live. |

In row 10 `continueInForeground(alwaysConfirm: false)` returned successfully after 124 ms on the first attempt while the phone stayed locked. The spike then called `startInForeground` and marked the engine started. Both attempts ended without a first buffer, leaving the two header-only orphans. The preflight flag `foreground=true` came from the requested path. Check actual app activation before touching the recorder. Row 11 logged the same continuation grant and then refused the start at preflight because the microphone was still denied. Confirmed foreground handoff and permission UI need a device check in WP-19.

## Install on the iPhone and Watch

Use the Xcode 27.2 build pinned in [.xcode-version](../../.xcode-version) and XcodeGen 2.47.0. Set `KNOT_LOCAL_CONFIG` to an out-of-repository `Local.xcconfig` with `KNOT_SIGNING = team` and `DEVELOPMENT_TEAM = <team>`. From the spike worktree, link it through `.build/config/Local.xcconfig` with `scripts/bootstrap.sh`.

1. Unlock the iPhone. On `spike/locked-recording`, run `Spikes/SP-1/build.sh device <iPhone UDID>`. It builds and signs with `xcodebuild -destination "generic/platform=iOS" -allowProvisioningUpdates build` and installs with `xcrun devicectl device install app --device <iPhone UDID> <SP1.app>`.
2. For the Watch, use the SP-2 build from the shared sitting. Build the iOS app with its embedded Watch app. Unlock both the iPhone and Apple Watch Ultra 2. A locked install failed with `CoreDeviceError 10003`.
3. Install the iPhone's `SP2.app` first using `xcrun devicectl device install app --device <iPhone UDID> <SP2.app>`. Then run `xcrun devicectl device install app --device <Watch UDID> <SP2.app>/Watch/SP2.app`.
4. Check `isWatchAppInstalled` after both installs. Installing the phone app last cleared the flag. Install the Watch app again through `devicectl` or the iPhone's Watch app to restore it. SP-1 and SP-2 share the development bundle ID `com.p3ob7o.knot.dev`. Installing SP-1 over SP-2 on the phone removes SP-2's Watch app.

Carry the phone-first order and the paired-install check into [scripts/install.sh](../../scripts/install.sh).

## Changes this asks of the architecture

- [Architecture §5](../architecture.md#5-ports). Resolve the pending background runner choice. Pass an intent-scoped runner into the drain for that capture, with progress and cancellation. Give the app a UIKit grace runner for non-intent stops or foreground work moving to the background. Persist before processing. Defer on expired or refused time and resume the saved work on the next eligible run.
- [Architecture §7](../architecture.md#7-storage). Mark Class C as confirmed on iPhone after first unlock. Document the system passcode gate before first unlock.
- [Architecture §8](../architecture.md#8-recording). Specify the mixable `.playAndRecord` session with `.default` for iOS intent starts. WP-12 needs a follow-up because [MicrophoneInput.swift](../../Packages/KnotKit/Sources/KnotAudio/Input/MicrophoneInput.swift) on main uses `.record` with `.default` and no options, the combination that failed in row 2. Keep the recorder phase authoritative. Recover prior-launch audio and treat a header with zero frames as empty.
- [Architecture §13](../architecture.md#13-processes-and-extensions). Record the app-versus-widget result. Keep launch recovery, stale activity cleanup, and control reloads in the app. The widget reads one app-group snapshot and displays it.
- [Architecture §14](../architecture.md#14-intents-and-system-surfaces). Add `SetValueIntent` to ToggleRecording and `LongRunningIntent` and `CancellableIntent` to both recording intents. Keep app-only execution and dual-target metadata. Record the observed toggle value and stale-value case. Require actual foreground activation and permission checks on fallback. Keep the Live Activity through the recording. Reflect the confirmed locked starts and fallback feedback in [product spec §6](../product-spec.md#6-entry-points).
- [Architecture §20](../architecture.md#20-platform-facts). Replace the unconfirmed locked-start entry with the Action Button cold launch and the Lock Screen and Control Center results in an existing process. Record the audio-session errors, execution targets, foreground continuation result, file protection and first-unlock boundary, and the three background runner outcomes.
- [Product spec §14](../product-spec.md#14-speed-and-durability-targets). Keep the 1 s physical press-to-first-sample target. For locked runs use an external timing method that survives lock and record first-buffer and indicator latency separately. Measure ordinary relaunches and the first launch after reboot separately. WP-42 still needs the spec's 20 runs per target.

## SDK declarations read

The [code-half note](../notes/SP-1.md#declarations-and-pages-read) lists the iPhoneOS 27.2 SDK declarations read through `scripts/sdk-path.sh` in Xcode 27.2. The sitting and the decisions above use these declarations.

- App Intents. `AudioRecordingIntent`, `LiveActivityIntent`, `SetValueIntent`, `IntentExecutionTargets`, `allowedExecutionTargets`, `authenticationPolicy`, `IntentModes`, `IntentSystemContext`, `continueInForeground(_:alwaysConfirm:)`, `needsToContinueInForegroundError(_:alwaysConfirm:)`, `LongRunningIntent.performBackgroundTask`, `LongRunningTaskOptions`, `ProgressReportingIntent`, `CancellableIntent`, `IntentCancellationReason`, `AppDependencyManager`, and `AppDependency`.
- ActivityKit and WidgetKit. `ActivityAttributes`, `Activity.request`, `update`, `end`, `activities`, `ActivityContent`, `ActivityUIDismissalPolicy`, `ActivityAuthorizationInfo`, `ActivityAuthorizationError`, `ControlWidgetToggle`, `ControlWidgetButton`, `StaticControlConfiguration`, `ControlValueProvider`, and `ControlCenter`.
- BackgroundTasks and UIKit. `BGContinuedProcessingTaskRequest`, `BGContinuedProcessingTask`, `BGTaskScheduler.register`, `submitTaskRequest`, `BGTaskSchedulerErrorCode`, `UIApplication.beginBackgroundTask`, and `UIApplication.applicationState`.
- AVFAudio. `AVAudioSession.setCategory`, `setActive`, `AVAudioSession.Category.playAndRecord`, `AVAudioSession.CategoryOptions.mixWithOthers`, `AVAudioSession.ErrorCode.cannotInterruptOthers`, `AVAudioApplication.recordPermission`, `AVAudioNode.installAudioTap`, `AVReadOnlyAudioPCMBuffer`, and `AVAudioFile.write(from:)`.
- Foundation. `NSFileProtectionCompleteUntilFirstUserAuthentication`.
- Speech and Foundation Models. `SpeechAnalyzer`, `SpeechTranscriber`, `AssetInventory`, `AssetInstallationRequest`, `SystemLanguageModel.Availability`, and `LanguageModelSession`.

## Gate G3 and M2

Gate G3 requires the owner's confirmation of the decision below and the report's merge. For M2, check a lock-screen control from a terminated app, the confirmed foreground permission flows, and a long recording that finishes across background runs. The sitting measured short recordings on one iPhone and leaves physical press timing to WP-42.

## Decision for WP-15 PR 2, WP-19 PR 2, and WP-31 PR 1

- [WP-15 PR 2](../plan/WP-15.md). Use `LongRunningIntent.performBackgroundTask` for intent-driven stops and await the capture's work inside `perform()`, with progress and cancellation. Use `UIApplication.beginBackgroundTask` for short grace on non-intent stops or a foreground transition. Save before processing and yield unfinished work for a future drain. The locked-stop refusal rules out `BGContinuedProcessingTask` for that path.
- [WP-19 PR 2](../plan/WP-19.md). Keep the recording intents in both targets and run them in the app. Drive the toggle from recorder phase, allow normal locked starts after first unlock, and require an active foreground app for the Live Activities and permission fallbacks. [WP-12](../plan/WP-12.md) must supply the mixable iOS audio session for these starts.
- [WP-31 PR 1](../plan/WP-31.md). Use the same start and stop behavior for the Action Button and controls, with a Live Activity for the entire background recording. Give **Saved** feedback after the durable stop and show the foreground fallback when a background start is unavailable.
