# Whole-app verification scope

This map separates the properties with executable evidence from open
obligations. No application target has a proof of end-to-end correctness.
A model can prove one invariant and disprove another in the same component.
The [findings and evidence](README.md) give the bounds of each check.

## Application targets

The working tree reviewed on 2026-12-31 contains 306 Swift, C# and XAML
source files across the following roots. The counts include local changes
and exclude tests, generated output, package manifests and build scripts.
They measure the inventory only. Recount after adding or removing sources.

| Source root | Files | Boundary of current execution |
| --- | ---: | --- |
| [Mac core](../macos/JotCore/Sources) | 107 | XCTest in the shipping Swift package, including scripted dictations, temporary History stores and exclusive open across data-folder migration |
| [Mac app](../macos/App/Sources) | 26 | Debug build, [Dictionary actions and session receipts](dictation/README.md), [preference bindings and login approval](preferences/README.md), [Paste Last and Copy](repaste/README.md), isolated updater, [setup and Finder reopen](startup/README.md), optional shortcut wiring and [launch probes](ownership/README.md), compiled [sleep observer task](sleep/README.md), [History labels](history/README.md), [detail sheet save state](deletion/README.md), [offscreen playback controls and silent decoders](playback/README.md), [pill decisions](presentation/README.md) and [offscreen SwiftUI rendering](hud/README.md). OS permissions, displays and device events are simulated. |
| [Windows Core](../windows/src/WhisperJot.Core) | 107 | .NET 10 tests on macOS, including a simulated UI dispatcher, temporary History stores, [request destinations and split uploads](transcription/README.md), [local text cleanup](text/README.md) and [separate folder-lock processes](ownership/README.md) |
| [Windows platform](../windows/src/WhisperJot.Platform.Windows) | 24 | Portable build. The [live settings subscriber and Credential Manager read failure handler](preferences/README.md), [startup and recovery loop](reopen/README.md), [packet pump](mixing/README.md#windows-packet-flags), [capture](capture/README.md), [workstation](sleep/README.md), [runtime](runtime/README.md) and [typing and clipboard](typing/README.md) probes compile selected production methods without COM, native hooks, model loading or keyboard output. |
| [Windows app](../windows/src/WhisperJot.App) | 40 | Portable [General, Dictation, Privacy and Advanced handlers](preferences/README.md), [model picker](models/README.md), [launch and redirect probe](ownership/README.md), [History and Dictionary row probe](history/README.md), [Dictionary file handlers](portability/README.md), [History edit path](deletion/README.md), [Copy and search](repaste/README.md), [cached row actions](playback/README.md), [Delete All feedback](evidence/README.md), [pill handlers](presentation/README.md) and [timers and placement](hud/README.md) with control stubs. WinUI rendering and Windows execution remain open. |
| [Windows headless](../windows/src/WhisperJot.Headless) | 2 | [Entry-point probe](headless/README.md) with the production owner dispatcher and Core, simulated console and Windows services |

The targets also depend on [shared data](../shared), project settings,
package pins, optional native libraries, downloaded models, OS services
and vendor endpoints. Treat their behavior as assumptions wherever a
check uses a script or a test double.

The [Mac disk image check](../macos/scripts/verify-dmg.sh) validates the
image and its embedded package. The [package check](../macos/scripts/verify-pkg.sh)
checks Installer’s selection, destination, upgrade mode, identity and version
guards, quit request, platform requirements, payload signature and ticket.
These run separately from the whole-app suite. Real installation, quitting
a running copy and granting permissions on each supported OS remain manual.

## Mac 0.4 additions

The [release audit](../docs/design/macos-0.4/README.md) ties the
findings to the affected surfaces. Six more Core sources own History
actions, credential saves, service readiness, practice sessions, local
decoder scheduling and Parakeet window coverage.

- [Setup and shortcut ownership](startup/README.md) covers late grants,
  meter closure, accepted practice IDs and stale attempts. [HUD probes](hud/README.md)
  check inactive notices, scoped permissions and a persistent diagnosis.
  [Selection checks](selection/README.md) cover key/resource ordering,
  inactive providers, delayed replies and authentication repair.
- [Transcription checks](transcription/README.md) cover saved Azure
  resources, interrupted authorization, model identity, redacted errors
  and media refusals. [Local loading](runtime/README.md), [foreground
  priority](turn/README.md), [decoder coverage](watchdog/README.md) and
  [detector readiness](speech/README.md) cover off-network inference.
- [Screen terms](screen/README.md) include decorated and quoted assignments
  and checks of serialized hints. [Learning evidence](evidence/README.md)
  covers repeated observations. [Sleep and delivery](sleep/README.md)
  include already issued requests and delayed desktop actions.
- [Delivery recovery](durability/README.md), [confirmation and correction](deletion/README.md)
  and [retention](preferences/README.md) cover refused writes, process
  exits, migration, stale selections and orphaned uploads.

## Obligations by user action

| Action | Evidence so far | What still needs to be established |
| --- | --- | --- |
| Launch, migrate and configure | [Live settings and persistence](preferences/README.md) and [startup probes](startup/README.md) cover onboarding decisions, selected migrations, settings writes and update opt-in. [Instance selection and handoff](ownership/README.md) cover launch races and competing folder users. | Real shortcut and OS registration, process visibility, mixed-version launches, redirected links before subscription, packaged paths, interrupted writes, permission changes, credential access, other setting callbacks, native login registration and updater scheduling |
| Start, lock, stop or cancel | [Mac tap timers and stop races](lifecycle/README.md#proofs-and-replays), [Binding changes between taps](preferences/README.md#a-pending-tap-outlives-its-binding), [hotkey routing](README.md#hotkey-routing), [session transitions and Lean proofs](session/README.md), [retired callbacks, per-session submission and three-session schedules](dictation/README.md#session-ownership), [two-session handoff](README.md#two-sessions-sharing-a-coordinator), [three screen callbacks](screen/README.md#delayed-answers), [sleep and lock](sleep/README.md) and [cancel recovery](README.md#cancellation-followed-by-recovery) | Other schedules with three or more sessions, late callbacks, reentrant observers, real OS suspension, repeated absences, hook installation and real timer delivery |
| Record speech | [Mac packet order and conservation](reliability/README.md#what-is-proved), [Windows recovery, deadlines and resource ownership](reopen/README.md), [setup input switching, warm engines and watchdogs](watchdog/README.md), [mixing, conversion and packet flags](mixing/README.md), [capture](capture/README.md), [process-exit recovery and partial writes](durability/README.md), [live audio](README.md#live-audio-and-completion) and [energy decisions](speech/README.md) | Physical device switching, Windows driver and COM lifetime, real tap timing, prewarm during recording, arbitrary signal fidelity and converter drain, actual device and filesystem interruptions, stuck-input recovery, overlapping restarts and disk persistence before all transfers |
| Transcribe through a service | [Gemini and OpenRouter contract checks](transcription/README.md#gemini-and-openrouter), [Mac retry timing, hint fallback and partial replies](lifecycle/README.md#proofs-and-replays), [Mac provider isolation and retry budgets](reliability/README.md#what-is-proved), [Mac live selection through delivery](dictation/README.md#transcription-and-submission), [second attempts and retention](dictation/README.md#second-attempts-and-recording-retention), [Waits, cancellation and nested deadlines](timing/README.md), [six buffered cloud services](replies/README.md), [automatic service selection after metadata loss](reconciliation/README.md), [live dialects and fallback](README.md#live-audio-and-completion), [encoding and upload limits](encoding/README.md), [Gemini batch continuations](continuation/README.md), [nested retries and hints](hints/README.md), [second attempts](speech/README.md), [automatic provider choice](README.md#bounded-checks-on-the-implementations) | Other response shapes, actual transport delivery, requests with service-specific options, arbitrary codec inputs, real scheduler latency, transport behavior after cancellation, elapsed time across encoding, cleanup and segmented audio, reconnection, language policy on other services and across the full session |
| Choose and run an on-device model | [TinyASR downloads, decoder and dictation on Mac](transcription/README.md#tinyasr-on-apple-silicon), [Long recordings](audio/README.md), [speech scan](speech/README.md#implementation-checks), [model downloads and progress](downloads/README.md), [model files, imports and removal](models/README.md), [runtime and GPU decisions](runtime/README.md), selected sample conversions and [Windows picker and command choices](headless/README.md#dispatch-and-command-coverage) | Arbitrary files, changing sources, overlapping writes on actual filesystems, cancellation at publication and during activation, native device lifetime and ABI, driver faults, model output and inference fidelity |
| Clean up and learn words | [Mac Dictionary suppression after rejected hints](lifecycle/README.md#proofs-and-replays), [Mac evidence and Undo histories](reliability/README.md#what-is-proved), [Mac rule priority, phrase overlap and editor actions](dictation/README.md#dictionary), [vocabulary budgets and starred terms](dictation/README.md#vocabulary-limits), [Transcript alignment, credit stripping and the Windows validation gate](text/README.md), [Dictionary, learning and Undo](README.md#dictionary-edits-and-undo), [evidence accumulation](README.md#learning-evidence-and-notice-merging), [expiration, eviction and reset](evidence/README.md), [screen hints](screen/README.md) and [Dictionary file interchange](portability/README.md) | Arbitrary Unicode boundaries, model fidelity, rendered correction timing, native window reads and spell checking, clock rollback, concurrent evidence updates and edits, malformed files, real file pickers and persistence |
| Place or submit text | [Mac clipboard ownership and failed posts](lifecycle/README.md#proofs-and-replays), [Mac secure input and Return proofs](reliability/README.md#what-is-proved), [Clipboard races](README.md#clipboard-races), [insertion decisions](README.md#bounded-checks-on-the-implementations), [capture gaps](capture/README.md), [typing adapter](typing/README.md) and [manual paste](repaste/README.md) | Real platform focus and field identity across waits, clipboard ownership and restoration, delayed reads, partial OS input behavior, overlapping manual commands and secure-field transitions |
| Inspect, correct, retry or delete History | [Mac recovery, durable words and correction proofs](reliability/README.md#what-is-proved), [Mac edits after a refused write and recovery at delivery](durability/README.md#mac-delivery-and-relaunch), [Mac playback and cached Windows actions](playback/README.md), [reindexing, recovery and retention sweeps](reconciliation/README.md), [overlapping retention changes](preferences/README.md#an-old-sweep-can-delete-newer-audio), [reconnection](README.md#concurrent-reconnect), [retry durability](audio/README.md), [History actions and list updates](history/README.md), [Retry, fixes and deletion](deletion/README.md), [Copy and search](repaste/README.md) and [handoff](README.md#two-sessions-sharing-a-coordinator) | Competing database updates, retention during encoding and real device playback, recovery after partial metadata writes, service switches, filesystem and database failures during deletion, concurrent editors, Unicode search, native debounce timing, sheet lifetime and hardware interruptions |
| Understand state and act on notices | [Mac retry cues and refused saves](reliability/README.md#what-is-proved), [Mac setup priority, Stop, outcome and failure receipts](dictation/README.md#menu-and-pill), [Lean proofs for Stop, slow feedback and warning delivery](hud/README.md#lean-proofs), [Mac warning order across repeated recordings](hud/README.md#mac-warning-order), [Stop and processing feedback through live previews](hud/README.md#mac-processing-and-controls), [Undo labels](hud/README.md#mac-undo-labels), [recording clock and cancel cue](hud/README.md#mac-recording-clock), [correction deadlines, immediate delivery instructions and queued warnings](hud/README.md#correction-deadline-and-missing-words), [placement](hud/README.md#evidence-and-bounds), [listening indicators](README.md#bounded-checks-on-the-implementations), [delivery messages, cue decisions and background notices](presentation/README.md), [learning notices](README.md#learning-evidence-and-notice-merging), [Windows list synchronization](history/README.md#list-correspondence) and [onboarding](startup/README.md) | Equivalence to Swift for arbitrary histories, spoken accessibility output, actual focus and hit testing, superseding corrections, native scheduling and composition, overlapping foreground results, audible playback, reentrant list changes, navigation and window lifetime |
| Quit, restart or run headless | [Mac sleep and quit during stop](lifecycle/README.md#proofs-and-replays), [Mac process exits during transcription and insertion](durability/README.md#mac-delivery-and-relaunch), [quit and relaunch fixtures](README.md#bounded-checks-on-the-implementations) and [headless command, dispatch and shutdown checks](headless/README.md), plus [folder handoff during shutdown](ownership/README.md) | Graceful termination during OS input and cleanup, arbitrary mid-write crashes, native console signals, real hook timing, concurrent callbacks and platform shutdown |

A row remains open until the implementation, assumptions, negative controls
and unresolved counterexamples have been checked together. Native replays
bind specific examples to production code. They cannot establish that an
independent model accounts for every behavior of that code.
