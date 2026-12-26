# ML model releases

The app accepts new artifact revisions only through its signed remote catalog. Each release must
use a compatibility recipe that ships with the app. Keep the model ID stable for a weight update,
and increment `descriptorVersion` by one. A new tokenizer, preprocessing pipeline, runtime shape,
capability, or compatibility recipe requires an app update.

## Candidate archive

A GitHub release with an `ml-model-*` tag must include `ml-release-candidate.tar.gz`:

```text
source-repository-revision.txt
models/<model-id>/release-manifest.json
models/<model-id>/artifact-manifest.json
models/<model-id>/<one .mlmodelc or .mlpackage tree>
models/<model-id>/<declared runtime resources>
evidence/<model-id>.json
qualification/<model-id>.json
notices/<model-id>.txt
retired-models.json (optional)
ml-features.json (optional)
```

Use the schemas in this directory for the release manifest, release approval, and qualification
report. The artifact manifest must list every runtime file with its exact byte count and SHA-256.
The notice hash in the release approval must match the corresponding notice file.

The release manifest must match a shipped recipe. Its role determines the required qualification:

- `dualEncoder` needs `searchQuality`, `tokenizerCompatibility`, `modelTokenizerPair` and a positive
  `textP95Milliseconds`.
- `regionEmbedder` needs `faceQuality` instead of those four fields. The catalog omits the optional
  qualification summary for this role because existing readers require a text time in that summary.

Both roles need the remaining gates and measurements, including a run on a physical iOS device.
Use a new output directory outside the source directory for each face conversion, even after a failure.

The release workflow rejects links, hidden files, archive traversal, undeclared sidecars, mutable
source revisions, incomplete rights, failed device gates, and contracts that the app does not know.
It merges the candidate with the current signed catalogs and publishes a new monotonic sequence.

Apps refresh the signed catalog after launch, on foreground entry, and every 15 minutes while
Smart Search is active. They adopt a compatible revision for the selected model ID without an app
update. A new descriptor version causes a clean semantic reindex. Existing verified model bytes
remain active until the replacement passes download, verification, and runtime loading.

## Local preparation

The production workflow supplies the previous signed active pair and the next sequence. A local
dry run for the first catalog uses this form:

```bash
xcrun swift scripts/prepare-ml-model-release.swift \
  --signing-seed /secure/catalog-mldsa87.seed \
  --output /safe/release-output \
  --bucket encrypted-memories-models \
  --base-url https://models.oncloud.at/models/ \
  --candidate-root /qualified-candidate \
  --evidence-dir /qualified-candidate/evidence \
  --qualification-dir /qualified-candidate/qualification \
  --notices-dir /qualified-candidate/notices \
  --repository-revision 0123456789012345678901234567890123456789 \
  --released-at 2026-08-25T20:00:00Z \
  --catalog-sequence 1 \
  --model siglip2-base-patch16-256=/qualified-candidate/models/siglip2-base-patch16-256
```

The command creates signed V1 and V2 catalogs, a paired history manifest, provenance, an SPDX
SBOM, model license text, and an idempotent R2 publication script. It does not change remote state.
The tool signs only with a seed whose public key is in the trusted key list (see Catalog signing keys).

## Activation contract

Catalog files and release manifests use immutable paths under
`catalog-history/<pair-sha256>/`. Model artifacts use immutable paths under
`models/<model-id>/<revision>/`.

`active-pair.json` is the only mutable activation object. The publisher uploads every immutable
object with conditional PutObject and `If-None-Match: *`. A retry accepts an existing object only
after it matches the expected byte count and SHA-256. The publisher then performs one PUT for
`active-pair.json`. The pointer uses `Cache-Control: no-cache, max-age=0, must-revalidate`.
Immutable objects use a one-year immutable cache policy.

The pointer contains one signed payload. The payload names the pair, catalog sequence, exact
content-addressed paths, byte counts, and SHA-256 values. Clients verify the pointer signature,
HTTPS host, path, size, hash, catalog signatures, and monotonic sequence before use. A failed
download keeps the last verified pair. Pair files use a pair-specific cache directory, and the
local pointer changes last.

The publisher uses the macOS runner's Python 3 standard library for signed R2 requests. It does
not use the preinstalled AWS CLI or rclone for immutable writes. Required variables are
`R2_ENDPOINT`, `R2_ACCESS_KEY_ID`, and `R2_SECRET_ACCESS_KEY`.

