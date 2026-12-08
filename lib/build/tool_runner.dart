import 'dart:convert';
import 'dart:io';

import '../core/command_line.dart';
import '../log/logger.dart';

class FapBuildException implements Exception {
  const FapBuildException(this.message, {this.diagnostics, this.output});

  final String message;

  /// What ran or was to run, for whoever reads the report: the working
  /// directory and the command line, under a line saying the tool printed
  /// nothing when it did not. Null when no tool's failure produced it: this
  /// library refused the app - an unsupported target, the strict import
  /// check - or found the SDK or a toolchain binary missing. Kept out of
  /// [toString] because a compile carries kilobytes of argv; [reported] is
  /// the form for a log.
  final String? diagnostics;

  /// What the tool printed before it failed, all of its stdout and then all of
  /// its stderr: for a compiler, the errors that say why. Null when it printed
  /// nothing, or when no tool ran.
  ///
  /// Not part of [reported]. It quotes the source being compiled, and a log
  /// may leave the machine - a caller shows it to the person who asked for the
  /// build, who can pass it on. [runTool] does echo it to the logger, through
  /// [UfbtLogger.raw]: console text with no level, which a caller that keeps
  /// logs by level does not keep.
  final String? output;

  /// The message with its [diagnostics] under it, for a log rather than a UI.
  String get reported =>
      diagnostics == null ? message : '$message\n$diagnostics';

  @override
  String toString() => message;
}

/// The build could not be finished because this computer's SDK or toolchain
/// cannot do it, as opposed to an app that fails to build: the caller may run
/// the same build somewhere else.
class FapEnvironmentException extends FapBuildException {
  const FapEnvironmentException(super.message, {super.diagnostics});
}

/// A toolchain binary that is there and did not work, without saying why: it
/// would not start, or it ran and exited non-zero printing nothing.
///
/// The other environment failures this library throws are an SDK or a binary
/// that is not there. It is not every broken toolchain: one that fails and
/// says so - gcc's "cannot execute 'cc1'" - comes back as a plain
/// [FapBuildException] with its [output].
class FapToolchainException extends FapEnvironmentException {
  const FapToolchainException(super.message, {super.diagnostics});
}

/// Runs a toolchain binary and answers its stdout, throwing when it exits
/// non-zero: [FapBuildException] with what it printed, or
/// [FapToolchainException] when it printed nothing at all - or could not be
/// started, built for another machine or blocked.
///
/// [executable] has to live in the toolchain's `bin`: that directory is the
/// one put first on PATH, see [toolEnvironment].
///
/// A silent failure is the toolchain failing rather than the app. A compiler
/// that rejects source always says why, so a tool that exits non-zero in
/// silence did not get as far as reading it - on Windows that is how `gcc`
/// reports a `cc1` that started and could not load its DLL.
Future<String> runTool(
  String executable,
  List<String> arguments, {
  required UfbtLogger logger,
  String? workingDirectory,
}) async {
  final command = quotedCommandLine(executable, arguments);
  final name = executable.split(Platform.pathSeparator).last;
  // Only on a failure: reading the current directory can throw itself, on a
  // POSIX one that was deleted, and must not fail a build that would work.
  String where([String verb = 'ran']) =>
      '$verb in: ${workingDirectory ?? Directory.current.path}';
  if (logger.verbose) logger.raw(command);
  final ProcessResult result;
  try {
    result = await Process.run(
      executable,
      arguments,
      workingDirectory: workingDirectory,
      environment: toolEnvironment(
        Platform.environment,
        File(executable).parent.path,
      ),
      includeParentEnvironment: false,
      stdoutEncoding: _toolEncoding,
      stderrEncoding: _toolEncoding,
    );
  } on ProcessException catch (e) {
    // Its toString ends in the whole command line, kilobytes of it for a
    // compile: the line says what went wrong, [diagnostics] what ran.
    throw FapToolchainException(
      '$name could not start: ${e.message.trim()} (error ${e.errorCode})',
      diagnostics: [where('would have run'), command].join('\n'),
    );
  }
  final out = result.stdout as String;
  if (result.exitCode == 0) {
    _echo(logger, (result.stderr as String).trim());
    return out;
  }

  final output = [
    out.trim(),
    (result.stderr as String).trim(),
  ].where((text) => text.isNotEmpty).join('\n');
  _echo(logger, output);

  final message =
      '$name failed with exit code ${describeExitCode(result.exitCode)}';
  if (output.isEmpty) {
    throw FapToolchainException(
      message,
      diagnostics: [
        'it wrote nothing to stdout or stderr',
        where(),
        command,
      ].join('\n'),
    );
  }
  throw FapBuildException(
    message,
    diagnostics: [where(), command].join('\n'),
    output: output,
  );
}

/// How a tool's output is read. gcc repeats the source line it complains
/// about, bytes and all, and a source file need not be UTF-8: the default
/// decoder off Windows rejects a malformed byte, and with it the whole run -
/// exit code and errors both. Windows keeps the system code page, which is
/// how the toolchain spells a path under a non-English user's folder.
final Encoding _toolEncoding = Platform.isWindows
    ? systemEncoding
    : const Utf8Codec(allowMalformed: true);

/// [base] with the toolchain's `bin` first on PATH, which is what fbtenv does
/// before ufbt runs anything.
///
/// Not a nicety on Windows. `cc1.exe` sits in `libexec/gcc/arm-none-eabi/<v>/`
/// and imports `libwinpthread-1.dll`, which the toolchain ships only in
/// `bin/`. Windows looks for a DLL in the loading executable's own folder,
/// the system folders and the current one, then on PATH - and of those only
/// PATH can reach `bin/`. So `gcc.exe` starts and the compiler it spawns does
/// not, and the driver reports a child that failed as exit code 1, having
/// printed nothing. A PATH that happens to carry another copy of the DLL
/// (MSYS2's, Git Bash's) hides all of it.
///
/// The key keeps the case [base] spells it in: Windows reads names
/// case-insensitively, so adding `PATH` beside an existing `Path` would hand
/// the child two of them. `Platform.environment` spells every name in capitals
/// there, so this matters for a map from anywhere else.
Map<String, String> toolEnvironment(
  Map<String, String> base,
  String toolchainBin, {
  bool? windows,
}) {
  final isWindows = windows ?? Platform.isWindows;
  final key = base.keys.firstWhere(
    (name) => isWindows ? name.toUpperCase() == 'PATH' : name == 'PATH',
    orElse: () => 'PATH',
  );
  final current = base[key] ?? '';
  final separator = isWindows ? ';' : ':';
  return Map.of(
    base,
  )..[key] = current.isEmpty ? toolchainBin : '$toolchainBin$separator$current';
}

/// [code] as the platform documents it: Windows reports a process that
/// crashed or could not load as an NTSTATUS, which `Process.run` hands back as
/// a negative int - `-1073741515` is `0xC0000135`, and only the second can be
/// looked up.
String describeExitCode(int code, {bool? windows}) {
  if (code >= 0 || !(windows ?? Platform.isWindows)) return '$code';
  final hex = (code & 0xFFFFFFFF).toRadixString(16).toUpperCase();
  return '0x${hex.padLeft(8, '0')}';
}

void _echo(UfbtLogger logger, String text) {
  for (final line in const LineSplitter().convert(text)) {
    logger.raw(line);
  }
}
