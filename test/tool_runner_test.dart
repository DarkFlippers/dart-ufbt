import 'dart:io';

import 'package:dartufbt/dartufbt.dart';
import 'package:test/test.dart';

/// Stands in for a toolchain binary: the Dart VM running this script, so the
/// tests spawn a real process on every platform without shipping one.
const String _fakeTool = r'''
import 'dart:io';

void main(List<String> args) {
  switch (args.first) {
    case 'path':
      stdout.write(Platform.environment['PATH']);
    case 'silent':
      exitCode = int.parse(args[1]);
    case 'talk':
      stderr.writeln('app.c:12:5: error: unknown type name');
      exitCode = 1;
  }
}
''';

void main() {
  final dart = Platform.resolvedExecutable;
  final toolchainBin = File(dart).parent.path;
  late Directory temp;
  late String script;

  setUpAll(() {
    temp = Directory.systemTemp.createTempSync('tool_runner_test');
    script = '${temp.path}${Platform.pathSeparator}tool.dart';
    File(script).writeAsStringSync(_fakeTool);
  });

  tearDownAll(() => temp.deleteSync(recursive: true));

  Future<String> run(String mode, [List<String> extra = const []]) =>
      runTool(dart, [script, mode, ...extra], logger: UfbtLogger());

  group('a tool runs', () {
    // The whole reason for the environment: on Windows the compiler gcc
    // spawns loads a DLL that only the toolchain's bin holds. Compared whole
    // rather than with startsWith, because CI puts the Dart SDK's bin - this
    // test's stand-in for the toolchain's - first on PATH already.
    test('with the directory it lives in first on PATH', () async {
      final key = Platform.environment.keys.firstWhere(
        (name) => name.toUpperCase() == 'PATH',
      );
      final inherited = Platform.environment[key]!;

      expect(
        await run('path'),
        '$toolchainBin${Platform.isWindows ? ';' : ':'}$inherited',
      );
    });
  });

  group('a tool that fails', () {
    test('without a word is this computer, not the app', () async {
      // What gcc does when cc1 cannot start: exit 1, print nothing.
      final failure = run('silent', ['3']);

      await expectLater(
        failure,
        throwsA(
          isA<FapEnvironmentException>()
              .having((e) => e.message, 'message', endsWith('exit code 3'))
              .having((e) => e.output, 'output', isNull)
              .having(
                (e) => e.diagnostics,
                'diagnostics',
                contains('it wrote nothing to stdout or stderr'),
              ),
        ),
      );
    });

    test('saying why is the app, and keeps what it said', () async {
      final failure = run('talk');

      await expectLater(
        failure,
        throwsA(
          isA<FapBuildException>()
              .having((e) => e, 'type', isNot(isA<FapEnvironmentException>()))
              .having(
                (e) => e.output,
                'output',
                contains('app.c:12:5: error: unknown type name'),
              )
              .having((e) => e.diagnostics, 'diagnostics', contains(script))
              // A compiler quotes the source it rejects, and a log leaves the
              // machine: the output is for the person who asked for the build.
              .having(
                (e) => e.reported,
                'reported',
                isNot(contains('unknown type name')),
              ),
        ),
      );
    });
  });

  group('toolEnvironment', () {
    test('puts the toolchain first on Windows, keeping the spelling', () {
      final env = toolEnvironment(
        {'Path': r'C:\Windows', 'SystemRoot': r'C:\Windows'},
        r'C:\tc\bin',
        windows: true,
      );

      expect(env['Path'], r'C:\tc\bin;C:\Windows');
      expect(
        env.keys.where((name) => name.toUpperCase() == 'PATH'),
        ['Path'],
        reason: 'a second PATH beside Path leaves the child to pick one',
      );
      expect(env['SystemRoot'], r'C:\Windows');
    });

    test('reads PATH case-sensitively elsewhere', () {
      final env = toolEnvironment(
        {'PATH': '/usr/bin', 'Path': 'not this'},
        '/tc/bin',
        windows: false,
      );

      expect(env['PATH'], '/tc/bin:/usr/bin');
      expect(env['Path'], 'not this');
    });

    test('makes a PATH when there is none', () {
      expect(
        toolEnvironment({}, '/tc/bin', windows: false),
        {'PATH': '/tc/bin'},
      );
    });

    test('leaves the map it was given alone', () {
      final base = {'PATH': '/usr/bin'};
      toolEnvironment(base, '/tc/bin', windows: false);
      expect(base, {'PATH': '/usr/bin'});
    });
  });

  group('describeExitCode', () {
    test('names a Windows NTSTATUS the way it is looked up', () {
      expect(describeExitCode(-1073741515, windows: true), '0xC0000135');
    });

    test('leaves an ordinary code alone', () {
      expect(describeExitCode(1, windows: true), '1');
      expect(describeExitCode(-11, windows: false), '-11');
    });
  });
}
