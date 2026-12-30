# patchlane_diff

Rebuilds a patched library from the one in the release and the difference between them. `patchlane_client` uses it; an app does not name it.

The result is checked against the length and the checksum in the difference, and `patchlane_client` checks it again against the signed patch.
