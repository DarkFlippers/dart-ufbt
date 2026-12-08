import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../core/directory_swap.dart';
import '../core/ufbt_paths.dart';
import '../core/zip_extract.dart';
import '../log/logger.dart';
import '../net/file_fetcher.dart';

class UfbtToolchainInfo {
  const UfbtToolchainInfo({
    required this.archDir,
    required this.version,
    required this.url,
    required this.installedVersion,
    required this.isDeployed,
  });

  final String archDir;
  final String version;
  final String url;
  final String? installedVersion;
  final bool isDeployed;

  bool get isUpToDate => isDeployed && installedVersion == version;
}

class UfbtToolchainDeployer {
  UfbtToolchainDeployer({
    required this.logger,
    required this.paths,
    required this.fetcher,
  });

  static const String fallbackVersion = '39';
  static const String urlRoot =
      'https://update.flipperzero.one/builds/toolchain';

  final UfbtLogger logger;
  final UfbtPaths paths;
  final UfbtFileFetcher fetcher;

  String get archDirName => UfbtPaths.hostArchDir;

  String get toolchainVersion {
    final override = Platform.environment['FBT_TOOLCHAIN_VERSION'];
    if (override != null && override.isNotEmpty) return override;

    final script = Platform.isWindows ? paths.fbtenvCmd : paths.fbtenvScript;
    if (script.existsSync()) {
      final pattern = Platform.isWindows
          ? RegExp(r'FLIPPER_TOOLCHAIN_VERSION=(\d+)')
          : RegExp(r'FBT_TOOLCHAIN_VERSION=[^\n]*?"(\d+)"');
      final match = pattern.firstMatch(script.readAsStringSync());
      if (match != null) return match.group(1)!;
    }
    return fallbackVersion;
  }

  String toolchainUrl(String version) {
    final suffix = Platform.isWindows ? 'zip' : 'tar.gz';
    return '$urlRoot/gcc-arm-none-eabi-12.3-$archDirName-flipper-$version'
        '.$suffix';
  }

  UfbtToolchainInfo status() {
    final version = toolchainVersion;
    final archDir = paths.toolchainArchDir(archDirName);
    final versionFile = File(UfbtPaths.join(archDir.path, 'VERSION'));
    return UfbtToolchainInfo(
      archDir: archDir.path,
      version: version,
      url: toolchainUrl(version),
      installedVersion: versionFile.existsSync()
          ? versionFile.readAsStringSync().trim()
          : null,
      isDeployed: archDir.existsSync(),
    );
  }

  Future<bool> deploy({bool force = false}) async {
    final info = status();

    if (!force && info.isDeployed && info.installedVersion != null) {
      if (info.isUpToDate) return true;
      if (!Platform.isWindows) {
        logger.raw('FBT: starting toolchain upgrade process..');
      }
    }

    return Platform.isWindows ? _deployWindows(info) : _deployUnix(info);
  }

  Future<bool> _deployUnix(UfbtToolchainInfo info) async {
    if (!await _checkTar()) return false;

    final archiveName = info.url.split('/').last;
    final distDirName = archiveName.replaceAll('-${info.version}.tar.gz', '');
    final archiveFile = File(
      UfbtPaths.join(paths.toolchainDir.path, archiveName),
    );

    logger.raw('Checking if downloaded toolchain tgz exists..', newline: false);
    if (archiveFile.existsSync()) {
      logger.raw('yes');
    } else {
      logger.raw('no');
      logger.raw('Downloading toolchain:');
      if (!await _download(info, usePartFile: true)) return false;
      logger.raw('done');
    }

    final archDir = Directory(info.archDir);
    DirectorySwap.recoverInterrupted(archDir, onWarning: logger.warning);

    logger.raw("Unpacking toolchain to '${paths.toolchainDir.path}':");
    paths.toolchainDir.createSync(recursive: true);
    if (!await _unpackTar(archiveFile)) return false;

    final distDir = Directory(
      UfbtPaths.join(paths.toolchainDir.path, distDirName),
    );
    if (!distDir.existsSync()) return _unpackedNothing(archiveFile, distDir);
    // Renamed onto the staging name before the swap, so that a run which dies
    // here leaves something recoverInterrupted sweeps. Left under its own
    // name, an unpacked tree of ~1GB is orphaned for good - and since the dist
    // name carries no version, the next unpack would tar into it and merge the
    // previous toolchain's binaries into the new one.
    final staging = DirectorySwap.staging(archDir);
    if (staging.existsSync()) await staging.delete(recursive: true);
    distDir.renameSync(staging.path);

    // Swapped in rather than moved into a hole cleared earlier: the installed
    // toolchain stays whole until the unpack has produced a complete one, so
    // an unpack that fails no longer costs a toolchain that was working.
    await DirectorySwap.swapIn(archDir, staging, onWarning: logger.warning);

    // Unlinked here, not before the unpack. While the tree was deleted up
    // front, a failure in between left nothing for the link to point at; now
    // the tree survives, so dropping the link early would leave a toolchain
    // that status() reports as installed with nothing linking to it, and the
    // up-to-date early return would never repair it.
    final currentLink = paths.toolchainCurrentLink;
    if (_linkExists(currentLink)) currentLink.deleteSync();

    logger.raw("linking toolchain to 'current'..", newline: false);
    logger.raw(await _linkCurrent(archDir) ? 'done' : 'skipped');

    _cleanup();
    return true;
  }

