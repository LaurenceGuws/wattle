# Release operations

## Independent release identities

The version in each package's `build.zig.zon` is authoritative. A release tag
names an immutable repository commit and a particular package version. Use
`wattle-vVERSION`, `wattle-render-vVERSION`, `wattle-image-vVERSION`,
`wattle-unicode-vVERSION`, `wattle-text-vVERSION`,
`wattle-ui-vVERSION`, `wattle-window-vVERSION`, and
`wattle-platform-vVERSION`. Versions may advance
independently. Multiple tags may identify the same tested commit. A Git tag
alone does not select the child root or change its package hash.

`tools/package-release PACKAGE COMMIT OUTPUT_DIRECTORY` prepares a source
archive from tracked Git bytes at the exact revision, never the dirty working
tree or Zig cache. It requires that revision's `.zigversion`, refuses an
existing output, and prints the exact commit, package version, proposed tag,
archive scope, Zig content hash and SHA-256. It creates no tag, GitHub release,
installed binary or remote repository.

```sh
./tools/package-release wattle-window HEAD /path/to/new-evidence
./tools/package-release wattle-render HEAD /path/to/new-evidence
./tools/package-release wattle HEAD /path/to/new-evidence
```

Render, image, Unicode, text, window and platform are independent
child archives with the exact root Git ignore policy. Render and window
include the exact committed shared `utils/` development sources for
their standalone diagnostic builds. No production module depends on
them. UI presently needs
its sibling Render and Text packages; a UI release therefore
uses the exact root distribution archive with the UI's independent release
name/version. Its Zig hash is the distribution hash, not a fabricated UI
child hash. Consumers select `ui` from that distribution. No manifest
rewriting or unsupported archive layout. Root and UI distribution archives
include the project source, while the selected build acquires only the
external dependencies needed by the selected modules.

## Admission and publication

1. Qualify the source according to AGENTS.md.
2. Commit the coherent checkpoint, verify the intended remote ref, and
   prepare source artifacts at that commit. Check reproducibility in distinct
   output directories. Verify fresh Zig acquisition against the exact source
   identity and hash; prove selection in a real independent consumer.
3. Publish only the accepted artifact tag and corresponding verified asset.
   Do not move an existing tag or silently replace a released archive.
   Keep the immutable source hash and archive digest in release evidence.
   Root-distribution Git dependencies use exact commit/hash; standalone child
   dependencies use the corresponding exact release archive URL/hash.
4. Product pin updates, actual package build/install and physical deployment
   are separate gates. Qualify the actual product against its final exact
   pin. Keep evidence and rollback identities outside tracked source.

Archive preparation is not release acceptance.
