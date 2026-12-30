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

typedef UfbtHttpGetter = Future<HttpClientResponse> Function(
  Uri uri, {
  Map<String, String> headers,
});

class UfbtFileFetcher {
  UfbtFileFetcher({
    required this.logger,
    UfbtHttpGetter? get,
    HttpClient? client,
  }) : _get = get,
       _client = get == null ? (client ?? HttpClient()) : client;

  static const String userAgent = 'uFBT SDKLoader/0.2';

  final UfbtLogger logger;
  final UfbtHttpGetter? _get;
  final HttpClient? _client;

  void close() => _client?.close(force: true);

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

    try {
      // **Not an `openWrite` sink.** When a body ends early or a write fails,
      // dart:io starts closing the sink's file, does not wait for it, and
      // reports the error; `close()` on the sink then answers `File closed`
      // at once. So the delete below could run while the file was open, which
      // Windows refuses, and the partial file stayed. Here every call is
      // awaited: the file is closed first, and a failed write, a full disk
      // included, reaches the `catch` below. Sentry QUNLEASHED-2E.
      final RandomAccessFile output;
      try {
        output = await sink.open(mode: FileMode.write);
      } catch (_) {
        // Nothing listens to the response yet, so nothing else would release
        // its socket. Cancelled rather than drained: draining would pull a
        // whole SDK zip over the wire for nothing.
        await response.listen(null).cancel();
        rethrow;
      }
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
      // **The partial file goes**, whichever side failed: a truncated body
      // and a truncated write leave the same unusable prefix, and nothing
      // resumes a download - `usePartFile` is about not leaving a half file
      // under the name a reader expects, not about continuing one. It matters
      // most on the failure this was written for, where that prefix is what
      // the disk is full of.
      try {
        if (sink.existsSync()) sink.deleteSync();
      } catch (deleteError) {
        // `warning`, not `debug`: a prefix that survives is as large as what
        // had arrived. The same event is a warning in `DirectorySwap`.
        logger.warning('Could not remove ${sink.path}: $deleteError');
      }
      task.fail(message: '$e');
      rethrow;
    }
    task.finish();
    return target;
  }

  Future<HttpClientResponse> _open(String url) async {
    final uri = Uri.parse(url);
    final response = _get != null
        ? await _get(uri, headers: {HttpHeaders.userAgentHeader: userAgent})
        : await _getDirect(uri);
    if (response.statusCode != HttpStatus.ok) {
      await response.drain<void>();
      throw UfbtHttpException(response.statusCode, response.reasonPhrase);
    }
    return response;
  }

  Future<HttpClientResponse> _getDirect(Uri uri) async {
    final request = await _client!.getUrl(uri);
    request.headers.set(HttpHeaders.userAgentHeader, userAgent);
    return request.close();
  }

  static String _fileNameFromUrl(String url) {
    final segments = Uri.parse(url).pathSegments;
    return segments.isEmpty ? '' : Uri.decodeComponent(segments.last);
  }
}
