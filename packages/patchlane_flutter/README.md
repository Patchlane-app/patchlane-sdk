# patchlane_flutter

Code push for Flutter apps built with Patchlane. This is the only package an app names: it exports `patchlane_client`.

```dart
import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:patchlane_flutter/patchlane_flutter.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();

  final codepush = CodepushClient(
    server: Uri.parse('https://patchlane.digitalglobalgrowth.com'),
    app: 'shop', // your app ID
  );
  await codepush.start();
  guardCodepush(codepush);
  unawaited(codepush.checkForUpdate());

  runApp(const MyApp());
}
```

`guardCodepush` watches the first screen:

| What happens | What it does |
|---|---|
| The first frame is on the screen and two seconds pass without a framework error | The patch counts as healthy |
| A widget or rendering error comes before that | The patch is dropped and the release runs |
| Any error, at any time | It is reported with the number of the patch, and passed on to the handlers your app had |
| The launch before this one crashed | The crash is reported, and the patch is dropped when it reached the crash limit |

Set your own error handlers before `guardCodepush`, or call the ones that were there from yours.

On Android 11 and later the plugin reads how the last process ended before the Flutter engine starts, so a patch that crashed does not run a second time. It needs no permission.

In an app built with plain Flutter, such as with `flutter run`, all of this does nothing.
