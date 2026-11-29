# Release operations

One Wattle repository, separate versioned child packages. Git is the
checkpoint history, not the deployment mechanism. Commit and push coherent
qualified changes as they are completed; scratch contains experiments and
raw proof, not the maintained implementation. Do not rewrite old checkpoints
or release tags to simulate history. The root distribution is a tested source
combination, not a requirement to select every child at runtime.

## Independent release identities

The version in each package's `build.zig.zon` is authoritative. A release tag
names an immutable repository commit and a particular package version. Use
`wattle-vVERSION`, `wattle-render-vVERSION`, `wattle-image-vVERSION`,
`wattle-ui-vVERSION`, and `wattle-window-vVERSION`. Versions may advance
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

Render, image and window are independent child archives. UI presently needs
its sibling render package and the pinned text engine; a UI release therefore
uses the exact root distribution archive with the UI's independent release
name/version. Its Zig hash is the distribution hash, not a fabricated UI
child hash. Consumers select `ui` from that distribution. No manifest
rewriting or unsupported archive layout. Root and UI distribution archives
include the project source, while the selected build acquires only the
external dependencies needed by the selected modules.

## Admission and publication

1. Confirm exact clean source and pinned compiler. Run affected child gates
   and default root `zig build check` in ReleaseSafe and ReleaseFast, with
   selected negative/exclusion proofs. Runtime changes also need actual
   consumer qualification and matched measurements where appropriate.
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

This initial preparation tool is not an automated CI/CD or deployment
pipeline. Do not infer release acceptance from successfully creating an
archive. No platform or GPU capability is published ahead of its own proof.
