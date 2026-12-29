# Phone and tablet features

The files here use what Android and iOS offer beyond Flutter itself, such as picture in picture,
background work and the share menu. Most of them explain themselves. Two need some background.

## Passwords and keys: `secrets.dart`

`Secrets.read`, `write` and `delete` keep small secrets in the system's own safe place: the Keychain
on iOS, the Keystore on Android. If that fails, the result is `SecretsUnavailable`; the
secret is never saved as plain text instead. Writing an empty value deletes it.

When the app runs on a test library (`TL_LIBRARY_DIR`), secrets are only kept until it closes.

The cookies of the X account are not here. They are in the library.

## Things shared to the app: `share_inbox.dart`

This handles photos, videos and links that arrive from Android's share menu, and files dropped on
the app on an iPad.

What happens to them:

1. They are copied into `Shares/Inbox`, one folder for each share.
2. The app shows the share page, where the user picks a folder or cancels. Links are downloaded
   into `Shares/Staging` meanwhile, not into the library.
3. After the user confirms, everything goes into the library. After cancelling, the copies are
   deleted.

If an import fails, the share stays in the inbox, and the app tries again the next time it is
opened. Half-copied shares are deleted after a day.

Only links to posts on X are accepted, including the fx and vx versions of its address.

### Using it in code

`lib/app/library.dart` and `lib/services/downloads.dart` already do this. Open the library first,
listen for events, and only then call `start()`:

```dart
final inbox = ShareInbox(asks: true);
inbox.events.listen((event) async {
  switch (event) {
    case ShareNeedsChoice():
      // show the share page, then call inbox.confirm(event) or inbox.discard(event)
    case ShareLinksReady():
      await enqueueLinks(event.id, event.links);
      await inbox.acknowledgeLinks(event.id);
    case ShareFilesImported():
      // new posts are in the library: reload
    case ShareInboxFailure():
      // tell the user; it is tried again later
  }
});
await inbox.start();
```

Call `acknowledgeLinks` only once the links are saved in the download queue. Until then the same
links can arrive again, even after a restart, so that none get lost.

In debug builds the folder is called `Shares-Debug` on Android.
