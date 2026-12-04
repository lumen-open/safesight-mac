<!-- SPDX-License-Identifier: Apache-2.0 -->
# Taking SafeSight Mac on

What any team or organization taking SafeSight Mac on needs to know: the licence and its paperwork, the third-party pieces, how to rebrand it, what has to be set up again under your own accounts, what isn't in this repository yet, how it fits your own privacy policy, and the open questions that come with it. For how the parts work, read [ARCHITECTURE.md](../ARCHITECTURE.md) first. For what isn't built or proven yet, read [KNOWN-GAPS.md](KNOWN-GAPS.md).

Written 19 November 2026, while the project is an early preview. On `main`: the screen cover, built and tested in the lab; the Testing edition for helpers, the only thing helpers are offered; the keyholder page; the website, live at <https://lumen-open.github.io/safesight-mac/>; and the terms. The lock's core logic is built and tested on CI, but only on the `keeper-core` branch and the pull requests stacked with it (#1, #3 and #22), which aren't merged and wait for a second reader; `main`'s `keeper/` is a stub. Nothing has been signed, shipped or reviewed by anyone independent.

## 1. Licence and sign-off

- **Apache License 2.0** for everything in the repository ([LICENSE](../LICENSE), [NOTICE](../NOTICE)). You may use, change and ship it, commercially too, without asking. Keep the licence and NOTICE with what you ship, and mark files you change. The licence includes a patent grant from each contributor.
- **The name is not licensed.** Apache-2.0 grants no trademark rights, and the project's rule is that a fork uses its own name, identifiers and signing keys. The name "SafeSight Mac" has not had a trademark check.
- **Every commit is signed off** under the [Developer Certificate of Origin](../DCO). On 19 November 2026 `tools/check-signoff.sh` passed for every commit on `main` and on every open branch, and CI refuses any commit without a `Signed-off-by` line.
- **Copyright** is held by "The SafeSight Mac authors". So far every commit comes from one contributor account. Apache-2.0 is enough to adopt and ship the project. Owning the copyright outright, or relicensing, would need a separate written agreement with the contributors.
- **Built with AI help.** Most of the code was written by AI agents at the maintainers' direction, and the README says so. How that bears on copyright differs by country, so it's worth a line in your lawyer's review.
- **The free-forever core** ([CORE.md](../CORE.md)) is a public promise, not a licence term: the screen cover, the lock, the keyholder and updates stay free, and payment can never weaken or unlock anything. Anyone continuing under this name should keep it.

## 2. Third-party pieces

| Piece | Licence | Where it's recorded | What you must do |
|---|---|---|---|
| The detector's code, from the project's own lab build | Apache-2.0 | NOTICE; a header in each vendored file | Nothing beyond the licence |
| Model: nsfw-image-detection-384 by Marqo | Apache-2.0 | `models/cards/marqo-vit-tiny-384.json` | Attribution, licence text |
| Model: NSFWJS MobileNetV2 by Infinite Red | MIT | `models/cards/nsfwjs-mobilenet-v2.json`, `LICENSES/upstream-nsfwjs-MIT.txt` | Keep the MIT notice with the model |
| Model: Private Detector by Bumble | Apache-2.0 | `models/cards/bumble-private-detector.json`, `LICENSES/upstream-bumble-private-detector-Apache-2.0.txt` | Attribution, licence text |
| The keeper's Rust crates (on the `keeper-core` branch): arkworks, RustCrypto, `x25519-dalek`, `zeroize`, 64 crates in all | MIT, Apache-2.0 or BSD-3-Clause | `keeper/Cargo.toml`, `keeper/Cargo.lock`, `docs/STEP-2-STATUS.md` on that branch | Ship their notices with the keeper binary (no notice file exists yet) |
| Keyholder page, website | No dependencies | — | — |

About the models:

- **No weights are in git.** `tools/models/fetch_upstream.py` downloads them from their official sources at pinned revisions and refuses any byte that doesn't match its pins (`tools/models/pins.json`). Each card records the source, the revision, every file's hash and the training data as its makers describe it. None of the three publishes its training images, and no sample images were downloaded.
- **The NSFWJS weights come straight from the MIT upstream**, not from an AGPL-licensed browser extension that also carries a copy.
- **Shipping the app means redistributing the models.** `tools/make-app.sh` copies `NOTICE`, `LICENSE` and `LICENSES/` into the app (`Resources/notices`) beside the models, and the app shows them in full under Acknowledgements in its menu. An upstream licence added to `LICENSES/` is shipped and shown with no further change.

The licence policy for new dependencies: Apache-2.0, MIT, BSD, ISC or similar; nothing under GPL, AGPL or a non-commercial licence ([CONTRIBUTING.md](../CONTRIBUTING.md), `tools/check-licences.sh`).

