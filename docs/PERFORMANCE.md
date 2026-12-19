# MuseDive iPhone performance

## Reproduce on a Mac

Run `bash Scripts/performance.sh` in the project root. The script compares local Swift sources with commit `1a0f739dbc409d3038092498cdd884e6688f0dde` using the same optimizing compiler. Pass another compatible Git revision as the first argument to change the baseline. The script uses synthetic audio, grayscale cells and a simulated phone. The baseline commit must be present in the local clone. No device or network access is required. Run `bash Scripts/test.sh` separately for the general suite.

| Local workload | Previous median | New median | Previous p95 | New p95 |
| --- | ---: | ---: | ---: | ---: |
| Pointer detection, 96 × 208 cells | 44.78 µs | 3.38 µs | 45.67 µs | 4.29 µs |
| Preparing a 3 s, 16 kHz voice request | 783.54 µs | 28.04 µs | 854.88 µs | 29.42 µs |

These samples are one Mac run. Pointer timings are per-pair means from 25 batches of 64 pairs. Voice timings use 51 individual calls. The script compares 1,000 pointer and change-area results, then compares parsed JSON including the WAV payload for six audio lengths through 20 seconds. It makes no timing assertions. Network, BLE, model inference, Vision, and real microphone capture are outside these numbers.

The 28× figure compares the two medians for constructing the voice request (783.54 / 28.04). Two subsequent runs on the Mac measured 890.79 / 37.58 µs and 882.54 / 29.79 µs, about 24× and 30× respectively. This measures serialization, excluding recording, transcription and the network.

## Opening Battery in Settings

The same simulated phone starts in Chat. The plan opens Settings, taps Battery and verifies the page. The simulated clock includes gesture and wait time. The retry case forces a short first Home gesture. The scroll case places Battery below the fold. The deep case starts Settings on General → About.

| Scenario | 1a0f739 | Updated | Time saved |
| --- | ---: | ---: | ---: |
| Normal | 12.08 s | 11.98 s | 0.8% |
| Retry | 17.19 s | 14.89 s | 13.4% |
| Scroll | 18.64 s | 16.03 s | 14.0% |
| Deep | 25.10 s | 25.01 s | 0.4% |
| Retry and scroll | 23.77 s | 19.00 s | 20.1% |

A separate iPhone 14 development build with the updated logic completed the local plan in 16.4, 16.0, 15.7, 15.2 and 16.0 seconds. Both the app and XCTest verified all five runs. These runs excluded voice and network latency. There was no paired hardware baseline. The 20% maximum comes from the simulation above.

## Frame and command lifecycle

* The serial capture queue owns the latest frame. Vision and Core Image JPEG compression work independently on the same sample. Image upload can begin as soon as compression finishes. Raw pixel buffers are released by each branch before OCR or upload.
* Grayscale tracking shares the motion queue and its last grid. JPEG reuse requires the exact frame timestamp, requested dimension and quality. Every cache belongs to one capture session. The OCR language list and recognition level stay unchanged.
* For the post-move probe, a frame later than ACK + 60 ms still follows the immediate path. If the only frame arrived within 60 ms after ACK, check once at 180 ms. The existing probe rule requires 120 ms of quiet. No post-ACK sample means the early check cannot succeed. The 500 ms fallback remains. Arrival and timeout remove pending work on the capture queue.
* A voice note uses one little-endian PCM copy, JSON-escaped node ID and unwrapped base64. The main actor verifies the active session again after encoding. The image and voice paths share a response accumulator and release their timeout tasks on completion. An interrupted gesture is never automatically replayed.
* The app and widget use whole-module Swift optimization and optimized native C in Release. Checked arithmetic remains enabled.

## Measure on iPhone

Use Instruments Points of Interest with subsystem `com.neighbor.musedive`. Compare the same device, iOS version, BLE board, network and screen state across builds. Use a non-sensitive, read-only task such as opening Battery. Separate cold start and warmed sessions. Capture at least 30 samples per build and report failures separately from successful median and p95 times.

Measure from **Voice recording finished** to **Voice request ready**, **Voice acknowledged**, first **Phone command**, first **Pointer tracking**, and completion. Correlate **Screen snapshot** intervals with pointer activity. An early command can precede the acknowledgement. Nested and parallel intervals overlap and must not be summed. Signposts contain only fixed event names. Do not export private screen captures, transcripts, or credentials.

## Implementation references

* [Freefall capture](https://github.com/walidboulanouar/freefall/blob/8fc22dd0255aebf05d1aa777dd2920ebdcdd472a/app/Sources/FreefallClient/Capture.swift) uses a live stream, inexpensive change detection and JPEG.
* [OpenSky capture](https://github.com/saadkamal/opensky/blob/e94a0f1e2f2aa6c7d9f093c74700654db13e12df/app/headless/capture.js) fits frames to a bounded size.
* [Altitude screen](https://github.com/carbongotfound/altitude/blob/2bc7d2fad6f7316f2bdc336d62c91a6e3daef21b/Sources/AltitudeCore/Screen.swift) discusses the risk of losing small updates with approximate hashes. MuseDive reuses only the same captured sample.
* [localdive perception](https://github.com/EschatiaLabs/localdive/blob/9e6217feba50e05bdad009c0b4962cd95613381b/src/localdive/perception/screen.py) preserves the relationship between image scale and display coordinates.
* [OpenDive capture](https://github.com/BOT-HARI-01/opendive/blob/26b19480a0f2242c9326e4c28e0b4693c1092bc4/src/platform/capture.ts) decouples live capture from consumption. MuseDive keeps the newest sample and bounds work by queue.

The local implementation uses Apple's native frameworks. No code from these repositories is required at runtime.