The root `catalog-v1.json` and `catalog-v1.sig` stay the files that production serves since July
2026. No publish or rollback writes them, because shipped apps verify them only with the legacy
Ed25519 key, and nobody can sign with that key. Shipped apps reject a pointer that a new key signs
and keep using the root catalog-v1 or their last verified copy. They get no model update. The
publisher refreshes the no-cache V2 mirrors and activates `active-pair.json` last.

## Modular catalog

A model package holds a text side and an image side. The modular catalog (`catalog-v3.json`) lists
the parts of each model, so that a device can install only the parts that it needs. It has its own
signed pointer, `active-v3.json`, with the same ML-DSA-87 key list
(the pointer payload has `schemaVersion` 3). A reader keeps its own rollback watermark for it. The
current pointer `active-pair.json` and the current catalog document stay as they are: the pointer keeps exactly five objects and the catalog keeps
`schemaVersion` 2. Shipped apps never read the modular files.

Roles of a part:

- `full`: the complete package. It is always the artifact set of catalog-v2, byte for byte, and
  every model keeps its `full` part: a reader that wants the complete package always finds it.
  A complete install serves both roles below.
- `text`: the text model and its tokenizer.
- `image`: the image model. It carries no tokenizer.

The tool writes the modular catalog only with `--modular-catalog`. Without the flag the output is
the same as before. Both documents come from one run with one sequence number:

```bash
xcrun swift scripts/prepare-ml-model-release.swift ... \
  --modular-catalog \
  --part example-model:text=/qualified-candidate/parts/example-model/text \
  --part example-model:image=/qualified-candidate/parts/example-model/image
```

`--previous-catalog-v3`, `--previous-signature-v3` and `--previous-pointer-v3` pass the last modular catalog, its signature and its signed pointer. A model that
this run does not change keeps its parts. A model that this run changes keeps only its `full` part,
because a part is a conversion of one model revision.

A part directory holds the converted files, the converter's `artifact-manifest.json` (every file
with its byte count and SHA-256) and a `part-manifest.json` (`part-manifest.schema.json`). The part
manifest names the model, the role and the source revision, and the measured agreement of the part's
vectors with the full package. The tool refuses a part below any of these thresholds:

- minimum cosine at least 0.99, top-1 agreement at least 0.95, mean top-10 overlap at least 0.97, and
  the overlap of the worst language group at least 0.93;
- model class `large` (a multilingual model): at least 150 queries in at least 12 language groups;
- model class `small` (a model for one language): at least 50 queries. Each recipe in
  `catalog-compatibility.json` names its class (`modelClass`; every run of the tool, with or without
  `--modular-catalog`, refuses a recipe file without a known class, and no output byte changes), and the manifest must name the same
  class; the tool refuses a manifest of another class or without one.

A part needs a capability that its recipe offers: a text part needs `textEmbedding` and an image part
needs `imageEmbedding`. The tool and the verifier refuse every other part, as the reader does.

Example of a `part-manifest.json` of a text part of a large model:

```json
{
  "schemaVersion": 1,
  "modelID": "example-model",
  "role": "text",
  "sourceRevision": "0123456789012345678901234567890123456789",
  "parity": {
    "queryCorpusRevision": "89abcdef0123456789abcdef0123456789abcdef",
    "modelClass": "large",
    "queryCount": 545,
    "languageGroups": 17,
    "minimumCosine": 0.999,
    "top1Agreement": 0.972,
    "meanTop10Overlap": 0.975,
    "worstGroupTop10Overlap": 0.957
  }
}
```

`sourceRevision` of a part is the source revision of the release manifest. When the conversion has
another source, the part manifest adds `conversionSource` (`<repository>@<commit>`, for example
`example-org/example-model@0123456789012345678901234567890123456789`); `sourceRevision` and the
`revision` of the artifact manifest are then that commit. A part gets its own immutable revision
(`t1-…` for text, `i1-…` for image). The revision is a hash of the model, the role, the source, the
conversion source, the measured parity and the file hashes, so the same inputs always give the same
revision and other evidence gives another one. The files live at
`models/<model-id>/<part-revision>/`. The run writes `part-evidence-v1.json` beside the other release
metadata: the evidence of the parts that it supplied, the pair ID of the release (`release`), and the
parts that it carried over, each with the release that holds its evidence (`evidenceRelease`). A run
that carries parts needs the previous file (`--previous-part-evidence`); the tool checks that the file
belongs to the release that the previous pointer names, and refuses the run before it signs or writes
any modular file. A carried part keeps the hash of the evidence file that it points to, and the
publication script checks those files in the bucket, too. `provenance-v1.json` lists
the text and image parts of each model; the SBOM lists models only, because a part is a conversion of
its model and not a separate package. The publication script checks that each carried part is still in
the bucket before it writes any mutable object.

