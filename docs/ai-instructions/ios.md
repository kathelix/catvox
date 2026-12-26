# iOS development

Detail behind the iOS rules in [`AI_INSTRUCTIONS.md`](../../AI_INSTRUCTIONS.md). Requirements live in `docs/TRD.md`; the CI jobs are described in TRD §8.1.

## XcodeGen

- Never edit `CatVox.xcodeproj` by hand. `project.yml` is the source. After any change to it, run `make ios-generate` and commit the output.
- The `schemes:` block in `project.yml` is required, because XcodeGen silently deletes any shared scheme that isn't declared there. Declare every `.xcscheme` you add under `CatVox.xcodeproj/xcshareddata/xcschemes/`. Reviewers check new schemes against that block.
- Read generated `.xcodeproj` and `.xcscheme` diffs as a contract, not as noise. If they disagree with `project.yml`, or Xcode changed a signing value, fix `project.yml` and regenerate.
- CI fails if `make ios-generate` changes, adds or removes any file, including `CatVox/Info.plist`. It also fails if the build rewrites the committed `Package.resolved`, so commit the re-resolved file with any package bump.
- Regenerate with the XcodeGen version that CI pins: compare `xcodegen --version` with `XCODEGEN_VERSION` in `.github/workflows/build.yml`. To move the pin, update `XCODEGEN_SHA256` with it (the `xcodegen.zip` digest from `gh api repos/yonaskolb/XcodeGen/releases/tags/<version>`) and commit any regenerated output in the same PR (PR #167).
- A new CI job that needs XcodeGen uses `.github/actions/install-xcodegen`, not its own download step (PR #188).
- Keep unrelated metadata churn from opening the project in Xcode out of the commit.

Before you finish a change to `project.yml`, schemes, signing or test targets, check the generated diff for drift in:

- `LastUpgradeCheck` (`project.pbxproj`) and `LastUpgradeVersion` (shared schemes). If they go stale, Xcode's recommended-settings dialog comes back.
- `ENABLE_USER_SCRIPT_SANDBOXING`, `ASSETCATALOG_COMPILER_GENERATE_SWIFT_ASSET_SYMBOL_EXTENSIONS`, `LOCALIZATION_PREFERS_STRING_CATALOGS`, `STRING_CATALOG_GENERATE_SYMBOLS`
- `DEVELOPMENT_TEAM`, `CODE_SIGN_STYLE`, `CODE_SIGN_ENTITLEMENTS` and provisioning settings
- bundle identifiers, `TEST_TARGET_NAME`, shared schemes and their test targets

Expected values: `options.xcodeVersion` is `26.4`, and the app's `DEVELOPMENT_TEAM` is `QYT76L5836`.

A passing simulator build says nothing about signing, because it runs with `CODE_SIGNING_ALLOWED=NO`. When signing settings change, check Signing & Capabilities in Xcode or `xcodebuild -showBuildSettings`.

## Building and testing

- Run `make` targets from the repository root: `make ios-build`, `make ios-test`, `make ios-ui-test`. UI tests are a separate native XCUITest target. Don't merge them into the unit or backend integration suites.
- To run on an iPhone, use `DEVICE_ID=<device-udid> make ios-device-launch`.
- The Mac uses full Xcode: `xcode-select -p` prints `/Applications/Xcode.app/Contents/Developer`, and `xcodebuild` needs no `DEVELOPER_DIR`.
- Unit tests need a concrete simulator; `generic/platform=iOS Simulator` can't run them. Choose one on the `make` command line: `make ios-test IOS_TEST_DESTINATION="platform=iOS Simulator,name=iPhone 17,OS=26.5"`. An environment-variable prefix is silently ignored, because the Makefile assigns the value with `:=`. `IOS_UI_TEST_DESTINATION` works the same way.
- If a target fails with an `xcpretty` trace (`invalid byte sequence in US-ASCII`), the shell has no UTF-8 locale. Run it with `LC_ALL=en_US.UTF-8`.
- `-uiTesting` replaces the system "Choose Video Source" dialog with an in-app overlay. To see the real one, launch without `-uiTesting` and with `CATVOX_DISABLE_ANALYTICS=1`.

### Disk space

Each DerivedData folder holds about 1 GB of Firebase binaries, and several sessions share this Mac. Check `df -h` before you resolve packages or build, and don't clone extra package copies into scratch folders.

A new worktree starts with no DerivedData, so its first `make ios-*` downloads about 2.6 GB. To reuse a folder, pick one whose `info.plist` `WorkspacePath` names a checkout with the same `Package.resolved` and no build running. Then run the target's `xcodebuild` command by hand with `-derivedDataPath <folder>` (PR #192).

## Behaviour that isn't obvious from the code

- **Recording:** `CameraService.swift` caps at 1080p (`.hd1920x1080`) and sets HEVC after `addOutput()`. Devices older than A10 fall back to H.264 silently, on purpose.
- **Backend path:** `GCPService.swift` gets a signed URL from `getSignedUploadURL`, uploads straight to GCS, then calls `analyseVideo`. `mockMode` is off by default and turned on by the UI-test and mock-backend launch arguments.
- **App Check:** `CatVoxApp.swift` sets the provider factory before `FirebaseApp.configure()`. Debug builds use the Debug Provider. Release builds use App Attest only, with no DeviceCheck fallback. Send `X-Firebase-AppCheck` on both backend POSTs and never on the signed PUT.
- **Debug tokens:** never commit a shared scheme that contains `AppCheckDebugToken` or `FIRAAppCheckDebugToken`.
- **Persona names:** the `CatPersona.swift` raw values must match TRD §4.2 exactly.
- **Confidence ring:** green above 80%, amber from 50 to 80%, red below 50% (`ResultViewModel`).
- **Share exports:** `ShareVideoRenderer.swift` renders on the device with AVFoundation and Core Animation. Exports keep the clip's aspect ratio and scale the overlay from the rendered frame. The free tier adds the watermark "Powered by Kathelix", without ".com".
- **Share files are cache, not history.** They go with normal cache cleanup or when the scan is deleted, and can be reused after a restart. Leaving the Result view cancels an export in progress.

### Check again on every SDK bump

Our unit tests can't see two behaviours that depend on SDK internals (PR #169):

- `GCPError.fromAppCheckTokenFetchError` matches App Check error domains (`com.firebase.appCheck`, `com.google.app_check_core`), code `1`, and failure text (`exchangeDebugToken`, `HTTP status code: 403`). Its tests build synthetic errors, so check the strings in the resolved FirebaseAppCheck and AppCheckCore sources.
- `AnalyticsService` turns PostHog integrations off one by one, and new versions add integrations that default to on. Push capture (posthog-ios 3.69 and later) stays off only because `enableSwizzling = false`. Compare `PostHogConfig.getIntegrations()` and each install guard between the two versions.

## Dates and time zones

- Pin the time zone in tests of day or midnight logic. CI runs in UTC, where code that wrongly uses the local day still passes. Set `NSTimeZone.default` to a zone east and one west of UTC, restore it in `tearDown`, and check that the tests fail against local-time code (PR #184).
- A `DateFormatter` without a `timeZone` follows `NSTimeZone.default`. `TimeZone.current` doesn't on macOS.
- When a stored value changes meaning, such as a local date becoming a UTC date, use a new key and drop the old one.
- Recompute day-based values when the scene becomes active, because iOS keeps a suspended app alive past midnight.
