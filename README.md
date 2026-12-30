# Magpie Reader

Minimal multiplatform EPUB reader for macOS 27 and iOS 27 with local small-model text-to-speech support.

## Requirements

- Xcode 27.2+ (macOS 27 / iOS 27 SDKs)
- XcodeGen (`brew install xcodegen`)

## Generate the project

```bash
xcodegen generate
open MagpieReader.xcodeproj
```

## Run unit tests

```bash
cd Packages/MagpieCore
swift test
```

## Link NeuTTS Mini 1 native runtime (optional)

System Speech (`AVSpeechSynthesizer`) works out of the box with zero downloads. To enable local synthesis with `neuphonic/neutts-mini-1`:

1. Accept the model license on [Hugging Face](https://huggingface.co/neuphonic/neutts-mini-1) and create a Read access token.
2. Run the setup script to clone and compile the Apple XCFramework:
   ```bash
   ./scripts/setup_neutts.sh
   ```
3. Add `Vendor/neutts/runtime/swift` as a local package in `project.yml` and regenerate with `xcodegen generate`.
4. Open Settings in Magpie Reader, save your Hugging Face token (stored in Keychain), and download `NeuTTS Mini 1`.
