# Changelog

## 0.2.0

- Send `edit.sortMembers` requests for several files concurrently in
  fixed-size batches and defer all file writes until the edits are collected.
  This keeps the analysis server from observing files changing mid-batch and
  makes large runs several times faster.
- Shut down the analysis server promptly once all edits are in hand, instead
  of waiting for its analysis queue to drain.

## 0.1.0

- Initial release: sort Dart and Flutter class members through the Dart
  analysis server's `edit.sortMembers` request, with a `--check` mode for CI.