## 3. Rebranding

### The name

| Where | What to change |
|---|---|
| `Sources/SafeSightMacCore/AppText.swift` | `productName`. Every piece of the app's own text reads the name from here, and a test fails if the name is written anywhere else in the Swift code |
| `README.md` | The promise must match `AppText.honestPromise` word for word; a test compares them |
| `packaging/Info.plist` | `CFBundleName`, `CFBundleDisplayName`, the copyright line |
| `keyholder/core.js`, `keyholder/src/page.html`, `keyholder/src/page.js` | The name the passkey shows, the title and the page's sentences. Rebuild `index.html` afterwards; its published hash changes |
| `site/index.html`, `site/terms.html`, `site/check.mjs` | The pages, and the check's list of allowed link hosts |
| `packaging/Testing-Info.plist`, `docs/TESTING-EDITION.md` | The Testing edition's name. Its identifier must still end in `.testing`, and `tools/check-testing-edition.sh` checks its name |
| `README.md`, `site/index.html` | They recommend SHIFT's free Content Filter for phones, a product the authors aren't affiliated with. Keep it or change it as you see fit; `site/check.mjs` lists the link's host |
| `NOTICE`, `CORE.md`, `SECURITY.md`, `TERMS-AND-RISKS.md`, `docs/PRIVACY.md` | The name and "The SafeSight Mac authors" |

### Identifiers

| Identifier | Where | Notes |
|---|---|---|
| The app's own names: code stem, development switches, the keeper's launch file, queue labels, settings keys, and the app's file and folder names (models folder, compiled-model list, notices folder, lab files) | `Sources/SafeSightMacCore/Identifiers.swift`; the Testing edition's own (its watchdog queue, its stall note file) in `Sources/SafeSightMacTestingEdition/TestingIdentifiers.swift` | The app's Swift code reads these from there; a test keeps their values and fails if one is written out anywhere else. Not in them: the detector's bundle file names (`bundle-manifest.json`, `manifest.json`, `manifest.sig`), which belong to its format, and the lab harness's input and output files |
| Bundle identifier | `tools/make-app.sh` takes it as an argument | None has been chosen, so pick your own reverse-domain prefix |
| The keeper's launch file, `<prefix>.safesightmac.keeper.plist` | `Identifiers.Keeper`, read by `Sources/SafeSightMacWatcher/PracticeState.swift` | Any prefix is accepted already; the `safesightmac` stem must match the keeper's launch label once it exists |
| Executables and packages | `Package.swift` (`safesight-mac`, `safesightmac-harness`, `safesightmac-hello`), `keeper/Cargo.toml` (`safesightmac-keeper`), `.github/workflows/build-release.yml` | Rename together |
| Development switches | `SAFESIGHTMAC_LAB`, `SAFESIGHTMAC_MODELS` (lab builds only), `SAFESIGHTMAC_COVER_FORM`, in `Identifiers.Switch`; `Package.swift` names the build flags itself, and a test checks it names the same ones | Developer-facing only |

**Don't rename the format tags** inside data: the keeper's record tag `SSMK`, the keyholder codes' tag `SM`, and the detector's `kestrel-*` format names. They identify file and wire formats, not the brand. Renaming them breaks compatibility and counts as a change to the lock.

### The look

- **Covers, the way-out line and the repair card:** every colour is in `CoverTheme` (`Sources/SafeSightMacCover/Theme.swift`), light and dark. Tests require covers to stay opaque and neutral (a brand colour on a cover is a bad idea: it should feel calm), words at a contrast of at least 7:1 and key-cap letters at least 4.5:1.
- **Keyholder page:** `keyholder/src/page.css`. The build writes the page's content security policy and a new hash.
- **Website:** colour variables at the top of each page's style block. After a CSS change, put the new hash from `node site/check.mjs --print-csp` in that page's policy.
- **Icon:** the menu-bar item uses a system symbol; there's no custom artwork yet.

## 4. What must be set up again under your own accounts

Nothing has shipped and no Mac holds the lock, so today every identity below can change for free. After the first lock release, several of them are built into the lock, and changing them waits each owner's own wait plus 2 days or makes people enrol again.

