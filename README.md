# AudioNexus

AudioNexus is a Swift 6 package for reusable, privacy-oriented audio foundations
in Apple-platform applications. It captures microphone audio, normalizes it to
transcription-ready PCM, safely stages temporary WAV recordings, defines a
local-transcription boundary, and manages integrity-checked model files.

The package is intentionally not a complete transcription or meeting-notes
product. It includes local Parakeet transcription through the optional
`AudioNexusParakeet` product. It does not include Whisper inference, RNNoise,
ScreenCaptureKit system-audio capture, speech synthesis, transcript storage, or
application UI.

## Platform support

- Apple Silicon (arm64) hosts and devices
- macOS 27 or later
- iOS 27 or later
- Swift 6 with the current stable Xcode

The declared package deployment targets are macOS 27 and iOS 27. Apple
frameworks used by capture (`AVFoundation`/`AVFAudio`) make the capture product
Apple-only. Device and current-Xcode verification is still outstanding; see
[Verification](#verification).

## Products and architecture

The products form one-way dependency layers:

```text
AudioNexusCore
    ↑              ↑
AudioNexusCapture  AudioNexusTranscription
                       ↑
                   AudioNexusParakeet ──► FluidAudio (third-party)
```

- **`AudioNexusCore`** — platform-neutral `AudioPCMFormat` and `AudioFrame`
  values. The canonical transcription format is little-endian signed 16-bit,
  16 kHz, mono PCM.
- **`AudioNexusCapture`** — microphone permission, `AVAudioEngine` capture,
  format conversion, ordered frame events, interruption/route events, and
  temporary PCM WAV recording.
- **`AudioNexusTranscription`** — language/request/result types,
  `SpeechTranscribing`, and verified model storage for single files and
  model directories. It provides no inference implementation.
- **`AudioNexusParakeet`** — `ParakeetTranscriber`, a `SpeechTranscribing`
  implementation that runs NVIDIA Parakeet TDT v3 (int8, Core ML) through
  [FluidAudio](https://github.com/FluidInference/FluidAudio), plus
  `ParakeetModelProvisioner` for an explicit model download.

Capture and transcription are separate products so a host links only what it
uses. `AudioNexusParakeet` is the only product with a third-party dependency
(FluidAudio, `from: "0.18.5"`). Hosts that do not link it get no third-party
code.

## Parakeet transcription

```swift
import AudioNexusParakeet
import AudioNexusTranscription

let store = try TranscriptionModelStore()
let parakeet = try ParakeetModel.tdtV3Descriptor()   // pinned tree hash + size

// Explicit, host-initiated download into a staging folder (only network path).
// Returns <staging>/parakeet-tdt-0.6b-v3.
let staging = FileManager.default.temporaryDirectory.appending(path: "parakeet-staging")
let downloaded = try await ParakeetModelProvisioner.downloadParakeetTDTv3Models(to: staging)

// Verify against the pin and install atomically.
let modelsURL = try await store.installModelDirectory(parakeet, from: downloaded)

let transcriber = try await ParakeetTranscriber(modelsDirectoryURL: modelsURL)
let result = try await transcriber.transcribe(
    TranscriptionRequest(audioFileURL: recording.url)
)
```

- `ParakeetTranscriber` sets FluidAudio's `ModelHub.offlineMode = true` and
  never downloads anything. Missing models throw
  `TranscriptionError.modelUnavailable`.
- FluidAudio finds the models only in a folder named exactly
  `parakeet-tdt-0.6b-v3` (`ParakeetModel.directoryName`). The pinned
  descriptor installs under that name, and the transcriber rejects any other
  folder name.
- `ParakeetModel.tdtV3TreeSHA256` pins FluidAudio's int8 v3 download
  (23 files, 483,257,242 bytes). Two separate downloads gave the same hash.
  If FluidAudio publishes a new model revision, installation fails with
  `checksumMismatch` until the pin is updated.
- The first `ParakeetTranscriber` creation after an install compiles the Core
  ML models for the Neural Engine. That took about 12 s on an M5 Pro, and
  later loads take about 0.2 s. Warm the model once after installing it, and
  show progress while it compiles.
- Parakeet TDT v3 covers 25 European languages, including English, Spanish
  and Italian. It does **not** report a detected language. Because of this,
  `TranscriptionResult.detectedLanguage` is optional: a `.fixed` request
  returns that language, and an automatic request returns `nil`.
- Segments are grouped from word timings at sentence punctuation, at pauses
  of 0.8 s or more, or after 12 s at most.
- `ModelHub.offlineMode` is a process-wide FluidAudio setting. The
  provisioner turns it off only for the duration of a download. Do not
  download while a transcriber is being created.

## Capture API and lifecycle

`MicrophoneCaptureService` is an actor. Subscribe before starting so state and
frame events are not missed:

```swift
import AudioNexusCapture

let capture = MicrophoneCaptureService()
let events = await capture.events()

let eventTask = Task {
    for await event in events {
        switch event {
        case let .frame(frame):
            // Hand off promptly; do not block audio processing.
            print("\(frame.sequenceNumber): \(frame.frameCount) frames")
        case let .stateChanged(state):
            print("Capture state: \(state)")
        case let .interruption(interruption):
            print("Interruption: \(interruption)")
        case .routeChanged:
            print("Audio route changed")
        case let .failed(error):
            print("Capture failed: \(error)")
        }
    }
}

try await capture.start() // Uses AudioCaptureConfiguration.transcription.

// Later:
await capture.stop()
eventTask.cancel()
```

The stream buffers the newest 64 events. If a consumer falls behind, older
pending events—including frames—can be dropped. Move frame work off the event
loop promptly. `WAVRecordingWriter` detects such drops from frame sequence
numbers: `RecordedAudioFile.droppedFrameCount` and `gapCount` (also on the
writer while recording) report them. No silence is inserted, so a recording
with `hasGaps` is shorter than the real audio.

`events()` has a single-consumer contract. Every call returns the same stream,
so a second consumer would compete with the first for events. The stream does
not finish on `stop()`; one consumer can span several start/stop cycles. It
finishes when the service is released, after the service has stopped the
engine, removed the tap and observers, and deactivated the audio session. Keep
the service alive for as long as you consume its events.

The capture state machine is:

```text
idle --start--> starting
starting --engine ready--> recording
starting --failure--> idle
starting --stop--> idle (start throws .cancelled)
recording --stop--> stopping --teardown--> idle
recording --engine stopped on its own--> idle (.failed(.engineStopped))
recording --iOS interruption begins--> interrupted
interrupted --stop--> stopping
interrupted --resume succeeds--> recording
interrupted --resume declined or fails--> idle
```

`start` is valid only from `idle`; setup failure (including a failed input-tap
install) emits `.failed`, tears down, returns to `idle`, and throws. `stop`
transitions `recording` or `interrupted` through `stopping` to `idle`. Calling
`stop` while `start` waits on the microphone permission prompt cancels the
start: the state returns to `idle` immediately and the pending `start` throws
`AudioCaptureError.cancelled` once the prompt is answered, without starting the
engine. `stop` is a no-op in `idle` and `stopping`.

On iOS, an interruption pauses capture and resumes only when the system says it
should. Interruption and route notifications reach the service through one
ordered queue, so `began` and `ended` are always handled in the order the
system posted them.

Route changes emit `.routeChanged`. When an `AVAudioEngineConfigurationChange`
arrives and the engine has stopped (for example the input device changed), the
service does not rebuild the tap for the new input format. It tears down,
emits `.failed(.engineStopped)` and returns to `idle`, and the host decides
whether to call `start` again. A restart would also reset frame sequence
numbers in the middle of a recording. A configuration change while the engine
is still running only emits `.routeChanged`.

## Recording-to-transcription data flow

```text
microphone
  → AVAudioEngine input
  → 16-bit / 16 kHz / mono AudioFrame values
  → UUID.partial in Caches
  → synchronized header + same-directory rename to UUID.wav
  → host-provided SpeechTranscribing implementation
  → host durably persists TranscriptionResult
  → host explicitly deletes the temporary WAV
```

The writer state machine is `writing → finalized` or `writing → discarded`.
Only `writing` accepts matching-format frames. `finalize()` rewrites the WAV
header, synchronizes and closes the file, then renames it from `.partial` to
`.wav`. An append/finalization file error discards the partial file. A finalized
file remains until the host removes it.

Example orchestration (the persistence and transcriber are host-owned):

```swift
import AudioNexusCapture
import AudioNexusTranscription

let store = try TemporaryRecordingStore()
let writer = try await store.makeWriter()

// For each .frame received from MicrophoneCaptureService:
try await writer.append(frame)

let recording = try await writer.finalize()
let request = TranscriptionRequest(audioFileURL: recording.url)
let result = try await transcriber.transcribe(request) // Host implementation.

try await transcriptRepository.save(result)           // Must be durable.
try await store.remove(recording)                      // Delete only afterward.
```

If transcription or persistence fails, keep the WAV for retry or apply an
explicit host retention policy. On launch, remove abandoned `.partial` and
`.wav` files older than a chosen cutoff:

```swift
try await store.cleanupRecordings(
    olderThan: Date(timeIntervalSinceNow: -86_400)
)
```

## Transcription models and security

`TranscriptionModelStore` keeps installed models in
`Application Support/AudioNexus/Models` by default. A
`TranscriptionModelDescriptor` requires a flat filename and a 64-digit SHA-256
value; directory traversal and malformed checksums are rejected.

**Directory models.** Core ML models are folders. For a descriptor with
`storage: .directory`, `sha256` is a tree hash: SHA-256 over the sorted lines
`<relative path>\0<file SHA-256>\n` of every regular file, with hidden files
included. `expectedByteCount` is the total size. Symlinks, special files and
paths that escape the root are rejected (`unsafeModelContent`). Use
`installModelDirectory(_:from:)` to install one, and
`TranscriptionModelStore.treeSHA256(of:)` to compute a pin.
`downloadAndInstall` works for single files only.

`installedModelURL(for:verifyIntegrity:useCachedValidation:)` re-hashes by
default. With `useCachedValidation: true`, a model already verified by the same
store instance is trusted while the path, size and modification time of every
file are unchanged. This avoids re-hashing multi-GB models on each lookup.

Installation copies into a random `.partial` file, optionally checks the exact
byte count, always computes SHA-256 in streaming chunks, and publishes the
destination filename only after validation. An already-installed model is
revalidated by default; a size/checksum mismatch removes the invalid installed
copy. Downloads require HTTPS both initially and after redirects and require a
successful HTTP status before installation. Removal is explicit.

The checksum must come from a trusted, pinned source: SHA-256 detects corruption
or substitution relative to that value, but it is not a signature or a model
provenance system. AudioNexus does not bundle a model, choose a model, implement
custom TLS policy, or automatically download anything. Network access occurs
only when the host calls `downloadAndInstall`.

## Privacy and offline assumptions

- Microphone frames and recordings stay on-device unless host code exports
  them. AudioNexus contains no telemetry, analytics, cloud transcription, or
  automatic upload path.
- Capture and file staging require no network. A future local transcriber can
  operate offline after its model is installed, but this repository does not
  yet provide that transcriber.
- Temporary recordings are ordinary files in the app's cache container, and
  models are ordinary files in Application Support. The package adds no
  application-level encryption or secure-delete guarantee.
- The host owns transcript persistence, retention, backup policy, UI
  disclosure, and the decision to delete recordings after durable save.

## Host-app permissions and capabilities

Every host must add a user-facing `NSMicrophoneUsageDescription` to its
`Info.plist`.

- **Sandboxed macOS:** enable App Sandbox **Audio Input**
  (`com.apple.security.device.audio-input`). If the host downloads models,
  enable outgoing network connections
  (`com.apple.security.network.client`).
- **iOS:** microphone access is prompted from the usage description. No extra
  entitlement is needed for foreground recording. AudioNexus does not configure
  background recording; a host that needs it must own and validate that
  lifecycle and capability.

The package writes only inside the host's cache/Application Support containers
by default, so no broad file entitlement is required.

## Repository layout

```text
Package.swift
Sources/
  AudioNexusCore/             PCM format and frame values
  AudioNexusCapture/          capture, conversion, WAV writer/store
  AudioNexusTranscription/    contracts, descriptors, checksum/model store
  AudioNexusParakeet/         Parakeet transcriber + model provisioner (FluidAudio)
Tests/
  AudioNexusCoreTests/
  AudioNexusCaptureTests/
  AudioNexusTranscriptionTests/
  AudioNexusParakeetTests/
ROADMAP.md                    milestone status and deferred work
```

## Verification

The test suite covers:

- canonical PCM metadata and frame duration;
- capture defaults and deterministic stereo 48 kHz float to mono 16 kHz
  signed-PCM conversion;
- WAV header/finalization, duration, explicit removal, and stale-file cleanup;
- supported language selection, model filename validation, a standard SHA-256
  vector, verified install/find/remove, and checksum rejection;
- directory tree hashes (stable, order-independent, hidden files), directory
  install/find/remove, tamper detection and repair, symlink rejection;
- Parakeet segment grouping, error mapping, and missing-file and missing-model
  errors. These use a fake engine, so no models or network are needed. An
  opt-in integration test runs when `PARAKEET_MODELS_DIR` points to installed
  models.

```sh
swift build --build-tests -j 1   # first build only; see note below
swift test
PARAKEET_MODELS_DIR=/path/to/models swift test --filter AudioNexusParakeetTests
```

Status (2026-11-25, macOS 27.3, Command Line Tools only): all suites pass,
including the integration test against installed models.

Measured on an Apple M5 Pro with Parakeet TDT v3 int8, using 10–11 s clips
generated by macOS `say`:

| Clip | Transcribe time | Result |
|---|---|---|
| English | 0.08–0.16 s | exact |
| Spanish | 0.07–0.13 s | exact, accents correct |
| Italian | 0.07–0.15 s | one "." became "," |

Peak RSS was about 83 MB for the process. Model weights run on the Neural
Engine. These are clean synthetic clips; real meeting audio with noise and
crosstalk still needs measuring. With
Command Line Tools and no Xcode, a fresh *parallel* build can fail with
"plugin for module 'TestingMacros' not found". A single serial build
(`-j 1`) fixes it, and incremental builds work afterward.

Still outstanding: run the suite in current Xcode, then test from signed host
apps on Apple Silicon Mac and physical iPhone hardware.
Package tests alone cannot validate permission prompts, microphones, audio
routes, or interruptions.

## Scope status and next steps

Implemented now: PCM types, microphone capture and conversion, bounded event
delivery, capture/interruption lifecycle, temporary WAV finalization/cleanup,
transcription contracts, language types, checksum-verified model files and
directories, and Parakeet TDT v3 transcription (`AudioNexusParakeet`).

Deferred: speaker diarization, streaming transcription, accuracy and latency
benchmarks for English/Spanish/Italian,
RNNoise, ScreenCaptureKit application/system audio, text-to-speech, and physical
device validation. `ROADMAP.md` is the source of truth for milestone status.

Concrete next steps:

1. Build and run all tests with the current stable Xcode.
2. Exercise repeated start/stop, denied permission, interruptions, route
   changes, and cleanup in signed macOS and iOS host apps on physical hardware.
3. Install Parakeet TDT v3, pin its tree hash, and run the opt-in
   integration test.
4. Benchmark Parakeet memory, latency and accuracy on English, Spanish and
   Italian clips. Whisper stays the fallback if a language falls short.

## Companion application boundaries

**BriefScribe** may consume capture, recording, and transcription APIs, but it
owns meeting UX, durable transcript/notes storage, retention policy, templates,
prompting, and any local/cloud provider fallback.

**MythosVox** owns speech-synthesis requirements, voices, presets, and fantasy
pronunciation rules. Those concerns do not belong in AudioNexus until the app
establishes a reusable API requirement.
