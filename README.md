# releases

Signed, one-line installs for every Nomadware package, served from
**https://releases.nomadware.io**:

```sh
curl -fsSL https://releases.nomadware.io/<pkg>/install.sh | sh
curl -fsSL https://releases.nomadware.io/<pkg>/install.sh | sh -s -- --version vX.Y.Z
```

No toolchain, no account. `install.sh` checks the release's `SHA256SUMS` signature
(`ssh-keygen -Y verify`, key [`keys/nomadware-release.pub`](keys/nomadware-release.pub))
before it reads a single hash, then installs to `~/.local/bin` (or `/usr/local/bin` as
root, or with `--system` via sudo). `--dry-run` changes nothing; `--binary PATH` installs a
local file; everything after `--` runs the installed binary.

A package with a setup step (`post_install` in [`packages`](packages), e.g. waker's
`setup`) gets it once the install succeeded: on a terminal, `install.sh` asks
`Set up <pkg> now? [Y/n]` and runs `<installed path> setup` with the answer and its input
from `/dev/tty` (under `curl | sh` the script is stdin). No terminal, `CI` or
`NONINTERACTIVE` set, or `--no-setup`: it prints `Next: run '<path> setup' …` instead.
Args after `--` replace the step (that run is the next step). A failed step is reported
with the command to rerun, and the installer still exits 0: the install itself succeeded.

A package with an upgrade step (`post_upgrade`, e.g. ephedra's `node restart`, which moves a
running `eph-node` onto the new binary) gets it only when `install.sh` replaced an existing
binary: never on a fresh install or a rerun of the same build. It runs `<installed path>
<args>` with no prompt, stdin closed and its output on stderr; a failure is reported on one
line with the command to rerun, and the installer still exits 0.

This repo is the one publisher every package goes through: public packages from their
own GitHub Actions (the action in [`action.yml`](action.yml)), private ones from the box
(`bin/publish`). Same signing, same layout, same installer.

## Layout

| Path | What |
|---|---|
| `bin/publish` | sign → upload `<pkg>/<tag>/` (immutable) → read back over the public URL → `<pkg>/install.sh` → `<pkg>/latest` last → regenerate the index. Its header is the spec |
| `bin/render-install` | `templates/install.sh` filled in for one package |
| `bin/render-index` | `index.html` + `index.json` from every package's latest release |
| `templates/` | the installer and the index page (Nomadware tokens, Geist, no JS, no external request) |
| `packages` | every package: name, binary, one-line description, optional public source repo, optional post-install step, kind, story, optional post-upgrade step, in index order |
| `config.env` | public base URL, bucket, R2 endpoint |
| `keys/` | the signing key's public half |
| `site/` | the page's own fonts (Geist, OFL) and favicon set (copied from nomadware.io's `apps/marketing/public`), uploaded to `_assets/` |
| `action.yml` | the composite GitHub Action wrapping `bin/publish` |
| (no bucket here) | the R2 bucket `nomadware-releases` and its custom domain live in Nomadware.io's `infra/terraform/r2.tf`, whose Cloudflare token already holds R2 Edit (no second account-wide R2 key on the box) |
| `infra/github/` | this repo's ruleset: CI's `check` is the required check |
| `secrets/` | the signing key and R2 tokens, age-encrypted ([`secrets/README.md`](secrets/README.md)) |
| `test/` | installer and publisher tests: a `file://` release home, a stand-in bucket |

Bucket layout:

```
<pkg>/<tag>/<binary>-<os>-<arch>   linux|darwin × amd64|arm64; written once, never rewritten
<pkg>/<tag>/SHA256SUMS(.sig)       the signed checksums
<pkg>/<tag>/install.sh             the installer as of that release (pins a key era)
<pkg>/install.sh, <pkg>/latest     the only objects ever overwritten (max-age=60); latest is one tag line
index.html, index.json, _assets/   the index, regenerated on every publish
```

## Publishing a release

**A public package** (its CI builds it): in the release workflow, after the build, put the
binaries in one directory named `<binary>-<os>-<arch>` and add

```yaml
- uses: fum4/releases@<full commit sha> # v1  (pin the sha: this step holds the signing key)
  with:
    package: waker
    version: ${{ github.ref_name }}
    dist: dist/release
    signing-key: ${{ secrets.RELEASES_SIGNING_KEY }}
    r2-access-key-id: ${{ secrets.R2_RELEASES_ACCESS_KEY_ID }}
    r2-secret-access-key: ${{ secrets.R2_RELEASES_SECRET_ACCESS_KEY }}
```

The three secrets come from this repo: `mise run secrets:gh-push -- fum4/<repo>` (never
typed by hand). The job runs on the tag push only, never on `pull_request`.

**A private package** (built on the box): from its own release task,

```sh
mise -C ~/code/releases run publish -- <pkg> <tag> /abs/path/to/dist
```

reads the same secrets in memory from `secrets/publish.env.age`. Add `--dry-run` to see
every upload without touching the bucket.

A failed run is safe to rerun: uploaded objects are skipped when identical and refused
when not, and `latest` moves only after the whole release reads back verified. Two
packages publishing at once can leave the index one release behind:
`mise run publish:index` rebuilds it from the bucket.

## Adding a package

1. A line in [`packages`](packages): `name | binary | description`, plus `| https://github.com/fum4/<repo>` for a public package (the index links it by the name; a private one leaves it empty). A package with a first-run setup adds `| <args>`, the arguments its own binary takes (waker: `| setup`): words of lowercase letters, digits and dashes only, never shell (`bin/render-install` refuses anything else); the installer offers it as above. A private package with one keeps the empty source column: `name | binary | description | | setup`. A step to run after an upgrade (ephedra: restart its running node) goes in column 8, `post_upgrade`, under the same rule: `name | binary | description | | | | | node restart`.
2. Its build emits `<binary>-<os>-<arch>` for the platforms it supports (any of the four).
3. Public repo: `mise run secrets:gh-push -- fum4/<repo>`, add the repo to
   `secrets/README.md` § Package repos' Actions secrets, add the step above.
   Private: call `mise run publish` from its release task.
4. Its first publish puts it on the index.

A **legacy** package (no longer developed) skips all of that: add `| https://github.com/fum4/<repo> | | legacy | <blog story URL>` to its line (the empty column is post_install, which a legacy package never has). It is listed in the index's Legacy section, its download links (`.dmg` / `.AppImage`) are read from the repo's latest GitHub release each time `bin/render-index` runs (a failed fetch fails the render), and it is never published to the bucket.

## Checks

CI (`.github/workflows/ci.yml`, job `check`, the ruleset's required check) runs
`mise run lint` (shellcheck, the rendered installer included), `mise run tf:check` and
`mise run test`. The box's `pre-push` runs lint + tf:check as fast feedback.

## Desktop packages

Set column 6 of `packages` to `desktop` for an actively maintained CLI + macOS app.
Its distribution directory contains the CLI binaries above plus the required
`<binary>-darwin-universal.dmg`. Apple Developer ID signing and notarization are separate from publisher checksum
signing. oh-my-disk currently defers Apple notarization; its DMG is ad-hoc signed.
Catalogue cards show package names without package icons or notarization notices.
This publisher includes
that DMG in the signed checksums, immutable uploads, read-back verification, and
release catalogue. Its asset has `kind: desktop` in `index.json`; CLI assets have
`kind: cli`. The shell installer continues to install only the CLI.

`oh-my-disk` is the first desktop package. It appears in the existing releases
page after its first successful publish; it has no separate documentation page.