  /// Fetches the toolchain archive, answering whether it arrived.
  ///
  /// The reason this reports the cause, and at a level a consumer can route:
  /// both call sites used `logger.raw`, which carries no level, so in
  /// qUnleashed a failure reached an in-memory console and nothing else. A
  /// full disk and a dead network both read as one line naming the URL, and
  /// the only thing reported was `Toolchain deploy failed` a layer up with no
  /// reason attached to it.
  Future<bool> _download(
    UfbtToolchainInfo info, {
    bool usePartFile = false,
  }) async {
    try {
      await fetcher.fetchFile(
        info.url,
        paths.toolchainDir,
        usePartFile: usePartFile,
      );
      return true;
    } catch (e) {
      logger.error('Failed to download ${info.url}: $e');
      return false;
    }
  }

  Future<bool> _deployWindows(UfbtToolchainInfo info) async {
    final archiveName = info.url.split('/').last;
    final distDirName = archiveName.replaceAll('-${info.version}.zip', '');
    // Downloaded and unpacked beside the toolchain, as on the other
    // platforms. Upstream's script does both inside the SDK's folder - its
    // own "TODO FL-3536: fix path to download_dir" - which holds there only
    // because the script ships with the SDK. Installed on its own, the
    // toolchain left that folder behind with no SDK in it; and the move into
    // place is a rename, which does not cross drives, so a toolchain path on
    // another drive could not have taken it.
    final archiveFile = File(
      UfbtPaths.join(paths.toolchainDir.path, archiveName),
    );
    final archDir = Directory(info.archDir);
    DirectorySwap.recoverInterrupted(archDir, onWarning: logger.warning);

    if (!archiveFile.existsSync()) {
      logger.raw('Downloading Windows toolchain..', newline: false);
      // Under a .part name, as elsewhere: an app closed during the download
      // left a cut-off zip under the archive's own name, which every deploy
      // after that took as downloaded and failed to unpack.
      if (!await _download(info, usePartFile: true)) return false;
      logger.raw('done!');
    }

    paths.toolchainDir.createSync(recursive: true);

    final distDir = Directory(
      UfbtPaths.join(paths.toolchainDir.path, distDirName),
    );
    if (distDir.existsSync()) {
      logger.raw('Cleaning up temp toolchain path..');
      await distDir.delete(recursive: true);
    }

    logger.raw('Extracting Windows toolchain..', newline: false);
    if (!await _unpackZip(archiveFile)) return false;

    logger.raw('moving..', newline: false);
    if (!distDir.existsSync()) return _unpackedNothing(archiveFile, distDir);
    // Onto the staging name first, so an interrupted run leaves something
    // recoverInterrupted knows to sweep.
    final staging = DirectorySwap.staging(archDir);
    if (staging.existsSync()) await staging.delete(recursive: true);
    distDir.renameSync(staging.path);

    // Swapped in at the end rather than moved into a hole cleared before the
    // download: an installed toolchain now survives a download or an unpack
    // that fails.
    await DirectorySwap.swapIn(archDir, staging, onWarning: logger.warning);

    final currentLink = paths.toolchainCurrentLink;
    if (_linkExists(currentLink)) {
      logger.raw("Unlinking 'current'..", newline: false);
      currentLink.deleteSync();
      logger.raw('done!');
    }

    logger.raw("linking to 'current'..", newline: false);
    logger.raw(await _linkCurrent(archDir) ? 'done!' : 'skipped');

    logger.raw('Cleaning up temporary files..', newline: false);
    if (archiveFile.existsSync()) archiveFile.deleteSync();
    logger.raw('done!');
    return true;
  }

