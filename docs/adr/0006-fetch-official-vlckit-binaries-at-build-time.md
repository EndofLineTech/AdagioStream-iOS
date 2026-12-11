# ADR 0006: Fetch official VLCKit binaries at build time

**Status:** Accepted (supersedes ADR-0002)

---

## Context

ADR-0002 accepted the third-party `tylerjonesio/vlckit-spm` wrapper as the only
practical SPM route to VLCKit. That wrapper was abandoned at 3.6.0 and is stuck
on libVLC 3.0.21, which has known CVEs. VideoLAN publishes fixed builds
(MobileVLCKit 3.7.5, libVLC 3.0.24) only as official prebuilt archives on
download.videolan.org. The product owner chose not to host a repackaged copy of
those binaries.

## Decision

Replace the remote wrapper with a local package, `Packages/VLCKitSPM`, whose
xcframeworks are downloaded at build time from VideoLAN's official archives by
`scripts/fetch-vlckit.sh`. The script verifies pinned SHA256s, fails closed on
any download, checksum or layout problem, and leaves no framework behind on
failure. Nothing is rehosted or modified. The script runs from
`ci_scripts/ci_post_clone.sh`, `tests.yml` and `codeql.yml`; the frameworks
are git-ignored.

## Consequences

- Builds depend on download.videolan.org being reachable.
- The frameworks are about 1.6 GB per clone.
- Each fresh clone needs a one-time `scripts/fetch-vlckit.sh` run before
  packages resolve.
- tvOS is on TVVLCKit 3.7.4 because VideoLAN published no 3.7.5 for tvOS.
  Both ship libVLC 3.0.24.
- A pin bump means editing the URLs, SHA256s and `STAMP_VERSION` in the script
  and the matching `VLCKIT_STAMP` in `Packages/VLCKitSPM/Package.swift`. The
  manifest refuses to resolve when the stamp differs, which forces a re-fetch.
- The libVLC CVE exposure in ADR-0002 is closed, and the single-maintainer
  wrapper risk is gone.
