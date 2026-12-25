# Feature switches

The project can switch off one feature of an installed app, or require a newer build for it. The app reads
one signed file, `feature-switches-v1.json`, from the project server. `feature-switches.json` in this folder
lists the features and platforms that the app understands. A package test keeps it equal to the app.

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
    "duplicateMerge": { "iOS": 400000000, "macOS": "off" },
    "emptyTrash": { "iOS": { "pausedBelow": 400000000 } }
  }
}
```

| Value | Meaning |
| --- | --- |
| No entry | The feature is on. |
| `"off"` | The feature is off in every build. |
| `{ "pausedBelow": N }` | Builds below N are off and say that the feature is paused. Use it while build N is only in a beta test. |
| `N` | Builds below N are off and ask for an update. Use it only after people can get build N on that platform. |

- A missing or invalid file changes nothing. The last valid file stays in effect.
- `sequence` must grow with every publication. The app refuses an older file. Never delete the published file:
  publish a new one without the entry instead.
- An entry that an app cannot read counts as no entry. Unknown top-level fields are ignored.
- A development build ignores N. `"off"` applies to it.
- Uploads, viewing, downloads and restoring have no switch.
- A new action that trashes or deletes photos needs its own feature ID. `DriveSDKBridge` asks for it before the request.