| What | Why it matters | Cost of changing later |
|---|---|---|
| **Apple Developer Program** (as an organization) and a **Developer ID** certificate, with Apple's **notarization** | macOS checks the signature; the lock checks the Team ID | A Team ID change is a change to the lock |
| **Two hardware signing tokens**, a working one and a backup kept elsewhere, each with a Developer ID certificate and a release-manifest key | A maintainer signs only what public CI built; CI never holds a signing secret | Both manifest keys are built into the lock from version 1.0 |
| **GitHub organization and repository** | Today `lumen-open/safesight-mac`. Turn on private vulnerability reporting, protect `main` (the `check` workflow must pass) and `v*` tags, and allow Actions. Releases and their build-provenance statements come from here | The app's release host name is an ordinary change |
| **The keyholder page's web address** | Not chosen. A passkey belongs to one host name, and on a shared `github.io` host every site of the same account shares it, so use a dedicated host name you control and set `PINNED_ORIGIN` in `keyholder/core.js` | Once built into the lock, a new address makes every keyholder enrol again |
| **Website domain and hosting** | Live on GitHub Pages at `lumen-open.github.io/safesight-mac`, published by `.github/workflows/pages.yml`; no custom domain | Ordinary |
| **Browser extension stores**, if the extension is built | Chrome Web Store, Edge Add-ons, Mozilla's add-on signing; Safari's copy ships inside the app | Ordinary |
| **Security contact** | GitHub's private vulnerability reporting today; a project mailbox is planned | Ordinary |
| **Time-signal mirrors** | No account, but the list (at least two independent operators) must be chosen before the lock ships | Built into the lock |
| **Independent outside review** | Required before version 1.0: a Mac-security reviewer who has the full source and a locked test Mac | — |
| **Test hardware** | A real Apple-silicon test Mac held by a tester, never anyone's daily Mac. The Hardcore lock's tests need a second Mac beside it | — |

## 5. What isn't in this repository yet

- **The lock.** `main`'s `keeper/` is a stub. The keeper is on the `keeper-core` branch (pull requests #1, #3 and #22), and the opener on the `opener` branch (#6). None is merged: lock code needs a second human reader first.
- **The detector lab.** Converting the models to Core ML with parity checks, the converted model files the sealed hash list expects (`models/watcher-models.sha256`), and the harmless-screen sets behind the false-cover and speed results all live in the project's separate detector lab, which isn't public yet. Code comments call it `v3-detector`; the commands in `docs/STEP-1-STATUS.md` that need it name it `LAB` and `MODELS_DIR`. Without it you can fetch the pinned upstream models but can't rebuild the exact converted files. Ask for it in the handover, or vendor the conversion tools here.
- **The design record.** The decision register, its chapters, three red-team reviews and the research behind the Hardcore lock are in a separate planning repository. Code comments cite its decision numbers (`SD-018` and so on). It comes with the project.
- **Step documents written for the current maintainers.** `docs/STEP-0-OWNER.md` and "What needs the maintainers" in `docs/STEP-1-STATUS.md` list accounts and steps under today's names. Rewrite them for your team.

**Bringing your own model.** The models the detector runs are named in a sealed manifest, not in the code, and a written contract says what a model has to provide. [BRING-YOUR-OWN-DETECTOR.md](BRING-YOUR-OWN-DETECTOR.md) walks through plugging one in and checking it with the conformance kit (`tools/conformance/run.sh`).

## 6. How SafeSight Mac fits your privacy policy

[docs/PRIVACY.md](PRIVACY.md) is SafeSight Mac's own policy. It's written so it can stand alone or become one section of a larger organization's policy.

**What SafeSight Mac itself collects:** nothing. Because of how it's built:

- No account, no email address and no payment, so there's nothing to retain, delete or expose in a breach.
- No analytics of any kind, aggregated or not, and no advertising or marketing use of anything.
- No server. The project receives nothing, not even an internet address.
- The part that reads the screen can't use the network.
- In the Hardcore lock, device management runs on the owner's own Mac and nobody else holds it, with fewer rights than a typical management server: no erase, no app list, no app installs.

**What your policy needs if you adopt it:**

- **A Mac section:** what the Mac app keeps and doesn't keep (the tables in PRIVACY.md), the read-or-send rule, and the three public hosts and what each can see.
- **The Hardcore lock's device management,** if you ship it: that the management server is the keeper on the owner's Mac, and that you don't run it or hold it.
- **Your own flows,** if you add them: accounts, payment, your own release host, website analytics. Those are your data and belong in your policy, described as they really work. They must stay outside the parts that read the screen or hold the lock, and a payment state can never weaken or unlock anything. Adding any of them means PRIVACY.md's "nothing" statements no longer hold for your build, so change them first.
- **Age and ownership:** SafeSight Mac is for people protecting their own Mac, and for parents and guardians protecting a child's account on a Mac they own (a parent setup is being designed). It collects nothing about children either, so children's data rules would apply only to what you add yourself, such as accounts. In a parent setup the parent holds the lever for the child's account; for an adult protecting themselves, nobody does.

