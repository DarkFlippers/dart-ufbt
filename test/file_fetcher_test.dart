import 'dart:io';

import 'package:dartufbt/log/log_event.dart';
import 'package:dartufbt/log/logger.dart';
import 'package:dartufbt/log/progress.dart';
import 'package:dartufbt/net/file_fetcher.dart';
import 'package:test/test.dart';

final String sep = Platform.pathSeparator;

/// Long enough that the response arrives in more than one chunk, short enough
/// that a test waiting on it never has to wait.
final List<int> body = List<int>.generate(64 * 1024, (i) => i % 251);

/// How many pieces the server sends the body in, and how long it waits
/// between them.
///
/// **Load-bearing for 'rejects when the file cannot be opened'.** `fetchFile`
/// once gave each chunk to `IOSink.add`, and hung only if the file failed
/// while the body was still arriving, which is what a real download does. At
/// `bodyChunks = 1` and `chunkGap = Duration.zero` that version passes it.
const int bodyChunks = 8;
const Duration chunkGap = Duration(milliseconds: 15);

/// A request whose path carries this gets a `Content-Length` the server never
/// fills, so the body ends mid-stream: a download that fails on the read side
/// after some of it has already been written.
const String truncatedMarker = 'truncated';

/// What the server sends before it hangs up on a [truncatedMarker] request.
const int truncatedBytes = 1024;

