# MicHarbor

MicHarbor is a macOS menu bar app and an input-only Core Audio HAL plug-in. It routes one registered physical input through Audio Unit effects to a stable virtual microphone. No separate virtual cable is required.

**Local prototype, build 1.** The app and driver build together. Hardware testing, signed installation and interoperability with conferencing and recording clients are pending. Do not install the ad hoc driver into the system HAL directory. It deliberately rejects audio senders.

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

## Using the app

- Open the menu bar microphone, register devices in priority order and grant microphone access when ready. Login launch is optional.
- After a separately approved driver installation, select **MicHarbor** as the input in each client. Keep the playback path unchanged. Avoid capturing the same signal both globally and as a second scene source.
- The new input defaults are AUSoundIsolation, AUMultibandCompressor and AUPeakLimiter. Adjust levels gradually. The limiter is optional. Removing it can increase the risk of clipping.
- A preset saves the entire effect list. Importing a preset from a different microphone creates a separate copy. Saving or deleting the copy leaves its source unchanged.
- Apple built-in effects are the supported configuration. Only load external effects you trust. They can process microphone audio and may have their own data handling policies.
- MicHarbor stores configuration and effect state in `~/Library/Application Support/MicHarbor/Library.plist`. It does not save microphone recordings or upload audio. Muting, loss of a valid input, or effect failure silences the app's signal. A failed preset change preserves the prior working chain.

## Before a hardware trial

Verify the signed bundle, then validate device discovery, sender identity, stream start and stop, removal and rollback on an approved test Mac. A matching signed driver must be installed as `/Library/Audio/Plug-Ins/HAL/MicHarbor.driver`. Never replace unrelated audio plug-ins. A complete rollback must remove only that verified component and the matching app, and confirm other devices remain available. Do not redistribute this prototype as a tested driver.
