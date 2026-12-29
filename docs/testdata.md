# A fake library for testing

To try out the app while working on it, don't use your own library. Make a fake one: a script
draws simple coloured pictures and writes made-up posts around them. Nothing is downloaded.

## 1. Make the fake posts

```bash
python3 scripts/make_seed.py /tmp/tl-seed
```

This makes 12 posts. Add `--big` for 2,000. The folder must be new or empty.

What you get:

| In the folder | What it is |
| --- | --- |
| `posts` | the posts, one folder each: a text and a picture. One also has a broken picture, to test how the app deals with it |
| `loose` | one picture that belongs to no post |
| `seed.json` | a list of all the files, which the Flutter app needs |

If `ffmpeg` is installed, some pictures are JPEGs and one post has a video. Without it, there are
only PNGs and no video.

## 2. Open them in an app

Always give the app a new, empty folder as its library, so that it cannot touch your real one.

### Mac, Windows, Linux desktop, server

Start the app with one of these set to the empty folder, then import the `posts` folder from
inside the app, as a user would.

| App | Set this |
| --- | --- |
| Mac (Debug build only) | `TL_LIBRARY_DIR` |
| Windows | `TL_LIBRARY_DIR` |
| Linux desktop, server | `TL_DATA` |

### Native iPhone and iPad app, in the simulator

Install a Debug build in the simulator, then:

```bash
SIMCTL_CHILD_TL_LIBRARY_DIR=/tmp/tl-ios-library \
SIMCTL_CHILD_TL_IMPORT_DIR=/tmp/tl-seed/posts \
  xcrun simctl launch booted <bundle-id>
```

It imports the posts as it starts. It does so at every start, so leave out the
`TL_IMPORT_DIR` line the next time. Add `SIMCTL_CHILD_TL_DEMO_TAGS=1` for some sample tags.

For the UI tests, set `TEST_RUNNER_TL_LIBRARY_DIR` and `TEST_RUNNER_TL_IMPORT_DIR` to the same
two folders.

### Flutter app, on an Android emulator

1. In `flutter/app`, build and install a debug version that looks for the fake posts:

   ```bash
   flutter build apk --debug --dart-define=TL_SEED=1
   ```

   ```bash
   adb install build/app/outputs/flutter-apk/app-debug.apk
   ```

2. Copy the fake posts into the app's own folder. `<id>` is the `applicationId` in
   `flutter/app/android/app/build.gradle.kts` with `.debug` at the end:

   ```bash
   adb push /tmp/tl-seed /data/local/tmp/tl-seed
   ```

   ```bash
   adb shell run-as <id> mkdir -p app_flutter/seed
   ```

   ```bash
   adb shell 'tar -C /data/local/tmp/tl-seed -cf - .' | adb shell run-as <id> tar -C app_flutter/seed -xf -
   ```

3. Start the app. If you opened it before copying, close it completely and open it again.

The app then fills its library by itself: posts, tags, a collection, one broken picture and one
item in the bin. 最近添加 stays empty, because only downloaded posts appear there.

### Flutter app, on an iPhone or iPad

Also build with `--dart-define=TL_SEED=1`, and use Xcode's Devices window to copy the contents of
`/tmp/tl-seed` into `Documents/seed` of the app.

## If something goes wrong (Flutter)

- **Nothing happens**: the library was already filled once. This is done only one time. Clear the
  app's data to start over.
- **`dev.seed.requiresEmptyLibrary`**: the library already has something in it, so the app left it
  alone. Use an empty one. The same goes for a first start that was interrupted halfway.
- **`dev.seed.missingManifest`**: `seed.json` is not where the app looks. Check step 2.

None of this is in the released Flutter app: the code that fills the library runs in debug builds
only.
