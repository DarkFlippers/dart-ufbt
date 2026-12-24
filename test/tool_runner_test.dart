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
    case 'cwd':
      stdout.write(Directory.current.path);
    case 'latin1':
      // "caf\xE9" as Latin-1: not valid UTF-8.
      stderr.add([...'app.c:3:9: error: stray in "caf'.codeUnits, 0xE9, 10]);
      exitCode = 1;
    case 'silent':
      exitCode = int.parse(args[1]);
    case 'say':
      stderr.write(File(args[1]).readAsStringSync());
      exitCode = 1;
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

  Future<String> run(
    String mode, [
    List<String> extra = const [],
    String? workingDirectory,
  ]) => runTool(
    dart,
    [script, mode, ...extra],
    logger: UfbtLogger(),
    workingDirectory: workingDirectory,
  );

  /// A tool that fails printing [text], which reaches it in a file: the
  /// command line is part of what a failure reports.
  Future<String> say(String text) {
    final said = File('${temp.path}${Platform.pathSeparator}said.txt')
      ..writeAsStringSync(text);
    return run('say', [said.path]);
  }

  group('a tool runs', () {
    // The whole reason for the environment: on Windows the compiler gcc
    // spawns loads a DLL that only the toolchain's bin holds. Compared whole
    // rather than with startsWith: the inherited PATH has to survive behind
    // it unchanged, and the Dart SDK's bin - this test's stand-in for the
    // toolchain's - can already be first on a CI runner's PATH, where a
    // prefix check would pass with nothing prepended.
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

    test('in the directory it is given', () async {
      final printed = await run('cwd', const [], temp.path);

      expect(
        Directory(printed).resolveSymbolicLinksSync(),
        temp.resolveSymbolicLinksSync(),
      );
    });
  });

  group('a tool that fails', () {
    test('without a word is this computer, not the app', () async {
      // What gcc does on Windows when cc1 starts and cannot load its DLL: exit
      // non-zero, print nothing.
      // gcc's code is 1; another one shows the message carries the real one.
      final failure = run('silent', ['3'], temp.path);

      await expectLater(
        failure,
        throwsA(
          isA<FapToolchainException>()
              .having(
                (e) => e.message,
                'message',
                '${File(dart).uri.pathSegments.last} failed with exit code 3',
              )
              .having((e) => e.output, 'output', isNull)
              .having(
                (e) => e.diagnostics,
                'diagnostics',
                allOf(
                  contains('it wrote nothing to stdout or stderr'),
                  contains('ran in: ${temp.path}'),
                ),
              ),
        ),
      );
    });

    // Captured from the toolchain with a part of it removed, except for the
    // `dyld` and `GLIBC_2.34` lines, which are worded as in the loaders' source.
    group('saying a part of the toolchain does not run is this computer:', () {
      for (final said in [
        "arm-none-eabi-gcc.exe: fatal error: cannot execute 'cc1': "
            'CreateProcess: No such file or directory\r\n'
            'compilation terminated.\r\n',
        "arm-none-eabi-g++: fatal error: cannot execute 'cc1plus': "
            'execvp: No such file or directory\ncompilation terminated.\n',
        "collect2: fatal error: cannot find 'ld'\ncompilation terminated.\n",
        '/opt/my tools/libexec/gcc/arm-none-eabi/12.3.1/cc1: error while '
            'loading shared libraries: libz.so.1: cannot open shared object '
            'file: No such file or directory\n',
        '/opt/bin/arm-none-eabi-gcc: /lib/x86_64-linux-gnu/libc.so.6: version '
            "`GLIBC_2.34' not found (required by /opt/bin/arm-none-eabi-gcc)\n",
        'dyld[712]: Library not loaded: /usr/lib/libz.1.dylib\n'
            '  Referenced from: <0000> /opt/cc1\n',
        'dyld: Library not loaded: /usr/lib/libz.1.dylib\n',
        'dyld[712]: Symbol not found: _foo\n  Referenced from: <0000> /opt/cc1\n',
      ]) {
        final line = said.split(RegExp(r'\r?\n')).first;
        test(line, () async {
          await expectLater(
            // Under what a compiler can have printed before it.
            say('hello.c:3:1: warning: unused\n$said'),
            throwsA(
              isA<FapEnvironmentException>()
                  // That one is for a failure nobody can explain.
                  .having((e) => e is FapToolchainException, 'silent', isFalse)
                  .having((e) => e.output, 'output', contains(line))
                  .having(
                    (e) => e.reported,
                    'reported',
                    allOf(
                      contains('it said: $line\n'),
                      isNot(contains('hello.c')),
                    ),
                  ),
            ),
          );
        });
      }
    });

    group('saying something close to it is not:', () {
      for (final said in [
        'cc1: fatal error: hello.c: No such file or directory',
        'hello.c:1:10: fatal error: furi_hal.h: No such file or directory',
        "arm-none-eabi-gcc: error: unrecognized command-line option '-fnope'",
        '/opt/arm-none-eabi/bin/ld: cannot find -lfoo: No such file or '
            'directory\ncollect2: error: ld returned 1 exit status',
        // gcc shows the line it rejects, and `#error` is the app's to word.
        "hello.c:3:2: error: #error cannot execute 'cc1'\n"
            "    3 | #error gcc: fatal error: cannot execute 'cc1'",
        'hello.c:3:2: error: #error x: error while loading shared libraries: y',
        'hello.c:9:3: error: expected expression\n'
            '    9 |   puts("x: error while loading shared libraries: y"',
        'hello.c:12001:2: error: expected expression\n'
            '12001 | #error x: error while loading shared libraries: y',
        "hello.c:3:2: error: #error a: b: version `1' not found (required by c",
        "hello.c:12001:2: error: expected expression\n"
            "12001 | #error a: b: version `1' not found (required by c",
        "a: b: version `1\n2' not found (required by c",
        // With `DYLD_PRINT_LIBRARIES` set.
        'dyld[123]: <8A2B> /usr/lib/libz.1.dylib\nhello.c:9: error: no',
        // Another build may have the memory, or the room.
        'arm-none-eabi-gcc: fatal error: Killed signal terminated program cc1',
        'hello.c:9:1: fatal error: error writing to /tmp/a.s: No space left '
            'on device',
      ]) {
        test(said.split('\n').first, () async {
          await expectLater(
            say(said),
            throwsA(
              isA<FapBuildException>()
                  .having((e) => e.output, 'output', said)
                  .having(
                    (e) => e,
                    'type',
                    isNot(isA<FapEnvironmentException>()),
                  ),
            ),
          );
        });
      }
    });

    test('to start is this computer too, in a line without its argv', () async {
      // Built for another machine, or blocked: the file is there, and the OS
      // will not run it. Not executable on POSIX, not a program on Windows.
      final notATool = File('${temp.path}${Platform.pathSeparator}nope.exe')
        ..writeAsStringSync('not a program');

      await expectLater(
        runTool(notATool.path, ['--a-long-argument'], logger: UfbtLogger()),
        throwsA(
          isA<FapToolchainException>()
              .having(
                (e) => e.message,
                'message',
                allOf(
                  startsWith('nope.exe could not start: '),
                  isNot(contains('--a-long-argument')),
                ),
              )
              .having(
                (e) => e.diagnostics,
                'diagnostics',
                allOf(
                  contains('--a-long-argument'),
                  contains('would have run in: '),
                ),
              ),
        ),
      );
    });

    test('keeps output that is not UTF-8', () async {
      // gcc echoes the source line it complains about, in whatever encoding
      // the file was saved in.
      await expectLater(
        run('latin1'),
        throwsA(
          isA<FapBuildException>().having(
            (e) => e.output,
            'output',
            contains('error: stray'),
          ),
        ),
      );
    });

    test('rejecting the source is the app, and keeps what it said', () async {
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
      expect(env.keys.where((name) => name.toUpperCase() == 'PATH'), [
        'Path',
      ], reason: 'a second PATH beside Path leaves the child to pick one');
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
      expect(toolEnvironment({}, '/tc/bin', windows: false), {
        'PATH': '/tc/bin',
      });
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
