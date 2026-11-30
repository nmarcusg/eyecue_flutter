# iOS Test A: frozen v1 baseline

Test A ports the v1 app behavior from source `7d673f0` to iOS on `ios/v1-baseline`, running the original bundled campus detector and depth models. The measured iOS baseline is commit `4d360b4e36c50563d6d208c6b9a6fda83efb55d7`. Record the actual iOS port commit as well as this behavior baseline. The models are byte-for-byte frozen:

| Asset | SHA-256 |
| --- | --- |
| `assets/eyecue_v8_campus_only_w8a32.tflite` | `91c25102eb1d2f42a94f7a563118f93605ee0e9e3e8ba2a85157f25bb0a8e2a1` |
| `assets/yolo26n-depth_w8a32.tflite` | `8c7f242c2a8c339c6721863e103e17e026cbd784c9a3d031a8e902660c364311` |

The iOS work stays on a separate branch in the existing EyeCue repository. Do not merge new v2 app/model behavior into Test A or claim this port has already been measured on the phone.

For TensorFlow Lite 2.17 on iOS, the runtime prepares a local compatibility copy
that embeds the same offset-based weight bytes inline. The shipped assets above
remain unchanged. Record the iOS port commit and this runtime policy with any
measurements, because the iOS model file layout differs from Android's even
though its graph and weight values are preserved.

## Build and install

Build and package iOS on macOS CI only. The `iOS unsigned Test A build` workflow on this branch produces an `eyecue-test-a-ios-v1` artifact containing the unsigned IPA, SHA-256, source commit, and toolchain information. The workflow runs Flutter tests and native simulator CPU model preflight before packaging. Do not run local builds or dependency downloads for this baseline. Use `lib/main_study.dart` as the entrypoint so the existing offline Logs & Reports, trial capture, and export instrumentation are available. Trial storage and export work offline; telemetry upload is optional and is not required for a run.

For a Fedora phone-install path, use the current [iLoader project](https://iloader.app/) and its Fedora/RHEL `.rpm` from the official download section to install [SideStore](https://docs.sidestore.io/docs/installation/install), then import the unsigned EyeCue IPA into SideStore for signing and installation with your Apple account. SideStore lists a free Apple Account in its [prerequisites](https://docs.sidestore.io/docs/installation/prerequisites); no paid developer membership is part of Test A. Follow those prerequisites for device setup and refresh requirements. Apple describes personal-device provisioning with a Personal Team in its [developer account overview](https://developer.apple.com/help/account/basics/about-your-developer-account/).

## Comparison matrix

| Run | App version | Detector model |
| --- | --- | --- |
| A | Current v1 app | Current frozen campus detector |
| B | Current v1 app | One new detector, frozen by SHA-256 before testing |
| C | Future v2 app | Current frozen campus detector |
| D | Future v2 app | The exact same frozen new detector used in B |

Keep the frozen depth model, runtime/delegate policy, dataset, device, test settings, and run procedure the same across comparisons. Record app build identity and detector SHA separately: app and model versions vary independently. Report per-common-class scores on the same class set, alongside each run's overall results. Do not combine runs made with different settings into one comparison.

## Device checklist

No iPhone measurement has been made yet. A successful install or first camera smoke is not a completed benchmark, and the original Android baseline is not an iOS measurement.

For every run, record the device and OS, app build, detector and depth hashes, runtime/delegate, dataset and settings, then capture:

- FPS and inference latency
- Depth freshness and any dropouts
- Actual accelerator reported by the runtime
- Thermal state during the run
- Offline trial export and whether the exported file is readable
- Pause/resume behavior, including depth restart
- VoiceOver navigation and spoken detection feedback

Use observed values only; do not fill gaps with estimates.