void main() {
  late Directory base;
  late HttpServer server;
  late UfbtLogger logger;
  late UfbtFileFetcher fetcher;
  late List<UfbtProgress> progress;

  setUp(() async {
    base = Directory.systemTemp.createTempSync('dartufbt_fetch');
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      if (request.uri.path.contains(truncatedMarker)) {
        final socket = await request.response.detachSocket(writeHeaders: false);
        socket.write(
          'HTTP/1.1 200 OK\r\nContent-Length: ${body.length}\r\n\r\n',
        );
        socket.add(body.sublist(0, truncatedBytes));
        await socket.flush();
        await socket.close();
        return;
      }
      request.response.contentLength = body.length;
      final step = body.length ~/ bodyChunks;
      for (var at = 0; at < body.length; at += step) {
        request.response.add(
          body.sublist(at, (at + step).clamp(0, body.length)),
        );
        await request.response.flush();
        await Future<void>.delayed(chunkGap);
      }
      await request.response.close();
    });

    logger = UfbtLogger();
    progress = [];
    logger.addSink((event) {
      if (event is UfbtProgressEvent) progress.add(event.progress);
    });
    fetcher = UfbtFileFetcher(logger: logger);
  });

  tearDown(() async {
    fetcher.close();
    await server.close(force: true);
    base.deleteSync(recursive: true);
  });

  String url(String name) =>
      'http://${server.address.address}:${server.port}/$name';

  test('writes what the server sent and reports it finished', () async {
    final file = await fetcher.fetchFile(url('sdk.zip'), base);

    expect(file.path, '${base.path}${sep}sdk.zip');
    expect(file.readAsBytesSync(), body);
    expect(progress.first.total, body.length);
    expect(progress.last.state, UfbtProgressState.finished);

    // **The byte count, which the terminal event cannot show.** `finish()`
    // reports `total` when there is one, so `progress.last.current` is the
    // content length whether or not a single byte was ever counted. A last
    // `running` event carrying the whole body is what says they were: the
    // throttle lets a full fraction through whatever the interval, so that
    // event always fires, while which intermediate ones do is a matter of
    // timing and not asserted.
    expect(
      progress
          .where((p) => p.state == UfbtProgressState.running)
          .map((p) => p.current),
      contains(body.length),
    );
    final counts = progress.map((p) => p.current).toList();
    expect(counts, orderedEquals(counts.toList()..sort()));
  });

  test('renames the part file onto the name a reader expects', () async {
    final file = await fetcher.fetchFile(
      url('sdk.zip'),
      base,
      usePartFile: true,
    );

    expect(file.path, '${base.path}${sep}sdk.zip');
    expect(file.readAsBytesSync(), body);
    expect(File('${base.path}${sep}sdk.zip.part').existsSync(), isFalse);
    expect(progress.last.state, UfbtProgressState.finished);
  });

  group('a download that cannot succeed', () {
    // **The regression test for a download that crashed and never returned.**
    // `fetchFile` used to give each chunk to `IOSink.add`, which takes no
    // answer back from the file, so dart:io reported the failure by
    // completing the sink's `done` - and a `done` nobody listens to is an
    // uncaught asynchronous error, which is how a full `~/.ufbt` filed a
    // crash report. The loop then kept adding to a sink whose reader was
    // already gone and `flush()` waited forever, so the call never returned
    // either.
    //
    // The timeout is what catches the second half; `package:test` fails a
    // test on an error reaching its zone, so the first needs nothing
    // asserted. Measured against that loop: this test fails with the
    // uncaught `PathAccessException` **and** a `TimeoutException`.
    // Sentry QUNLEASHED-2E.
    test('rejects when the file cannot be opened', () async {
      // A directory where the download wants to put its file. The open fails
      // rather than a write, which has a test of its own below.
      Directory('${base.path}${sep}sdk.zip').createSync();
      final single = UfbtFileFetcher(
        logger: logger,
        client: HttpClient()..maxConnectionsPerHost = 1,
      );
      addTearDown(single.close);

      await expectLater(
        single
            .fetchFile(url('sdk.zip'), base)
            .timeout(const Duration(seconds: 10)),
        throwsA(isA<FileSystemException>()),
      );
      expect(progress.last.state, UfbtProgressState.failed);
      // Nothing was read: the file is opened before the response is listened
      // to, so `fetchFile` has to release the response itself. This fetcher
      // may hold one connection, so the next download waits for that for good
      // if it did not.
      expect(progress.last.current, 0);
      await single
          .fetchFile(url('other.zip'), base)
          .timeout(const Duration(seconds: 10));
    });

    test('rejects without reporting finished when the rename fails', () async {
      // A directory under the final name: the part file is written, and
      // then cannot be renamed onto it. The one failure that happens after
      // the download itself succeeded, which is what the rename being inside
      // the same `try` as the writes is for - `fetchFile`'s own comment has
      // the reason.
      Directory('${base.path}${sep}sdk.zip').createSync();

      await expectLater(
        fetcher
            .fetchFile(url('sdk.zip'), base, usePartFile: true)
            .timeout(const Duration(seconds: 10)),
        throwsA(isA<FileSystemException>()),
      );
      expect(progress.last.state, UfbtProgressState.failed);
      expect(File('${base.path}${sep}sdk.zip.part').existsSync(), isFalse);
    });

    // The read side. The server hangs up part way: the body's own error has
    // to reach the caller, and the bytes which did land must not survive.
    for (final usePartFile in [true, false]) {
      test('rejects and keeps nothing when the body ends early '
          '(usePartFile: $usePartFile)', () async {
        final name = 'sdk-$truncatedMarker.zip';

        await expectLater(
          fetcher
              .fetchFile(url(name), base, usePartFile: usePartFile)
              .timeout(const Duration(seconds: 10)),
          throwsA(isA<HttpException>()),
        );

        // Written before the failure, so the delete has something to do -
        // without this the test passes just as well on a request that never
        // got as far as creating a file.
        expect(progress.last.current, truncatedBytes);
        expect(progress.last.state, UfbtProgressState.failed);
        expect(File('${base.path}$sep$name').existsSync(), isFalse);
        expect(File('${base.path}$sep$name.part').existsSync(), isFalse);
      });
    }

    // A full disk is not arrangeable, so the write is made to fail. Unlike
    // the failed open above, this leaves a file to close and delete, and a
    // response to stop reading while the server still sends.
    test('rejects and keeps nothing when a write fails part way', () async {
      final file = _WatchedFile(File('${base.path}${sep}sdk.zip'), full: true);

      await expectLater(
        IOOverrides.runZoned(
          () => fetcher
              .fetchFile(url('sdk.zip'), base)
              .timeout(const Duration(seconds: 10)),
          createFile: (_) => file,
        ),
        throwsA(same(_diskFull)),
      );

      expect(file.calls, ['closed', 'deleted']);
      expect(file.existsSync(), isFalse);
      expect(progress.last.state, UfbtProgressState.failed);
    });

    // Windows does not delete a file that is still open, so there a delete
    // that comes first leaves the partial file. It did, now and then: the
    // close was started and not waited for, and a busy disk was enough for
    // the delete to overtake it. The order is asserted rather than the file
    // being gone, because elsewhere an open file can be deleted.
    test('deletes the partial file only after it is closed', () async {
      final file = _WatchedFile(File('${base.path}${sep}sdk.zip'));

      await expectLater(
        IOOverrides.runZoned(
          () => fetcher
              .fetchFile(url('sdk-$truncatedMarker.zip'), base)
              .timeout(const Duration(seconds: 10)),
          createFile: (_) => file,
        ),
        throwsA(isA<HttpException>()),
      );

      expect(file.calls, ['closed', 'deleted']);
    });
  });

  group('a get callback passed to the fetcher', () {
    test('sends every URL and its headers through the callback', () async {
      final urls = <Uri>[];
      final served = <String>[];
      final agents = <String?>[];
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((request) async {
        served.add(request.uri.path);
        agents.add(request.headers.value(HttpHeaders.userAgentHeader));
        request.response.add(body);
        await request.response.close();
      });
      final client = HttpClient();
      addTearDown(() => client.close(force: true));
      final fetcher = UfbtFileFetcher(
        logger: logger,
        get: (uri, {headers = const <String, String>{}}) async {
          // The package hands over the URL it wrote, untouched; this test's
          // callback is the one that carries it to a loopback server.
          urls.add(uri);
          final request = await client.getUrl(
            Uri(
              scheme: 'http',
              host: server.address.address,
              port: server.port,
              path: uri.path,
            ),
          );
          headers.forEach(request.headers.set);
          return request.close();
        },
      );
      addTearDown(fetcher.close);

      final directory = await fetcher.fetchFile(
        'https://update.flipperzero.one/firmware/directory.json',
        base,
      );
      expect(directory.readAsBytesSync(), body);

      final index = await fetcher.fetchFile(
        'https://up.unleashedflip.com/apps/index.json',
        base,
      );
      expect(index.readAsBytesSync(), body);

      expect(urls, <Uri>[
        Uri.parse('https://update.flipperzero.one/firmware/directory.json'),
        Uri.parse('https://up.unleashedflip.com/apps/index.json'),
      ]);
      expect(served, <String>['/firmware/directory.json', '/apps/index.json']);
      expect(agents, everyElement(UfbtFileFetcher.userAgent));
    });
  });
}

