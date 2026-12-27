<a href="https://dev.cola16.app/#micharbor"><img src="Resources/Icons/MicHarbor.svg" width="96" height="96" alt="MicHarbor"></a>

# MicHarbor

[English](#english) · [설치](#설치) · [Installation](#installation) · [0.1.0 (4) 시험판 / Development release](https://github.com/colaH16/MicHarbor/releases/tag/v0.1.0-dev.4)

**Discord와 OBS에서 마이크를 한 번만 선택하세요.** MicHarbor는 여러 마이크 중 연결된 장치 하나를 골라 Apple Audio Unit(AU) 효과를 적용하고, 그 소리를 하나의 가상 마이크로 보냅니다. 별도의 가상 케이블이나 AU 호스트가 필요 없습니다.

[MicHarbor 소개 · Project overview · cola16](https://dev.cola16.app/#micharbor)

## 음악은 계속 나오는데 왜 마이크 목록은 멈출까?

Discord를 켰는데 음악은 계속 들리고, 정작 음성 설정에서는 마이크 목록이 한참 동안 뜨지 않았습니다. 처음엔 Discord와 OBS를 함께 켰을 때만 생기는 문제인 줄 알았습니다. 그런데 OBS를 켜 둔 채 macOS 마이크 모드를 **표준에서 음성 분리로** 바꾸는 것만으로도 같은 증상이 나타났습니다.

macOS 27.4 베타에서 별도 프로세스로 5초마다 Core Audio 장치 목록을 조회했습니다. 모드를 바꾼 시점 전후로 **5회 연속 3초 안에 응답이 오지 않았습니다.** 이후 Core Audio를 재시작하지 않아도 장치 조회가 다시 됐습니다. Discord PTB에서도 비슷한 지연을 관찰했습니다. 어떤 코드가 대기를 일으켰는지, 다른 macOS 버전에서도 같은 문제가 발생하는지는 확인하지 못했습니다.

그래서 한 가지를 바꿔 봤습니다. macOS 마이크 모드를 표준으로 두고 Apple의 **AUSoundIsolation**을 앱 안에서 직접 실행했습니다. 이 시험에서는 같은 지연이 재현되지 않았습니다. 그 구성을 매번 다시 만들지 않고 Discord와 OBS 양쪽에서 쓰려고 MicHarbor를 만들었습니다.

## 사용법

1. 메뉴 막대의 마이크를 누르고 입력을 원하는 순서로 등록하세요. 마이크 권한을 허용하면 연결된 장치 중 가장 위에 있는 마이크를 사용합니다. USB 마이크가 빠지면 다음 입력으로 넘어가고, 다시 연결되어 안정되면 원래 마이크로 돌아옵니다.
2. 기본 효과는 음성 분리, 4밴드 컴프레서, 피크 리미터 순입니다. 증폭은 컴프레서에서 조금씩 조절하세요. 효과 순서와 설정은 마이크별 프리셋에 함께 저장됩니다. 다른 마이크에서 불러온 프리셋은 독립된 사본입니다.
3. Discord와 OBS의 입력 장치에서 **MicHarbor**를 선택하세요. 기존 재생 출력은 그대로 유지됩니다. OBS에 같은 마이크가 두 번 들어가거나 소음 억제가 중복 적용되지 않는지 확인하세요.

### 빌드 4에서 해 볼 것

- **미리듣기** · 헤드폰을 연결하고 출력 장치를 선택한 뒤 미리듣기를 누르세요. 다른 앱이 없어도 마이크가 켜지고 효과를 거친 소리가 들립니다. 초기 음량은 15%이며 조절해도 송출 음량은 그대로입니다. 음소거하거나 메인 창을 닫거나 출력을 분리하면 미리듣기가 멈춥니다. 스피커로 자동 전환하지 않습니다.
- **편집 중 저장** · 저장한 프리셋을 선택하고 AU 창을 열어 값을 바꿔 보세요. 회색이던 덮어쓰기 버튼이 활성화됩니다. 원래 값으로 되돌리거나 덮어쓰면 다시 비활성화됩니다. 새로 저장을 누르면 기존 프리셋이 남습니다.

## 설치

Apple Silicon과 macOS 14 이상이 필요합니다. 앱은 심볼릭 링크가 없는 `/Applications` 또는 그 하위 폴더에 설치하세요. 아래 예시는 `/Applications/midi`를 사용합니다.

```sh
brew install --cask --appdir=/Applications/midi colah16/tap/micharbor@dev
```

처음 설치할 때는 Finder에서 MicHarbor.app의 **패키지 내용 보기**를 열고 `Contents/Resources/MicHarbor.driver`를 관리자 권한으로 `/Library/Audio/Plug-Ins/HAL/`에 복사하세요. 기존 드라이버가 있으면 덮어쓰지 마세요. 가상 마이크가 나타나지 않으면 작업을 저장한 뒤 Mac을 재시동하세요.

**업데이트**할 때는 앱을 먼저 종료하세요. 빌드 1 드라이버를 그대로 사용합니다. 기존 설치 폴더에 맞춰 아래 경로를 지정하세요.

```sh
brew update
brew upgrade --cask --appdir=/Applications/midi colah16/tap/micharbor@dev
```

삭제하려면 각 앱에서 다른 입력으로 바꾸고 로그인 시 실행을 끈 뒤 MicHarbor를 종료하세요. `brew uninstall --cask colah16/tap/micharbor@dev`를 실행하고 HAL 폴더에서 `MicHarbor.driver`만 관리자 권한으로 삭제한 다음 Mac을 재시동하세요.

### 개인정보와 시험 범위

외부 앱이 가상 마이크를 사용하거나 직접 미리듣기를 켠 동안에만 입력을 사용합니다. MicHarbor는 음성을 녹음하거나 업로드하지 않습니다. 설정은 `~/Library/Application Support/MicHarbor/Library.plist`에 저장됩니다. Apple 내장 효과를 공식 지원하며, 외부 AU는 마이크 소리에 접근할 수 있으므로 신뢰하는 효과만 사용하세요.

빌드 4는 시험판입니다. 합성 신호로 AU 상태 저장과 버퍼 동작을 시험했습니다. 실제 헤드폰 분리와 재연결, Discord·OBS 동시 장시간 사용은 추가 확인이 필요합니다.

---

## English

**Choose MicHarbor once in Discord and OBS.** This macOS menu bar app processes one microphone at a time through Audio Units and exposes the result through an input-only Core Audio HAL plug-in. You don't need a separate virtual cable or AU host.

### Why could I still hear music while the microphone list was stuck?

When I launched Discord, music kept playing, but the microphone list sometimes took ages to appear. I suspected the combination of Discord and OBS. Then I reproduced the stall just by switching the macOS microphone mode for a running OBS session from **Standard to Voice Isolation**.

On macOS 27.4 beta, a separate process queried the Core Audio device list every five seconds. Around the mode switch, **five consecutive queries hit a three-second timeout**. The queries recovered without restarting Core Audio. I saw a similar delay in Discord PTB. The tests didn't establish the root cause or how other macOS versions behave.

I left the system mic mode on Standard and ran Apple's **AUSoundIsolation** Audio Unit directly. The stall didn't recur in that test. I built MicHarbor so I could use that setup in both apps and keep it working when a USB microphone disconnects.

### Using MicHarbor

1. Open the menu bar microphone, register inputs in priority order and grant microphone access. When the top microphone disconnects, MicHarbor uses the next available input. It switches back once the preferred microphone is stable again.
2. Start with AUSoundIsolation, AUMultibandCompressor and AUPeakLimiter. Adjust gain gradually in the compressor. Presets store the whole chain per microphone. Importing a preset from another microphone makes an independent copy.
3. Choose **MicHarbor** as the input in Discord and OBS. Playback routing stays unchanged. Check OBS for duplicate captures and overlapping noise filters.

**Try build 4.** Select a headphone output and press **미리듣기** to hear the processed signal, even without another client. Preview activates the microphone and starts at 15% volume. Its slider leaves the outgoing signal unchanged. Muting, closing the main window or losing the selected output stops preview without switching to another device.

With a saved preset selected, edit an AU while leaving its window open. **덮어쓰기** (Overwrite) becomes available when the settings change and dims again when you revert or save. **새로 저장…** (Save As) preserves the original.

## Installation

Apple silicon, macOS 14 or newer. The example uses a subdirectory of `/Applications`.

```sh
brew install --cask --appdir=/Applications/midi colah16/tap/micharbor@dev
```

The signed and notarized app requires `/Applications` or a subdirectory. Use `--appdir=/Applications/midi` for a custom location. The cask rejects other locations and symbolic links so the system audio service can access the app for sender verification. Quit MicHarbor before upgrading. The cask leaves the system driver untouched.

1. Use the official release. In Finder, choose Show Package Contents on MicHarbor.app and open `Contents/Resources`.
2. Copy only `MicHarbor.driver` to `/Library/Audio/Plug-Ins/HAL/` with administrator approval. Stop if a copy is already present. Never install a local ad hoc build. It refuses audio senders.
3. Open the app. If the input is missing, save your work and restart the Mac. Register a microphone when ready, then select MicHarbor in your audio clients.

To update, quit the app, run `brew update`, then run `brew upgrade --cask --appdir=/Applications/midi colah16/tap/micharbor@dev` with your existing app directory. Keep the build 1 driver.

To uninstall, switch clients to another input, disable login launch if enabled, quit the app and run `brew uninstall --cask colah16/tap/micharbor@dev`. Remove only `/Library/Audio/Plug-Ins/HAL/MicHarbor.driver` with administrator approval, then restart the Mac and check your remaining inputs.

### Privacy and test coverage

MicHarbor only captures input while a client uses the virtual mic or you explicitly enable preview.

- Apple built-in effects are the supported configuration. Only load external effects you trust. They can process microphone audio and may have their own data handling policies.
- MicHarbor stores configuration and effect state in `~/Library/Application Support/MicHarbor/Library.plist`. It does not save microphone recordings or upload audio. Muting, loss of a valid input, or effect failure silences the app's signal. A failed preset change preserves the prior working chain.

Build 4 is a development release. Synthetic tests covered AU state and buffering. Live headphone reconnection and long sessions with both clients still need testing.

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

## Editor and icon development

Run `./Tools/test-editor.sh` in a logged-in macOS desktop session to exercise the Apple multiband compressor editor. The test opens and hides a separate editor window and does not start microphone input.

The build uses the bundled ICNS and PNGs. To regenerate them after changing the SVGs, run `./Tools/render-icons.sh` with `rsvg-convert` and macOS `iconutil` available.
