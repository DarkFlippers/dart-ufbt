import 'dart:io';

import 'package:archive/archive_io.dart';

import '../log/logger.dart';

/// Unpacks the zip at [archiveFile] into [targetDir], a progress step per
/// entry, and throws whatever stopped it.
///
/// Rather than `extractFileToDisk`, which the toolchain used: before archive
/// 4.5 it swallows whatever writing an entry throws - a corrupt entry unpacks
/// "successfully" as an empty file - and on any failure leaves the archive
/// open, which on Windows keeps it from being deleted until the process
/// exits. This package's `^4.0.0` still admits those versions. Here the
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
          // The handle closed here too, not only through the stream: a write
          // that failed - a full disk - leaves its bytes in the stream's
          // buffer, so the stream's own close writes them again, throws
          // again, and never reaches the handle.
          final handle = FileHandle(entryPath, mode: FileAccess.write);
          // A buffer no bigger than the entry, rather than the stream's
          // default megabyte for each of the toolchain's 18,000 files.
          final output = OutputFileStream.withFileHandle(
            handle,
            bufferSize: entry.size.clamp(
              1,
              OutputFileStream.kDefaultBufferSize,
            ),
          );
          try {
            entry.writeContent(output);
          } finally {
            try {
              await output.close();
            } finally {
              await handle.close();
            }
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

/// Where [name] goes under [targetDir], or null for an entry with a `.` or
/// `..` part, or no name - skipped rather than unpacked.
String? _safeEntryPath(Directory targetDir, String name) {
  final parts = name.split(RegExp(r'[/\\]'));
  if (parts.any((part) => part == '..' || part == '.')) return null;
  final clean = parts.where((part) => part.isNotEmpty).toList();
  if (clean.isEmpty) return null;
  return [targetDir.path, ...clean].join(Platform.pathSeparator);
}