  /// Points 'current' at the deployed toolchain the way fbtenv does: a
  /// junction on Windows, where a symlink would need admin rights, a symlink
  /// elsewhere. An unlinked toolchain still builds from its arch dir, so a
  /// failure here only warns instead of failing the deploy.
  Future<bool> _linkCurrent(Directory archDir) async {
    final link = paths.toolchainCurrentLink;
    try {
      if (Platform.isWindows) {
        final result = await Process.run('cmd', [
          '/c',
          'mklink',
          '/J',
          link.path,
          archDir.path,
        ]);
        if (result.exitCode != 0) {
          throw ProcessException(
            'mklink',
            ['/J', link.path, archDir.path],
            '${result.stdout}${result.stderr}'.trim(),
            result.exitCode,
          );
        }
      } else {
        link.createSync(archDir.path);
      }
    } catch (e) {
      logger.warning(
        "Could not link '${link.path}': $e. "
        'The toolchain stays usable at ${archDir.path}.',
      );
      return false;
    }
    return true;
  }

  Future<bool> _checkTar() async {
    logger.raw('Checking for tar..', newline: false);
    try {
      final result = await Process.run('tar', ['--version']);
      if (result.exitCode != 0) {
        logger.raw('no');
        return false;
      }
    } catch (_) {
      logger.raw('no');
      return false;
    }
    logger.raw('yes');
    return true;
  }

  Future<bool> _unpackTar(File archiveFile) async {
    final task = logger.progress('');

    final process = await Process.start('tar', [
      '-xvf',
      archiveFile.path,
      '-C',
      paths.toolchainDir.path,
    ]);

    // The last lines tar printed on stderr, which say why it failed - "No
    // space left on device", "not in gzip format" - where the exit code says
    // only that it did. The last ones rather than those starting "tar:":
    // the decompressor's lines start with its own name, and bsdtar, which
    // lists what it extracts on stderr, puts an entry's error on the end of
    // that entry's line.
    final lastSaid = <String>[];

    Future<void> count(Stream<List<int>> stream, {bool keep = false}) => stream
        .transform(const Utf8Decoder(allowMalformed: true))
        .transform(const LineSplitter())
        .forEach((line) {
          if (keep) {
            if (lastSaid.length == 3) lastSaid.removeAt(0);
            lastSaid.add(line);
          }
          task.advance();
        });

    await Future.wait([
      count(process.stdout),
      count(process.stderr, keep: true),
    ]);
    final exitCode = await process.exitCode;
    if (exitCode != 0) {
      final why = ['tar exited with $exitCode', ...lastSaid].join('; ');
      task.fail(message: why);
      logger.error('Failed to unpack ${archiveFile.path}: $why');
      return false;
    }
    task.finish();
    return true;
  }

  Future<bool> _unpackZip(File archiveFile) async {
    try {
      await extractZip(archiveFile, paths.toolchainDir, logger);
    } catch (e) {
      // Logged as well as failed, since a failed task's message reaches no
      // log ([UfbtProgressTask.fail]): this was the reason nobody saw - a
      // Windows extract that ran out of disk read only as a toolchain that
      // did not deploy.
      logger.error('Failed to unpack ${archiveFile.path}: $e');
      return false;
    }
    return true;
  }

  /// For an archive that unpacked without the folder its name promises. Not
  /// only one that holds something else: the zip reader takes a file with no
  /// zip's end record - one cut short, or no zip at all - for an empty one,
  /// so on Windows it ends here rather than in [_unpackZip]'s catch. Said,
  /// rather than answered with a bare false, for the same reason as that.
  ///
  /// The archive is deleted, so the next deploy downloads it again: it is of
  /// no use either way, and a deploy reuses whatever archive it finds. Kept,
  /// it failed every deploy after it the same way until it was deleted by
  /// hand. Not after an unpack that failed, where the likelier cause is the
  /// disk and the archive is fine.
  bool _unpackedNothing(File archiveFile, Directory distDir) {
    logger.error(
      'No toolchain at ${distDir.path} after unpacking ${archiveFile.path}: '
      'the archive is damaged, or holds something else',
    );
    try {
      archiveFile.deleteSync();
    } catch (e) {
      logger.warning('Could not remove ${archiveFile.path}: $e');
    }
    return false;
  }

  void _cleanup() {
    logger.raw('Cleaning up..', newline: false);
    final preserve = Platform.environment['FBT_PRESERVE_TAR'];
    if (paths.toolchainDir.existsSync()) {
      for (final entry in paths.toolchainDir.listSync()) {
        if (entry is! File) continue;
        final name = entry.uri.pathSegments.last;
        if (name.endsWith('.part')) {
          entry.deleteSync();
        } else if ((preserve == null || preserve.isEmpty) &&
            name.endsWith('.tar.gz')) {
          entry.deleteSync();
        }
      }
    }
    logger.raw('done');
  }

  static bool _linkExists(Link link) => link.existsSync();
}
