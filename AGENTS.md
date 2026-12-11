# Mac Explorer workspace

- Build and run the headless self-test locally with `./build.sh test` (Apple Silicon `arm64`,
  ad-hoc signed). Build the release DMG and ZIP with `./package.sh`. See
  [the build and release guide](docs/releasing.md).
- The **Mac Explorer arm64 build** workflow runs only by manual dispatch from GitHub Actions or
  `gh workflow run mac-explorer-build.yml --ref main`. On `macos-15` (`arm64`), it runs
  `./build.sh test` (77 `--self-test` assertions), packages the `arm64` DMG and ZIP, verifies
  single-architecture `arm64` Mach-O and ad-hoc signature, and uploads
  `MacExplorer-<version>-macos-arm64` (DMG, ZIP, and `SHA256SUMS.txt`) under **Artifacts** for
  seven days.
- Real SMB discovery/mounting, Finder integration (drag-in, Open With, Show in Finder, Trash/ACL
  behavior), Full Disk Access TCC prompts, `--ui-test`, and any GitHub Release publication stay
  manual on a physical Apple Silicon Mac.
