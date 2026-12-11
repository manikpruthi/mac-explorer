# Releasing Mac Explorer

## Manual GitHub Actions build

Open [Mac Explorer arm64 build](https://github.com/manikpruthi/mac-explorer/actions/workflows/mac-explorer-build.yml)
in GitHub Actions, select **Run workflow** on `main`, and open the resulting run. The CLI equivalent
is `gh workflow run mac-explorer-build.yml --ref main` with repository Actions write access.

On Apple Silicon `macos-26` (with Swift 6.2+ for `isolated deinit`), the workflow:

1. Runs `./build.sh test` to compile `MacExplorer` (`arm64` only) and execute `--self-test`
   (77 filesystem, archive, search, duplicate, permissions, metadata, and safety assertions).
2. Runs `./package.sh` (into a runner temp release directory) to build the optimized `arm64`
   `Mac Explorer.app`, ad-hoc sign it (`codesign --verify --strict`), and package
   `Mac-Explorer-<version>-macos-arm64.dmg` and `Mac-Explorer-<version>-macos-arm64.zip`.
3. Verifies `lipo -archs` (`arm64`), `hdiutil verify`, `unzip -tq`, and generates `SHA256SUMS.txt`.
4. Uploads `MacExplorer-<version>-macos-arm64` under **Artifacts** with 7-day retention. No
   signing or notarization secrets are used, and no GitHub Release is published automatically.

Download `MacExplorer-<version>-macos-arm64` from **Artifacts** on the successful run, verify the
checksums against `SHA256SUMS.txt`, and install `Mac Explorer.app` from the DMG or ZIP into
`Applications`. Because the app is ad-hoc signed and not notarized, first launch requires
right-click › **Open** (or **System Settings → Privacy & Security → Open Anyway**).

## Local validation and device checks

```bash
./build.sh test             # arm64 debug build + 77 --self-test assertions
./package.sh                # arm64 release build + release/Mac-Explorer-<version>-macos-arm64.{dmg,zip}
```

The following checks require a physical Apple Silicon Mac:

- Interactive UI and `--ui-test` / `bash scripts/run-bug-tests.sh` window-controller checks.
- Real SMB Bonjour discovery and Finder-owned share mounting.
- Finder integration (drag-in, Open With / Always open with, Show in Finder, shared pasteboard,
  Quick Look, Quick Share / Mac Mail handoffs).
- Full Disk Access (`~/.Trash`, protected locations) and Local Network TCC prompts.
- Publishing any GitHub Release after local smoke testing.
