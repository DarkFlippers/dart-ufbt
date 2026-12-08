import 'dart:io';

import 'package:archive/archive_io.dart';

import '../log/logger.dart';

/// Unpacks the zip at [archiveFile] into [targetDir], a progress step per
/// entry, and throws whatever stopped it.
///
/// Rather than `extractFileToDisk`, which the toolchain used: in archive 4.x
/// it swallows a failed write - a full disk unpacks "successfully" into
/// truncated files - and on any other failure leaves the archive open, which
/// on Windows keeps it from being deleted until the process exits. Here the
/// archive is closed however this ends, and so is each file written.
///
/// Yields between entries: this runs on the isolate drawing the progress it
/// reports.
Future<void> extractZip(
  File archiveFile,
  Directory targetDir,
  UfbtLogger logger,
) async {
  targetDir.createSync(recursive: true);
  final input = InputFileStream(archiveFile.path);
  UfbtProgressTask? task;
  try {
    final archive = ZipDecoder().decodeStream(input);
    final progress = task = logger.progress('', total: archive.length);
    var done = 0;
    for (final entry in archive) {
      final entryPath = _safeEntryPath(targetDir, entry.name);
      if (entryPath != null) {
        if (entry.isFile) {
          final output = OutputFileStream(entryPath);
          try {
            entry.writeContent(output);
          } finally {
            await output.close();
          }
        } else {
          Directory(entryPath).createSync(recursive: true);
        }
      }
      progress.update(current: ++done);
      await Future<void>.delayed(Duration.zero);
    }
    progress.finish();
  } catch (e) {
    task?.fail(message: '$e');
    rethrow;
  } finally {
    await input.close();
  }
}

/// Where [name] goes under [targetDir], or null for an entry that would land
/// outside it.
String? _safeEntryPath(Directory targetDir, String name) {
  final parts = name.split(RegExp(r'[/\\]'));
  if (parts.any((part) => part == '..' || part == '.')) return null;
  final clean = parts.where((part) => part.isNotEmpty).toList();
  if (clean.isEmpty) return null;
  return [targetDir.path, ...clean].join(Platform.pathSeparator);
}
