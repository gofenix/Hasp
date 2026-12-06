# Direct distribution

Hasp is distributed through GitHub Releases. Keep the macOS deployment target at
26.0; using a newer SDK is not a reason to raise it.

1. Confirm repository, remote and worktree, and review the public source/history.
2. Run `python3 scripts/test-local.py` and build the complete app from this checkout
   with `python3 scripts/build-local.py --configuration Release`, selecting the
   installed Xcode with `DEVELOPER_DIR`. Record compiler, commit, version and build.
3. Copy the whole bundle into an ignored release staging directory. Sign that copy
   using the maintainer's Developer ID Application identity with hardened runtime,
   secure timestamp and `Hasp/Hasp.entitlements`. The local helper's development
   signature is not the public release signature.
4. Verify with `codesign --verify --deep --strict`. Inspect version, both Mach-O
   architectures, minimum OS and archive entries. Exclude signing profiles,
   credentials, logs and diagnostics. Create a ZIP with `ditto -c -k --keepParent`.
5. Notarize and staple before claiming a notarized release. Store credentials once in the login keychain:

   ```sh
   xcrun notarytool store-credentials "hasp-notary" \
     --apple-id "YOUR_APPLE_ID" \
     --team-id "YOUR_TEAM_ID" \
     --password "APP_SPECIFIC_PASSWORD"
   ```

   Then build, Developer ID sign, notarize, staple, package, and update `packaging/homebrew/hasp.rb`:

   ```sh
   python3 scripts/release-package.py --version 0.2.0 --notary-profile "hasp-notary"
   ```

   The package script sets X.Y.Z as `MARKETING_VERSION` and checks the staged
   app's `CFBundleShortVersionString` before signing. A `-preview` suffix stays
   in the ZIP name and cask version.

   Without notarization (pass `--skip-notarize` or omit `--notary-profile`), use an explicitly labelled preview and describe Gatekeeper's rejection in the release notes and website. Never describe a signature check as notarization.
6. Publish the exact reviewed source tag with the ZIP, `SHA256SUMS.txt` and `BUILD-INFO.json`. Download the published assets again; compare hashes, unpack and verify the signature. Update the website's pinned release and asset URL together, and publish the updated `packaging/homebrew/hasp.rb` cask to the maintainer's Homebrew tap (`brew install --cask gofenix/tap/hasp`).

Quit Hasp normally before uninstalling to restore menu-bar visibility. The
cask preserves Preferences and Application Support, which contain the data
Hasp needs to recover visibility after an interrupted fold.

The website is a separate static deployment surface. Committing it does not
publish a live website. Its dependency notices and font OFL license must remain
in the built static directory. Run its build, packaging tests and dependency audit
before publishing it.