const _diskFull = FileSystemException(
  'writeFrom failed',
  '',
  OSError('No space left on device', 28),
);

/// A real file that notes in [calls] when it has been closed and when it is
/// deleted. With [full], a write takes one byte and then fails.
///
/// It has no `openWrite`: going back to one fails with a `NoSuchMethodError`
/// here, not on the order.
class _WatchedFile implements File {
  _WatchedFile(this._file, {this.full = false});

  final File _file;
  final bool full;
  final List<String> calls = [];

  @override
  String get path => _file.path;

  @override
  Future<RandomAccessFile> open({FileMode mode = FileMode.read}) async =>
      _WatchedHandle(await _file.open(mode: mode), this);

  @override
  bool existsSync() => _file.existsSync();

  @override
  void deleteSync({bool recursive = false}) {
    calls.add('deleted');
    _file.deleteSync(recursive: recursive);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _WatchedHandle implements RandomAccessFile {
  _WatchedHandle(this._handle, this._owner);

  final RandomAccessFile _handle;
  final _WatchedFile _owner;

  @override
  Future<RandomAccessFile> writeFrom(
    List<int> buffer, [
    int start = 0,
    int? end,
  ]) async {
    if (_owner.full) {
      await _handle.writeFrom(buffer, start, start + 1);
      throw _diskFull;
    }
    await _handle.writeFrom(buffer, start, end);
    return this;
  }

  @override
  Future<void> close() async {
    await _handle.close();
    _owner.calls.add('closed');
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
