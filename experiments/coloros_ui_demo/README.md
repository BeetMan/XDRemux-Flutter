# ColorOS 17 Style Flutter UI Demo

A standalone prototype for the [XDRemux UI study](../../docs/research/coloros17-flutter-ui-20261226.md). All eight photos and sizes are sample data. Import, compression and queue actions run in memory.

## Run

From `experiments/coloros_ui_demo`, use Flutter 3.50.3 for Android, iOS, macOS, Windows and Linux.

```sh
flutter pub get
flutter analyze
flutter test
flutter devices
flutter run -d macos
```

Replace `macos` with a device ID or desktop target. Use `--profile` on a device or desktop to inspect frame timings. The info button shows the display refresh rate and the active rendering effects.

| Target | Build on the target host or SDK |
| --- | --- |
| Android arm64 | `flutter build apk --release --target-platform android-arm64` |
| iPhone and iPad simulator | `flutter build ios --simulator` |
| iOS device | `flutter build ios --release --no-codesign` for an unsigned app, or configure signing in Xcode |
| macOS | `flutter build macos --release` |
| Windows | `flutter build windows --release` |
| Linux | `flutter build linux --release` with the GTK 3 development packages and a Chinese font installed |

### HarmonyOS

Use Flutter OHOS 3.41.9-1.0.2 with DevEco Studio. Run from a separate checkout of this directory so the two SDKs can resolve their own test dependencies. With the OHOS SDK first on `PATH`, run the following commands.

```sh
flutter pub get
flutter analyze
flutter test
flutter build hap --profile
```

The unsigned HAP is at `ohos/entry/build/default/outputs/default/entry-default-unsigned.hap`. Without a signing profile the OHOS tool reports a signing error after assembly. Configure signing in DevEco Studio for a physical device.

## Try it

- Press a tab and slide across the floating bar to preview the other tab. Release inside to switch pages or slide out to cancel.
- Tap a settings row or drag its switch. Scroll vertically from the switch to move the list without changing the setting.
- Tap a tile to toggle it, sweep horizontally to add several, or scroll vertically through the page. The queue summary updates as the selection changes.
- Open settings, tap outside to close, then tap the shrinking surface to reverse the transition. The same gesture works on a result card and the queue confirmation.
- Tap **+** to run a 2.8 s import. Pause and resume from either tab. The results view pairs a tabular percentage with a continuous progress bar.
- Appearance follows the system until the sun or moon button is used. Scroll the list under the transparent bars, then rotate the device with a panel open.
- On desktop, resize the window or switch to the 412 dp phone preview. Use **Tab** to move focus, **Space** or **Enter** to activate a control, and **Esc** to close a panel. On mobile, system Back dismisses the active panel where available.

## Rendering and motion

- The [firmware reference](../../docs/research/coloros17-flutter-ui-20261226.md#coloros-17-固件基准) records the Find X8 Ultra system gallery and Settings values. The 56 dp floating controls use a two-item menu up to 172 dp wide. The 44 × 24 dp switch paints its spring-driven thumb independently of the row.
- On Android, switch between gesture and three-button navigation with the settings panel open. After the activity is recreated, Back closes the panel and leaves the selected tab and switches intact.
- The app draws behind the system bars. Safe insets position the controls, panel bounds and scroll endpoints. Wide landscape layouts split the grid and settings into two columns.
- The floating toolbar groups its three backdrop filters. The header buttons use a tint over the edge gradient. The glass shader samples the output of a blur. Backends without shader filters use the same blur with a tint. The rim and shadow use their own fragment programs with Canvas fallbacks.
- The six-axis analytic spring preserves velocity when a panel reverses. Grid transforms and shadows repaint with the Duffing simulation. A steady hold stops the ticker until the pointer moves or lifts.
- The confirmation uses concentric 38 dp and 24 dp corners with a 14 dp inset. Numeric samples show proportional text and tabular counters alongside mixed Chinese and Latin text.
