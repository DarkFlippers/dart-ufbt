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
/// exits. This package's `>=4.0.0` still admits those versions. Here the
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
    task = logger.progress('', total: archive.length);
    var done = 0;
    for (final entry in archive) {
      final entryPath = _safeEntryPath(targetDir, entry.name);
      if (entryPath != null) {
        if (entry.isFile) {
          _writeFile(entry, entryPath);
        } else {
          Directory(entryPath).createSync(recursive: true);
        }
      }
      task.update(current: ++done);
      await Future<void>.delayed(Duration.zero);
    }
    task.finish();
  } catch (e) {
    task?.fail(message: '$e');
    rethrow;
  } finally {
    await input.close();
  }
}

/// Writes [entry] to [path], and closes the file however that ends.
///
/// The handle is closed here too, not only through the stream: a write that
/// failed - a full disk - leaves its bytes in the stream's buffer, so the
/// stream's own close writes them again, throws again, and never reaches the
/// handle. Closed synchronously: awaiting a close per file cost the
/// toolchain's 18,000 about two seconds, and [extractZip] yields between
/// entries anyway.
void _writeFile(ArchiveFile entry, String path) {
  final handle = FileHandle(path, mode: FileAccess.write);
  // A buffer no bigger than the entry, rather than the stream's default
  // megabyte for each file.
  final output = OutputFileStream.withFileHandle(
    handle,
    bufferSize: entry.size.clamp(1, OutputFileStream.kDefaultBufferSize),
  );
  try {
    entry.writeContent(output);
  } finally {
    try {
      output.closeSync();
    } finally {
      handle.closeSync();
    }
  }
}

/// Where [name] goes under [targetDir], without its `.` parts. Null for an
/// entry with a `..` part, or with no name left - skipped, not unpacked.
///
/// No part is renamed: a renamed file would break an SDK or a toolchain, and
/// nothing would say why. A name the system refuses, like `a?b` on Windows,
/// stops the unpack. But Windows changes some names without an error: it drops
/// a dot at the end of a name, or a space at the end of the path, and `a:b`
/// makes an empty `a`.
///
/// `'.. '` passes this check, but does not lead out of [targetDir] (measured
/// on Windows 10): Windows drops it at the end of a path, and reads it as a
/// plain name elsewhere.
String? _safeEntryPath(Directory targetDir, String name) {
  final parts = name.split(RegExp(r'[/\\]'));
  if (parts.contains('..')) return null;
  final clean = parts.where((part) => part.isNotEmpty && part != '.').toList();
  if (clean.isEmpty) return null;
  return [targetDir.path, ...clean].join(Platform.pathSeparator);
}
