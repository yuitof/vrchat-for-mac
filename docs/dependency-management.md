# Dependency management in a SHA-256 repository

Status: implemented for fetching (`deps/sources.lock`, `scripts/fetch-deps.sh`); patch
application is planned (it lands with the first patch). Decision record: ADR-0001.

## 1. Constraints (verified 2026-12-11, Git 2.56.1)

| Check | Result |
|---|---|
| `git rev-parse --show-object-format` in this repository | `sha256` |
| Upstream object formats (`dxmt`, `libkrun`, `krunkit`, `FEX`, `Proton`, `virtio-spec`, `steamac`, `steamac-lite`) | all `sha1` |
| `git submodule add <sha1 repo>` inside a sha256 repo | `error: cannot add a submodule of a different hash algorithm` |
| `git fetch <sha1 repo>` into a sha256 repo (prerequisite for `git subtree`, vendoring by merge) | `fatal: mismatched algorithms: client sha256; server sha1` |
| Cloning an empty SHA-256 repository from GitHub | works (`git clone` warns "empty repository"; format `sha256`) |

Git's hash-function transition (interoperability via a translation table, `compatObjectFormat`) is not
usable for mixed submodules here. Do not rely on it until Git documents mixed-format submodules as
supported.

## 2. Strategy

1. **Manifest.** `deps/sources.lock` lists each upstream:
   - `name`;
   - `kind` (`git`, `archive`, `file`, or `git-archive`: a commit fetched into a bare repository
     and saved with `git archive`, for trees whose GitHub archives are rate-limited in CI);
   - URL;
   - the full 40-hex commit (git) or SHA-256 (archive);
   - its role.

   Short hashes and branch names are never used as pins.
2. **Fetch.** `scripts/fetch-deps.sh` creates independent repositories under the ignored
   `external/<name>/`. Each one is `git init --object-format=sha1`, then a shallow fetch of exactly
   the pinned commit, then a detached checkout, then a HEAD-vs-pin check. Archives go to
   `external/archives/`, are verified by SHA-256, and are unpacked to `external/<name>/`. It refuses
   to move a checkout with local changes. `--verify` checks without network access.
3. **Patches** (with the first patch). Patches live in `patches/<name>/NNNN-description.patch`, are
   produced by `git format-patch` in the upstream checkout, and are applied in order by the build with
   `git apply --index`. A patched tree is recorded by a stamp file holding the SHA-256 of the patch
   series, so re-runs are idempotent and stale trees are detected.
4. **Nested upstream submodules** (for example DXMT's `include/native/directx` and `external/nvapi`)
   are pinned as their own manifest entries at the commits the parent records (`git ls-tree`), not
   fetched recursively.
5. **Rust crates.** Cargo's own lockfile and checksums cover crates.io dependencies. Vendored or
   patched crates use `[patch.crates-io]` pointing into `external/`. Use `cargo vendor` for offline
   release builds.
6. **Build-only toolchains.** Archive sources retain their SHA-256 pins. Docker builders follow
   the `fedora:45`, `debian:trixie` and `ubuntu:24.04` release tags (ADR-0028). The guest shader
   helper pins Ubuntu's `llvm-15-dev` package version (ADR-0030). **[V]** `install.sh` resolves each
   tag once per install, logs the digest and exports the digest reference to the build scripts.
   To repeat a build with the same base images, use the logged `*_BUILDER_IMAGE` values as
   environment overrides. Package versions from live distribution mirrors can still change.
7. **CI.** CI runs `scripts/fetch-deps.sh` with a cache keyed by the hash of `deps/sources.lock`. Git
   hosting for this repository must support SHA-256 (GitHub does: the repository was created and
   cloned as SHA-256). Check that CI checkout actions handle SHA-256 (`actions/checkout` support is
   **unverified**; fall back to a plain `git clone`).

## 3. Updating a dependency

1. Pick the new upstream commit, preferably a release tag. Record the tag in the commit message.
2. Edit `deps/sources.lock`. Run `scripts/fetch-deps.sh <name>`.
3. Rebase our patches in the upstream checkout (`git am` / `git rebase`), then regenerate
   `patches/<name>/` with `git format-patch`.
4. Re-check the upstream license (licensing.md).
5. Run the affected milestone tests. Commit the manifest, patches and results together.

## 4. Pins as of 2026-12-11

See `deps/sources.lock`. Relation to upstream releases:

| Name | Pin | Nearest release |
|---|---|---|
| dxmt | `ca4f7fb1` | exactly `v0.81` |
| libkrun | `f6f5811a` | `v1.19.8` + 50 commits (main) |
| krunkit | `5e227fa8` | `v1.3.2` + 5 |
| FEX | `b328dc17` | `FEX-2612` + 45 (latest release tag `FEX-2612.1`) |
| Proton | `e78e1232` | exactly `proton-11.0-3` |
| rutabaga_gfx | 0.1.90 | crates.io release (matches libkrun's `Cargo.lock` checksum) |

Before building (M4 onwards), move build-role pins to release tags where they exist: libkrun
`v1.19.8` or newer. Keep research-role pins at what was studied.
