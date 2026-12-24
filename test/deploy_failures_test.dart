import 'dart:io';

import 'package:archive/archive_io.dart';
import 'package:dartufbt/core/ufbt_paths.dart';
import 'package:dartufbt/core/ufbt_state.dart';
import 'package:dartufbt/log/log_event.dart';
import 'package:dartufbt/log/log_level.dart';
import 'package:dartufbt/log/logger.dart';
import 'package:dartufbt/net/file_fetcher.dart';
import 'package:dartufbt/sdk/deploy_task.dart';
import 'package:dartufbt/sdk/sdk_deployer.dart';
import 'package:dartufbt/sdk/sdk_loader.dart';
import 'package:dartufbt/toolchain/toolchain_deployer.dart';
import 'package:test/test.dart';

final String sep = Platform.pathSeparator;

/// [files], by path inside the archive.
Archive archiveWith(Map<String, String> files) {
  final archive = Archive();
  files.forEach((name, content) {
    archive.addFile(ArchiveFile.string(name, content));
  });
  return archive;
}

/// [files] as a zip: what the SDK ships as, and the toolchain on Windows.
List<int> zipOf(Map<String, String> files) =>
    ZipEncoder().encodeBytes(archiveWith(files));

/// [files] as a `.tar.gz`, the toolchain's archive everywhere else.
List<int> tarGzOf(Map<String, String> files) =>
    GZipEncoder().encodeBytes(TarEncoder().encodeBytes(archiveWith(files)));

/// A fetcher with no network.
class _Offline extends UfbtFileFetcher {
  _Offline({required super.logger});

  @override
  Future<File> fetchFile(
    String url,
    Directory downloadDir, {
    String progressTitle = '',
    bool usePartFile = false,
  }) async => throw const SocketException('no route to host');
}

void main() {
  late Directory base;
  late UfbtPaths paths;
  late UfbtLogger logger;
  late UfbtFileFetcher fetcher;
  late List<UfbtMessageEvent> messages;

  setUp(() {
    base = Directory.systemTemp.createTempSync('dartufbt_deploy');
    paths = UfbtPaths(home: '${base.path}$sep.ufbt');
    logger = UfbtLogger();
    messages = [];
    logger.addSink((event) {
      if (event is UfbtMessageEvent) messages.add(event);
    });
    fetcher = UfbtFileFetcher(logger: logger);
  });

  tearDown(() {
    fetcher.close();
    base.deleteSync(recursive: true);
  });

  List<String> errors() => [
    for (final m in messages)
      if (m.level == UfbtLogLevel.error) m.message,
  ];

  group('SDK', () {
    SdkDeployTask localSdk() {
      final zip = File('${base.path}${sep}sdk.zip')
        ..writeAsBytesSync(zipOf({'sdk_marker.txt': 'the sdk'}));
      return SdkDeployTask(
        hwTarget: 'f7',
        mode: LocalSdkLoader.loaderModeKey,
        params: {'file_path': zip.path},
      );
    }

    test('deploys over a folder that has no state file', () async {
      // What a Windows toolchain deploy left behind when it downloaded and
      // unpacked inside the SDK's folder: the folder outlived it - empty
      // after a success, still holding the archive after a failure.
      paths.currentSdkDir.createSync(recursive: true);
      final leftover = File('${paths.currentSdkDir.path}${sep}leftover.zip')
        ..writeAsStringSync('from the toolchain');

      final deployer = UfbtSdkDeployer(
        logger: logger,
        paths: paths,
        fetcher: fetcher,
      );
      expect(await deployer.deploy(localSdk()), isTrue);

      expect(
        File('${paths.currentSdkDir.path}${sep}sdk_marker.txt')
            .readAsStringSync(),
        'the sdk',
      );
      expect(UfbtState.read(paths.stateFile)?.hwTarget, 'f7');
      // Replaced whole, as an SDK deployed over another is.
      expect(leftover.existsSync(), isFalse);
      expect(errors(), isEmpty);
    });
  });

  group('toolchain', () {
    late UfbtToolchainDeployer deployer;

    setUp(() {
      deployer = UfbtToolchainDeployer(
        logger: logger,
        paths: paths,
        fetcher: fetcher,
      );
    });

    /// Where deploy() looks for an archive it already has, so these tests
    /// download nothing.
    File archiveInPlace() {
      final name = deployer.status().url.split('/').last;
      paths.toolchainDir.createSync(recursive: true);
      return File('${paths.toolchainDir.path}$sep$name');
    }

    /// [files] as the toolchain's own archive format here.
    List<int> archiveOf(Map<String, String> files) =>
        Platform.isWindows ? zipOf(files) : tarGzOf(files);

    test('says why its archive did not download', () async {
      final offline = _Offline(logger: logger);
      addTearDown(offline.close);
      deployer = UfbtToolchainDeployer(
        logger: logger,
        paths: paths,
        fetcher: offline,
      );

      expect(await deployer.deploy(), isFalse);

      expect(errors(), [
        allOf(startsWith('Failed to download '), contains('no route to host')),
      ]);
    });

    test('says why its archive did not unpack', () async {
      // A file the unpack cannot write, since a folder holds its place: a
      // failure on the writing side, like a full disk, on every platform.
      // Not an empty folder, which tar removes and writes over.
      final archive = archiveInPlace()
        ..writeAsBytesSync(archiveOf({'blocked': 'a file'}));
      File('${archive.parent.path}${sep}blocked${sep}inside')
          .createSync(recursive: true);

      expect(await deployer.deploy(), isFalse);

      // Once: the progress task's own failure reaches no log.
      expect(errors(), [startsWith('Failed to unpack ${archive.path}: ')]);
      // Kept: the archive is likelier fine than the disk it was unpacked to.
      expect(archive.existsSync(), isTrue);
      if (!Platform.isWindows) {
        // What tar printed, after its exit code - not the code alone.
        expect(errors().single, matches(RegExp(r'tar exited with \d+; \S')));
      }
    });

    test('says when its archive is no archive at all', () async {
      // tar refuses it; the zip reader unpacks it into nothing, which the
      // missing toolchain then says.
      final archive = archiveInPlace()..writeAsStringSync('not an archive');

      expect(await deployer.deploy(), isFalse);

      expect(errors(), [contains(archive.path)]);
    });

    test('says when its archive held no toolchain', () async {
      final archive = archiveInPlace()
        ..writeAsBytesSync(archiveOf({'not-the-toolchain/VERSION': '39'}));

      expect(await deployer.deploy(), isFalse);

      expect(errors(), [
        allOf(
          startsWith('No toolchain at '),
          contains(archive.path),
          contains('the archive is damaged, or holds something else'),
        ),
      ]);
      // So the next deploy downloads it again, rather than failing on it.
      expect(archive.existsSync(), isFalse);
    });
  });
}
