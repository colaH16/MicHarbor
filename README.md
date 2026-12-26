# MicHarbor

MicHarbor is a macOS menu bar app and an input-only Core Audio HAL plug-in. It routes one registered physical input through Audio Unit effects to a stable virtual microphone. No separate virtual cable is required.

**Development release 0.1.0 (3)** for Apple silicon on macOS 14 or newer. Build 3 adds the wave microphone icon and fixes a crash when resizing the multiband compressor editor. Keep the build 1 driver. Live routing and long-running sessions with conferencing and recording clients still need testing.

## Installation

```sh
brew install --cask colah16/tap/micharbor@dev
```

The signed and notarized app requires `/Applications` or a subdirectory. Use `--appdir=/Applications/Audio` for a custom location. The cask rejects other locations and symbolic links so the system audio service can access the app for sender verification. Quit MicHarbor before upgrading. The cask leaves the system driver untouched.

1. Use the official release. In Finder, choose Show Package Contents on MicHarbor.app and open `Contents/Resources`.
2. Copy only `MicHarbor.driver` to `/Library/Audio/Plug-Ins/HAL/` with administrator approval. Stop if a copy is already present. Never install a local ad hoc build. It refuses audio senders.
3. Open the app. If the input is missing, save your work and restart the Mac. Register a microphone when ready, then select MicHarbor in your audio clients.

To uninstall, switch clients to another input, disable login launch if enabled, quit the app and run `brew uninstall --cask colah16/tap/micharbor@dev`. Remove only `/Library/Audio/Plug-Ins/HAL/MicHarbor.driver` with administrator approval, then restart the Mac and check your remaining inputs.

## Development

Use macOS 14 or newer with Xcode, the macOS SDK, Swift and Clang. Build for the current architecture from this directory.

```sh
./Tools/build.sh
./Tools/test.sh
./Tools/test.sh --apple-au
MH_LONG=1 ./Tools/test.sh
```

The build verifies a fresh extraction and prints the path to its ZIP under `dist`. The driver is staged inside the app's Resources directory. Local ad hoc signatures are suitable for inspecting the bundle, testing the editor and running synthetic tests. The script never installs a plug-in, changes the default audio device, or restarts Core Audio. A distribution candidate requires a signing identity provided via `MH_IDENTITY` and matching `MH_TEAM`. Do not put credentials in the repository.

The first test command exercises the in-process driver interface, bounded queue and library without a live device. The second adds offline Apple AU rendering and state restoration. Long mode simulates clock skew over eight hours of samples in each of three runs. It measures queue behavior only. No private documents, recordings or user profiles are required to build or test.

With a signed release and its HAL driver already installed, run `./Tools/test-installed-link.sh /path/to/MicHarbor.app` to check device discovery and rejection of unrelated device IDs. It does not start audio I/O.

## Using the app

- Open the menu bar microphone, register devices in priority order and grant microphone access when ready. Login launch is optional.
- After a separately approved driver installation, select **MicHarbor** as the input in each client. Keep the playback path unchanged. Avoid capturing the same signal both globally and as a second scene source.
- The new input defaults are AUSoundIsolation, AUMultibandCompressor and AUPeakLimiter. Adjust levels gradually. The limiter is optional. Removing it can increase the risk of clipping.
- A preset saves the entire effect list. Importing a preset from a different microphone creates a separate copy. Saving or deleting the copy leaves its source unchanged.
- Apple built-in effects are the supported configuration. Only load external effects you trust. They can process microphone audio and may have their own data handling policies.
- MicHarbor stores configuration and effect state in `~/Library/Application Support/MicHarbor/Library.plist`. It does not save microphone recordings or upload audio. Muting, loss of a valid input, or effect failure silences the app's signal. A failed preset change preserves the prior working chain.

## Editor and icon development

Run `./Tools/test-editor.sh` in a logged-in macOS desktop session to exercise the Apple multiband compressor editor. The test opens and hides a separate editor window and does not start microphone input.

The build uses the bundled ICNS and PNGs. To regenerate them after changing the SVGs, run `./Tools/render-icons.sh` with `rsvg-convert` and macOS `iconutil` available.
