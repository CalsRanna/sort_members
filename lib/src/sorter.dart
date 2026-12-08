import 'dart:io';

import 'package:analysis_server_lib/analysis_server_lib.dart';
import 'package:path/path.dart' as p;

import 'file_set.dart';

/// The server can answer FILE_NOT_ANALYZED while it is still creating
/// analysis contexts, and CONTENT_MODIFIED when a file changes mid-request.
/// Both are transient in a batch run, so retry briefly.
const _retryableCodes = {'FILE_NOT_ANALYZED', 'CONTENT_MODIFIED'};

/// How many `edit.sortMembers` requests are kept in flight at once.
///
/// The analysis server resolves several files concurrently, so asking for them
/// in batches is several times faster than asking one at a time; the batch size
/// only bounds how much work we queue up front.
const _batchSize = 128;

/// Returns the closest ancestor of [directory] that contains a
/// `.dart_tool/package_config.json`, or [directory] itself if there is none.
String findAnalysisRoot(String directory) {
  final start = Directory(directory).absolute.path;
  var dir = Directory(start);
  while (true) {
    if (File(p.join(dir.path, '.dart_tool', 'package_config.json'))
        .existsSync()) {
      return dir.path;
    }
    final parent = dir.parent;
    if (parent.path == dir.path) return start;
    dir = parent;
  }
}

/// Sorts the members of every Dart file under [targets] using the Dart
/// analysis server's `edit.sortMembers` request.
///
/// [targets] may contain files and directories. When [write] is false no file
/// is modified; [SortResult.changedFiles] then lists the files that would
/// change.
///
/// [analysisRoot] must be a directory the analysis server can analyze. It
/// defaults to the [findAnalysisRoot] of the current directory.
Future<SortResult> sortMembers(
  Iterable<String> targets, {
  String? analysisRoot,
  bool write = true,
}) async {
  final files = collectDartFiles(targets);
  if (files.isEmpty) {
    return SortResult(changedFiles: const [], skippedFiles: const {});
  }

  final root = analysisRoot ?? findAnalysisRoot(Directory.current.path);
  if (!Directory(root).existsSync()) {
    throw SortMembersException('Analysis root does not exist: $root');
  }

  final AnalysisServer server;
  try {
    server = await AnalysisServer.create();
  } catch (error) {
    throw SortMembersException(
      'Unable to start the Dart analysis server: $error\n'
      'sort_members requires a Dart SDK that includes '
      'bin/snapshots/analysis_server.dart.snapshot.',
    );
  }

  final pending = <String, List<SourceEdit>>{};
  final skipped = <String, String>{};
  try {
    try {
      await server.analysis.setAnalysisRoots([root], []);
    } on RequestError catch (error) {
      throw SortMembersException(
        'Unable to use $root as an analysis root: ${error.message}',
      );
    }

    // Collect the edits first, then write. Writing only after every request has
    // been answered keeps the server from seeing files change underneath the
    // requests that are still queued, and keeps the writes in file order.
    for (var start = 0; start < files.length; start += _batchSize) {
      final end = start + _batchSize < files.length
          ? start + _batchSize
          : files.length;
      final batch = files.sublist(start, end);
      final results =
          await Future.wait(batch.map((file) => _editsFor(server, file)));
      for (var i = 0; i < batch.length; i++) {
        final result = results[i];
        final error = result.error;
        if (error != null) {
          skipped[batch[i]] = '${error.code}: ${error.message}';
        } else if (result.edits.isNotEmpty) {
          pending[batch[i]] = result.edits;
        }
      }
    }

    if (write) {
      for (final entry in pending.entries) {
        await _applyEdits(entry.key, entry.value);
      }
    }
  } finally {
    await _close(server);
  }
  return SortResult(
    changedFiles: pending.keys.toList(),
    skippedFiles: skipped,
  );
}

/// Requests the edits for one file, turning a request failure into a value so
/// that a batch can be awaited with [Future.wait].
Future<({List<SourceEdit> edits, RequestError? error})> _editsFor(
  AnalysisServer server,
  String path,
) async {
  try {
    final result = await _sortMembers(server, path);
    return (edits: result.edit.edits, error: null);
  } on RequestError catch (error) {
    return (edits: const <SourceEdit>[], error: error);
  }
}

/// SourceEdit offsets count UTF-16 code units, which matches Dart's String
/// indices. Apply from the end so earlier offsets stay valid.
Future<void> _applyEdits(String path, List<SourceEdit> edits) async {
  final file = File(path);
  var content = await file.readAsString();
  for (final edit in edits.toList()
    ..sort((a, b) => b.offset.compareTo(a.offset))) {
    content = content.replaceRange(
      edit.offset,
      edit.offset + edit.length,
      edit.replacement,
    );
  }
  await file.writeAsString(content);
}

Future<void> _close(AnalysisServer server) async {
  try {
    // The server only answers `shutdown` once its analysis queue has drained,
    // which can take seconds. Every edit we need is already in hand, so give it
    // a moment to exit cleanly and kill it otherwise.
    await server.server.shutdown().timeout(const Duration(milliseconds: 500));
  } catch (_) {
    // The server may already be gone, or still busy; killing it below is enough.
  } finally {
    server.dispose();
  }
}

Future<SortMembersResult> _sortMembers(
  AnalysisServer server,
  String path,
) async {
  final deadline = DateTime.now().add(const Duration(seconds: 10));
  while (true) {
    try {
      return await server.edit.sortMembers(path);
    } on RequestError catch (error) {
      if (!_retryableCodes.contains(error.code) ||
          DateTime.now().isAfter(deadline)) {
        rethrow;
      }
      await Future<void>.delayed(const Duration(milliseconds: 250));
    }
  }
}

/// Thrown when the analysis server cannot be started or used.
class SortMembersException implements Exception {
  final String message;

  SortMembersException(this.message);

  @override
  String toString() => message;
}

/// The outcome of a [sortMembers] run.
class SortResult {
  /// Files whose content changed, or — when running with `write: false` —
  /// files that would change.
  final List<String> changedFiles;

  /// Files that could not be sorted, mapped to a human-readable reason.
  final Map<String, String> skippedFiles;

  SortResult({
    required List<String> changedFiles,
    required Map<String, String> skippedFiles,
  })  : changedFiles = List.unmodifiable(changedFiles),
        skippedFiles = Map.unmodifiable(skippedFiles);
}