Publication order: immutable objects (model files, part files, catalog history), then
`active-pair.json`, then `active-v3.json`. `scripts/verify-ml-release-pair.py <dir>` checks that the
modular catalog says the same as the current catalog (models, fields, sequence, `full` artifacts),
that every part file URL is below the origin of the full artifacts, and that the modular pointer
names the same pair. `--modular-pointer <file>` checks a downloaded pointer.

Not covered yet: the release workflow, the rollback and the deactivation scripts handle only the
current pointer; a rollback or a deactivation leaves `active-v3.json` as it is. Do not publish a
modular catalog before they handle `active-v3.json` too.

## Catalog signing keys

`Packages/EncryptedMemoriesKit/Sources/MLSearchAppleAdapter/Resources/ml-catalog-keys.json` is the
one list of trusted keys for the apps, the release tools, the verifier and the workflows. Each entry
has an algorithm id (`ed25519` or `ml-dsa-87`) and a base64 public key. A catalog, a detached
signature or a pointer is valid when any listed key of its algorithm verifies it. A detached
signature file holds `{"algorithm": ..., "signature": base64}`; the pointer carries `algorithm` next
to `signature`.

The `ed25519` entry is a bridge, not a normal key. Its private key is lost and a copy may exist. The
entry lists `documents`: the SHA-256 of the published root catalog-v1.json. The apps and tools accept
it for that document only. The first V2 pair carries the same models as that catalog, signed with
ML-DSA-87. When the app update that reads the V2 pair has spread, a later app update deletes the
`ed25519` entry and changes nothing else.

Create the keys (the owner does this; nobody else sees a seed):

1. Run `xcrun swift scripts/generate-ml-catalog-key.swift active.pub` and again with `reserve.pub`.
   Each run prints one 32-byte seed as base64 and writes the public key to the named file.
2. Store each seed in Proton Pass. Store the active seed as secret `ML_CATALOG_MLDSA87_SEED_BASE64`
   in the `ml-model-production` and `ml-model-preview` environments. Keep the reserve seed offline.
3. Add both public keys to the list as `ml-dsa-87` entries in a pull request.

The release tool signs with the seed that it gets. To sign with the reserve key, pass its seed to
the tool by hand. The `ML model release readiness` workflow checks by name that the secrets and
variables of `ml-model-production` exist, and that the active seed matches a listed key. It runs on
main once a week and by hand; a pull request that changes the key list gets only a check of the list,
without the environment. It publishes nothing.

Protect both environments in the repository settings: on `ml-model-production` and `ml-model-preview`,
set a deployment policy that allows only the branch `main` and the tags `ml-model-*`. Do not set
required reviewers: the weekly readiness job runs in `ml-model-production` and would wait for a person.
The jobs that read these environments run only for a release event or a manual run from `main`,
never for a pull request.

Never publish a V2 pair signed with the old Ed25519 key, even when a copy of it turns up. New apps
accept that key for one pinned document only, so the sequence chain would start with a pair that they
reject. No V2 pair was ever published in production: the first ML-DSA-87 pair starts the chain at
`catalogSequence` 1, from the branch of the release workflow that finds no `active-pair.json`.

Rotate a key: add the new public key to the list, ship the app, then sign with the new key, and
later delete the old entry. A key rotation changes no catalog format version; V2 stays V2 until its
content changes. `catalogSequence` rises on every publish. A compromised key: delete its entry in an
app update at once and sign with another listed key. Shipped apps trust the legacy Ed25519 key for
ever; the write access to the hosting bucket is their second protection.

## Retirement and restore

