# Contributing

Ideas, bug reports and pull requests are welcome.

- A small fix: open a pull request. A new feature or a bigger change: open an issue first,
  so we agree on the approach before you spend time on it.
- One pull request per feature or fix, branched from `main`; it is squash-merged.
- Run the checks before opening it: the list is in [README → Checks](README.md#checks); how the
  code is laid out is in [AGENTS.md](AGENTS.md).
- Every pull request gets an AI review from [CodeRabbit](https://www.coderabbit.ai). Treat its
  comments as suggestions; the maintainer decides. If no review appears, comment
  `@coderabbitai review`.
- Not every pull request gets merged: Shepit stays small on purpose. If yours is declined, the
  reason will be in the thread, and the idea may still land in another form.

## Versions and releases

The version is `X.Y` or `X.Y.Z`, by [Semantic Versioning](https://semver.org): `CFBundleShortVersionString`
in `app/Info.plist`, and the release's tag `vX.Y` or `vX.Y.Z`. What it promises is Shepit's public
surface, what people and their scripts rely on:

- the `call` command (its flags, and the output a script reads) and the `callrec://` links;
- the calls folder: its layout and file names (`transcript.txt`, `summary.md`, …);
- the settings, the install (`install.sh`, `shepit-setup`) and the update path (`stable`, the tap).

Which number goes up, compared with the last release:

| The release has | Version | For example |
|---|---|---|
| Fixes only: nothing new to learn, nothing to do | patch: 0.6 → 0.6.1 | Update hangs; a crash; a wrong translation |
| Something new or changed, or it asks something of the user (a new permission, a big download, a step to take) | minor: 0.6 → 0.7 | install with Homebrew; the call language detected by default |
| A change to the public surface that breaks what worked (a folder renamed, a flag removed) | minor while the version is 0.x, major from 1.0 | the calls folder in a new layout |

The highest row that applies wins. A breaking change also needs a migration, or at least a line at
the top of the release notes saying what to do. 1.0 is the promise that the surface above stops
breaking without one; it comes when the maintainer decides.

Rules:

- Every move of `stable` is a release with a new version: two different builds never share one.
- The version changes in the last pull request before the release, "Version X.Y", merged after
  everything it releases. The release is cut from that merge commit.
- A tag never moves and is never reused: clones, the Homebrew formula (its sha256) and the release
  notes point at it. A broken release is fixed by the next patch.

A release, from `main` pulled after that merge:

1. Run the checks ([README → Checks](README.md#checks)).
2. `git push origin main:stable`, then `git tag vX.Y && git push origin vX.Y`.
3. `gh release create vX.Y --title "Shepit X.Y"` with notes for people who use Shepit, not for
   developers: sections **New**, **Changed**, **Fixed**, each line saying what changes for them,
   with its PR (`#N`), then **Install** (the commands, and how to update an install). As in
   [0.5](https://github.com/best-username/shepit/releases/tag/v0.5).
