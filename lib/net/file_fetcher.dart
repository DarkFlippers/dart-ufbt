import 'dart:convert';
import 'dart:io';

import '../log/logger.dart';

class UfbtHttpException implements Exception {
  const UfbtHttpException(this.statusCode, this.reasonPhrase);

  final int statusCode;
  final String reasonPhrase;

  @override
  String toString() => 'HTTP Error $statusCode: $reasonPhrase';
}

class UfbtFileFetcher {
  UfbtFileFetcher({required this.logger, HttpClient? client})
    : _client = client ?? HttpClient();

  static const String userAgent = 'uFBT SDKLoader/0.2';

  final UfbtLogger logger;
  final HttpClient _client;

  void close() => _client.close(force: true);

  Future<String> readAsString(String url) async {
    final response = await _open(url);
    return response.transform(utf8.decoder).join();
  }

  Future<File> fetchFile(
    String url,
    Directory downloadDir, {
    String progressTitle = '',
    bool usePartFile = false,
  }) async {
    logger.debug('Fetching $url');

    final fileName = _fileNameFromUrl(url);
    downloadDir.createSync(recursive: true);

    final target = File(
      '${downloadDir.path}${Platform.pathSeparator}$fileName',
    );
    final sink = usePartFile ? File('${target.path}.part') : target;

    final response = await _open(url);
    final total = response.contentLength;
    final task = logger.progress(
      progressTitle,
      total: total > 0 ? total : null,
    );

    var opened = false;
    try {
      // **The file is held here rather than behind an `openWrite` sink.** On
      // a body that ends early dart:io starts closing the file of a sink,
      // does not wait for it, and reports the error; `close()` on that sink
      // then answers `File closed` at once. The delete below could so come
      // before the close, and Windows does not delete a file that is open:
      // the partial file stayed. Every call on this one is awaited, so each
      // failure also reaches the `catch` below, a full disk included.
      // Sentry QUNLEASHED-2E.
      final output = await sink.open(mode: FileMode.write);
      opened = true;
      try {
        await for (final chunk in response) {
          await output.writeFrom(chunk);
          // `advance` rather than a count of our own: [UfbtProgressTask]
          // keeps the running total, and assigns it before the throttle
          // decides whether to emit, so it is accurate whether or not this
          // chunk produces an event.
          task.advance(chunk.length);
        }
      } finally {
        await output.close();
      }
      // Inside the `try`, because a rename is a filesystem call like the
      // writes before it - a target a virus scanner still holds open is
      // enough to fail it. Outside, it threw past a task that had already
      // reported `finished`, which [UfbtProgressTask] then refuses to move
      // off, and past the cleanup below, so the partial file stayed.
      if (usePartFile) {
        if (target.existsSync()) target.deleteSync();
        sink.renameSync(target.path);
      }
    } catch (e) {
      // **The response, when nothing ever read it.** A target that cannot be
      // opened leaves the response with no listener at all and its socket
      // never released. Cancelled rather than drained: draining would pull a
      // whole SDK zip over the wire for nothing. Once the file is open the
      // loop above has listened, and leaving it cancels.
      if (!opened) {
        try {
          await response.listen(null).cancel();
        } catch (releaseError) {
          logger.debug(
            'Could not release the response for $url: $releaseError',
          );
        }
      }
      // **The partial file goes**, whichever side failed: a truncated body
      // and a truncated write leave the same unusable prefix, and nothing
      // resumes a download - `usePartFile` is about not leaving a half file
      // under the name a reader expects, not about continuing one. It matters
      // most on the failure this was written for, where that prefix is what
      // the disk is full of.
      try {
        if (sink.existsSync()) sink.deleteSync();
      } catch (deleteError) {
        // `warning`, not `debug` like the step above it: that one is about a
        // socket, while a prefix that survives is the input to the next run.
        // Under the real name it is worse than noise - the toolchain deployer
        // gates its download on `archiveFile.existsSync()` and would hand a
        // truncated archive to the unpacker. The same event is a warning in
        // `DirectorySwap`.
        logger.warning('Could not remove ${sink.path}: $deleteError');
      }
      task.fail(message: '$e');
      rethrow;
    }
    task.finish();
    return target;
  }

  Future<HttpClientResponse> _open(String url) async {
    final request = await _client.getUrl(Uri.parse(url));
    request.headers.set(HttpHeaders.userAgentHeader, userAgent);
    final response = await request.close();
    if (response.statusCode != HttpStatus.ok) {
      await response.drain<void>();
      throw UfbtHttpException(response.statusCode, response.reasonPhrase);
    }
    return response;
  }

  static String _fileNameFromUrl(String url) {
    final segments = Uri.parse(url).pathSegments;
    return segments.isEmpty ? '' : Uri.decodeComponent(segments.last);
  }
}
