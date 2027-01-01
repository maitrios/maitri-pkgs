# Releasing maitri packages

## A maitri release

1. In maitrios/maitri: land on `main`, set `version`, tag and push the tag (`git tag vX.Y.Z && git
   push origin vX.Y.Z`). Do not publish the GitHub release yet.
2. Here:

   ```bash
   scripts/bump-maitri vX.Y.Z        # pins maitri + maitri-settings to the tag's commit, commits
   git push origin main              # build-pkgs.yml builds and publishes stable + edge
   ```

   Wait for the workflow, then check `gh release view stable --json assets -q '.assets[].name' | grep
   '^maitri-'`.
3. In maitrios/maitri: `gh release create vX.Y.Z --generate-notes`. Its ISO build waits for the
   stable channel to carry `maitri X.Y.Z` before baking.

## Repackaging the same tag

`scripts/bump-maitri vX.Y.Z --rebuild` bumps `pkgrel`.

## Pre-releases

Tag `vX.Y.Z-rcN` in maitri; `bump-maitri` writes the attached `X.Y.ZrcN` form so pacman sorts it
before the final release.

## Edge

Automatic: every push to maitri `main` rebuilds `maitri-dev` and `maitri-settings-dev` onto `edge`
(`build-edge-dev.yml`). Trigger it by hand from the Actions tab if a dispatch was missed.

## Secrets and settings

- `MAITRI_GPG_PRIVATE_KEY` (secret): the maitri signing key, imported only in publish jobs.
- **Settings → Actions → General → Allow GitHub Actions to create and approve pull requests** has to
  be on, since `update-packages.yml` opens its PRs with `GITHUB_TOKEN`.
- In maitrios/maitri: `MAITRI_PKGS_DISPATCH_TOKEN` (secret), a fine-grained PAT with
  `contents: write` on this repo, used by `notify-pkgs.yml`.
- `MAITRI_PKGS_R2_BUCKET` (variable) and `MAITRI_PKGS_R2_ACCESS_KEY_ID`,
  `MAITRI_PKGS_R2_SECRET_ACCESS_KEY`, `MAITRI_PKGS_R2_ENDPOINT` (secrets): the R2 mirror behind
  pkgs.maitri.k7.dev. Without the variable the publish jobs skip the mirror.
- `MAITRI_CI_APP_ID` (org variable) and `MAITRI_CI_APP_PRIVATE_KEY` (org secret): the `maitri-ci`
  App, Contents: read on maitrios. Builds use its token to fetch maitrios' own sources once the repos
  are private (`.github/maitrios-sources.sh`); the token is dropped before any `build()` runs.
  Without the variable the sources are fetched anonymously.
- `MAITRI_GATEWAY_URL` (org variable, `https://pkgs.maitri.k7.dev`): when set, CI's pacman reads
  `[maitri]` through the gateway with a short-lived token from the job's OIDC token
  (`.github/gateway-token.sh`); otherwise it reads the GitHub releases.
