# patchlane_client

Asks a Patchlane server for patches, checks their signatures and stores them. A Flutter app uses it through `patchlane_flutter`.

| Method | What it does |
|---|---|
| `start()` | Takes on the stored patch, or drops one that went wrong. No network |
| `checkForUpdate()` | Asks for a newer patch and stores it. A network error answers `none` |
| `install(bytes)` | Takes a patch from somewhere else, with the same checks |
| `markHealthy()` | Says that the app works with this patch. `guardCodepush` calls it for you |

`CodepushClient.supported` is `false` in an app that Patchlane did not build. There every method returns at once.