`retired-models.json` is optional. It contains `schemaVersion: 1` and a non-empty, unique
`modelIDs` array. Each ID must exist as an active V2 model in the previous signed pair. A retirement
removes the ID from V1 and keeps its immutable artifacts in V2 with `availability: "retired"` and
the next `releaseSequence`. Retired rows remain fully validated but are not selectable.

A retirement-only candidate can omit model directories. A later qualified candidate for the same ID
restores it as active with the next release sequence and the same compatibility recipe.

## ML feature states

`ml-features.json` is optional. It contains `schemaVersion: 1` and an `mlFeatures` map. A key is the
ID of one ML feature, for example `smartSearch`. A value has a `state` (`available` or `paused`) and
an optional `notice` map from a lowercase language code to a text of at most 300 characters. A
`paused` entry needs an English (`en`) text. The catalog holds only data about ML models and ML
features. Sharing, family, plans, prices and entitlements never belong there.

The release tool copies the map into `catalog-v2.json`. Without the file, it keeps the map of the
previous signed catalog. An empty map ends every pause. A candidate with only this file is a valid
release.

Apps from 1.2.0 read the map. A paused feature cannot be turned on and downloads no model. A
feature that runs keeps its index and keeps searching. A missing entry, a missing map, an unknown
state or an entry that the app cannot read means available. Earlier apps ignore the map. An app
that has Smart Search off reads the catalog only while the Smart Search settings are open, at most
once in 15 minutes; until then it uses its last verified copy.

## Shipped app readers

`catalog-compatibility.json` is the release tool's only recipe list. A package test keeps it equal
to `MLModelCompatibilityRegistry` and to the enums in `release-manifest.schema.json`. Change all
three in the same pull request.

The file also lists the strict readers of each channel. A strict reader is an app generation that
rejects the whole catalog when one model uses a recipe it does not know. It also drops retired
models, so a user who selected such a model loses it. Apps 1.0.5 and earlier reject unknown recipes. The production
channel no longer guarantees compatibility with these versions. Apps from 1.1.0 skip unknown recipes and keep a selected retired model.

For each strict reader of the channel, the release tool rejects a catalog that:

- contains a model whose recipe is not in that reader's `recipes` list;
- retires or removes a model that was active in the previous catalog.

Neither channel currently lists a strict reader. The preview workflow passes `--channel preview`. Every other run uses the production channel.

Remove a strict reader only after its apps no longer read the channel. A rollback republishes the
models of an earlier pair at a new sequence and does not apply these checks. Before a production
rollback, confirm that the earlier pair still contains every model that strict readers can select.

To remove the active pair, run `ml-model-rollback.yml` from `main` with the confirmation `DEACTIVATE`
and an empty `source_pair_sha256`. The run first requires the legacy SHA-256 for the root
`catalog-v1.json` and deletes nothing when it differs. It then deletes only `active-pair.json` and
requires HTTP 404 for the pointer and the same SHA-256 for the root again. Apps without an accepted
pair then read the root `catalog-v1` again. An app that accepted a pair keeps it until a pair with a
higher sequence arrives. The root V2 mirrors and the history stay, so the next release continues the
sequence.

## Local preview channel

Preview composition is available only in Debug builds. In Xcode, use the `EncryptedMemories`
scheme for macOS or the `EncryptedMemoriesMobile` scheme for iOS and iPadOS. In the scheme's Run
environment, add `ENCRYPTED_MEMORIES_ML_PREVIEW_BASE_URL` with the configured HTTPS preview
directory ending in `/models/`. Leave the variable unset for production composition.

The preview channel uses separate catalog and Smart Search storage. The preview URL separates app
distribution, but it does not authenticate download readers. Reader authentication requires a
separate server-side access control and credential flow.

## Protected preview environment

Configure the protected GitHub Environment `ml-model-preview` with these values:

- Variables: `ML_MODEL_PREVIEW_BASE_URL`, `ML_MODEL_PREVIEW_R2_BUCKET`.
- Secrets: `ML_MODEL_PREVIEW_R2_ENDPOINT`, `ML_MODEL_PREVIEW_R2_ACCESS_KEY_ID`,
  `ML_MODEL_PREVIEW_R2_SECRET_ACCESS_KEY`.
- Catalog signing secret: `ML_CATALOG_MLDSA87_SEED_BASE64` (the active seed, see Catalog signing keys).

Do not add real values to this repository.