## 7. Open design questions you inherit

The design record lists each with its default. The ones that matter most:

**The lock**
- The Hardcore lock on real hardware. Its first trial worked on a virtual Mac: macOS took its settings from a management server running on the Mac itself, with no outside server and no push certificate. Recovery Lock came on, and leaving still worked with that server deleted. Activation Lock and restores from a second Mac need a spare Apple-silicon Mac.
- The keeper's open points: missing fields that block replaying the request journal after a crash, field sizes for some records, a second reader for the cryptography crates, and vectors from the reference time-lock and `age` tools.
- Which macOS mechanism draws the plain shield.
- Whether Stay needs the password (default: no).
- The 7-day wait for administrator tasks, and its closed list of allowed tasks.
- How long a lock weakness stays private after its fix ships (default: 400 days, to protect owners with a one-year wait).
- Whether signing tokens sit with an organization or with people, and who holds the backup.
- Which time-signal mirrors to trust.

**The cover and the detector**
- **The catch rate is not measured.** One sealed measurement is planned before 1.0; until then no accuracy figure may be published.
- Balanced or Either as the default rule. Balanced showed far fewer false covers on 932 harmless screens (8 against 194); what it misses is unmeasured. The shipped cut-off table differs from the values in the design record.
- How long a picture shows before its cover on a real screen, and how long busy pages stay blurred.
- Strict cover mode (nothing unjudged reaches the screen) isn't built.

**The keyholder**
- The page's web address; whether real phones make the right kind of passkey; the approval code is about 440 characters, more than twice the design's estimate.

**Law and policy**
- A lawyer's read: consumer law for a lock the owner chooses, whether anyone has a right to faster removal, Apple's terms for a Mac that manages itself, and whether an organization should hold the project before the lock ships.
- Erasing the Mac is still a way out, said up front. The Hardcore lock is the research toward closing it.
- Browser-store copies of the extension update outside the 14-day public wait.

## 8. Taking one part on its own

| Part | How separate it is | What still ties it |
|---|---|---|
| **Detector** | Its own library (`DetectorCore`, with `Preprocess` and `RegionFinder`), no knowledge of the screen, a written preprocessing spec with vectors, and a written contract for bringing your own model ([BRING-YOUR-OWN-DETECTOR.md](BRING-YOUR-OWN-DETECTOR.md)) | Nothing product-specific beyond comments |
| **Cover layer and covers** | `SafeSightMacWatcher` is pure logic, driven in tests with synthetic frames; `SafeSightMacCapture` and `SafeSightMacCover` are separate targets | Exported as library products (`SafeSightMacWatcher`, `SafeSightMacCapture`, `SafeSightMacCover`) beside `DetectorCore`. `tools/check-no-score-api.sh`, which keeps scores out of the public API, reads only `DetectorCore`'s; the three new products are not yet covered by it. They read their words and names from `SafeSightMacCore`; the practice-state check knows the keeper's launch file name |
| **The lock** | The keeper (on the `keeper-core` branch) is a Rust crate with no Swift dependency; every edge to macOS is a trait with a fake | The watcher's heartbeat and the app's messages are designed, not built |
| **Keyholder page** | One file, no dependencies, documented code formats | Approvals are checked by the keeper |
| **Opener** | Built from the keeper's own core (on the `opener` branch) | Reads the capsule format the keeper writes |

**Recommended before a handover.** Done: the library products (1), one identifiers file for the Swift code (2), and the licence notices in the app (the first half of 5). Still open: the rest of each, and 4, 6 and 7.

1. Export the watcher, capture and cover targets as library products, so a team can take the cover and detector as one package. Done.
2. Gather the identifiers (code stem, launch labels, bundle prefix, development switches) into one identity file that the Swift code, the keeper and `tools/make-app.sh` all read. The Swift code's file exists (`Identifiers.swift`); the keeper (lock code, on its own branch) and the build flags in `Package.swift` don't read it yet, and the bundle prefix is still an argument to `make-app.sh`.
3. Keep the colours in one token file that feeds `CoverTheme`, the keyholder page and the website, with a check that they agree. The app's colours are already in one file (`CoverTheme`), and a test ties the watcher's copy of the cover colours to it; the keyholder page and the website keep their own CSS values.
4. Give the keyholder page one constant for the product name.
5. Copy `LICENSE`, `NOTICE` and `LICENSES/` into the app bundle, and add a third-party notice file for the keeper's crates. The app half is done; the keeper's notice file waits for the keeper.
6. Vendor or publish the model conversion tools, and a public set of harmless test screens.
7. Rewrite the step documents for a team, and publish the design record or a cleaned copy of it.
