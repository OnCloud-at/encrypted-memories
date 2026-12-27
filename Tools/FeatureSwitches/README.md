# Feature switches

The project can switch off one feature of an installed app, or require a newer app version for it. The app reads
one signed file, `feature-switches-v1.json`, from the project server. `feature-switches.json` in this folder
lists the features and platforms that the app understands. A package test checks the expected IDs and platforms.

The file is an envelope:

```json
{ "algorithm": "ml-dsa-87", "document": "<base64>", "signature": "<base64>" }
```

`document` is JSON. The signature covers its bytes. The public keys are in `feature-switch-keys.json` of
`MLSearchAppleAdapter`.

```json
{
  "kind": "feature-switches", "schemaVersion": 1, "sequence": 4,
  "features": {
    "duplicateMerge": { "iOS": "1.2.4", "macOS": "off" }
  }
}
```

| Value | Meaning |
| --- | --- |
| No entry | The feature is on. |
| `"off"` | Every version shows “Feature paused”. |
| `"1.2.4"` | Earlier versions show “Update Required”. Version 1.2.4 and later can use the feature. |

- Compare the three decimal parts of `CFBundleShortVersionString` numerically, including for betas and local builds.
  An unreadable version on either side ignores the minimum. An explicit `"off"` still applies.
- The app starts with the stored file. A new pause takes effect after a successful refresh and save.
- A missing or invalid file changes nothing. The last valid file stays in effect.
- `sequence` must grow with every publication. The app refuses an older file. Never delete the published file:
  publish a new one without the entry instead.
- An entry that an app cannot read counts as no entry. Unknown top-level fields are ignored.
- Uploads, viewing, downloads and restoring have no switch.
- A new action that trashes or deletes photos needs its own feature ID. `DriveSDKBridge` asks for it before the request.
