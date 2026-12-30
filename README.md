# Patchlane SDK

What a Flutter app needs to take code push patches from [Patchlane](https://patchlane-web.digitalglobalgrowth.com).

An app adds one package. The others come with it.

```yaml
dependencies:
  patchlane_flutter:
    git:
      url: https://github.com/Patchlane-app/patchlane-sdk.git
      ref: v0.11.1
      path: packages/patchlane_flutter
```

The lines for `main.dart` and the Android setting are in the guide: [Add Patchlane to your app](https://patchlane-web.digitalglobalgrowth.com/docs/add-to-your-app/).

| Package | What it does |
|---|---|
| `patchlane_flutter` | The one an app names. Marks a patch as healthy once the app has drawn with it, drops one that breaks the app, and reports errors and crashes |
| `patchlane_client` | Asks for patches, checks their signatures and stores them |
| `patchlane_diff` | Rebuilds a patched library from the one in the release |
| `dynamic_modules` | The door to the engine. It does nothing in an app that Patchlane did not build |

## What it sends

The app ID, the build, the platform, the patch that runs, and a random number the app makes for itself, so that a rollout can go to a share of the phones. It is not a hardware ID, and a new install makes a new one. With `guardCodepush`, the report of an installed patch also carries a proof from the hardware of the phone (Android key attestation, Apple App Attest) that the phone and the app are real, so that nobody can make up installs. It needs no setup. With `guardCodepush`, the text and the stack trace of errors go too.

## What it trusts

Only patches signed with your own key. The public keys are in your app, the private one stays with you or, sealed, with your builds. A patch with another signature is refused, also when it comes from our server.

## Versions

Use a tag, not a branch. One tag covers all four packages.

## Licence

See [LICENSE](LICENSE). `dynamic_modules` has [its own](packages/dynamic_modules/LICENSE).
