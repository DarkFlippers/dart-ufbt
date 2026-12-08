import 'dart:convert';
import 'dart:io';

import 'package:dartufbt/dartufbt.dart';
import 'package:test/test.dart';

/// What a failed build hands its caller: a result carrying the whole failure
/// when the app is at fault, and an environment failure thrown on - logged
/// first - when this computer is.
void main() {
  late Directory home;
  late Directory app;
  late List<UfbtMessageEvent> errors;
  late FapBuilder builder;

  String join(List<String> parts) => parts.join(Platform.pathSeparator);

  setUp(() {
    home = Directory.systemTemp.createTempSync('fap_builder_home');
    app = Directory.systemTemp.createTempSync('fap_builder_app');
    File(join([app.path, 'application.fam'])).writeAsStringSync(
      'App(appid="hello", apptype=FlipperAppType.EXTERNAL, '
      'entry_point="hello_main")\n',
    );
    File(join([app.path, 'hello.c'])).writeAsStringSync('int x;\n');
    errors = [];
    builder = FapBuilder(
      logger: UfbtLogger(
        sink: (event) {
          if (event is UfbtMessageEvent && event.level == UfbtLogLevel.error) {
            errors.add(event);
          }
        },
      ),
      paths: UfbtPaths(home: home.path),
    );
  });

  tearDown(() {
    home.deleteSync(recursive: true);
    app.deleteSync(recursive: true);
  });

  group('with no SDK deployed', () {
    test('buildAll throws it on, having logged it', () async {
      await expectLater(
        builder.buildAll(appDir: app),
        throwsA(isA<FapEnvironmentException>()),
      );
      expect(errors.map((event) => event.message), [
        contains('SDK is not deployed'),
      ]);
    });

    test('buildOne does the same', () async {
      await expectLater(
        builder.buildOne(appDir: app, appid: 'hello'),
        throwsA(isA<FapEnvironmentException>()),
      );
      expect(errors.map((event) => event.message), [
        contains('SDK is not deployed'),
      ]);
    });
  });

  // An SDK with nothing in it but what the builder reads before it compiles,
  // and a gcc that fails: compiled from Dart, because the builder looks for
  // `arm-none-eabi-gcc.exe` on Windows and a script would not be one. It
  // reads what to do from a `mode` file beside it: the builder passes it this
  // process's environment, and a test has no way to add a variable to that.
  group('with a gcc that fails', () {
    late String fakeGcc;

    setUpAll(() async {
      final dir = Directory.systemTemp.createTempSync('fake_gcc');
      addTearDown(() => dir.deleteSync(recursive: true));
      final source = File(join([dir.path, 'fake_gcc.dart']))
        ..writeAsStringSync(r'''
import 'dart:io';

void main() {
  final bin = File(Platform.resolvedExecutable).parent.path;
  final mode = File('$bin${Platform.pathSeparator}mode').readAsStringSync();
  if (mode == 'talk') {
    stderr.writeln("hello.c:1:1: error: unknown type name 'NfcListener'");
  }
  exitCode = 1;
}
''');
      fakeGcc = join([dir.path, 'gcc${Platform.isWindows ? '.exe' : ''}']);
      final compiled = await Process.run(Platform.resolvedExecutable, [
        'compile',
        'exe',
        source.path,
        '-o',
        fakeGcc,
      ]);
      expect(compiled.exitCode, 0, reason: '${compiled.stderr}');
    });

    /// Deploys the SDK and the toolchain into [home], with gcc in [mode].
    void deploy(String mode) {
      final sdk = join([home.path, 'current']);
      final headers = Directory(join([sdk, 'sdk_headers']))
        ..createSync(recursive: true);
      Directory(join([sdk, 'lib'])).createSync();
      File(join([sdk, 'components.json'])).writeAsStringSync(
        jsonEncode({
          'components': {'sdk_headers.dir': 'sdk_headers', 'lib.dir': 'lib'},
        }),
      );
      File(join([headers.path, 'sdk.opts'])).writeAsStringSync(
        jsonEncode({
          'app_ep_subst': '@APP_EP@',
          'sdk_path_subst': '@SDK@',
          'map_file_subst': '@MAP@',
          'hardware': '7',
          'sdk_symbols': '@SDK@/api_symbols.csv',
        }),
      );
      File(
        join([headers.path, 'api_symbols.csv']),
      ).writeAsStringSync('entry,status,name,type,params\nVersion,+,1.0,,\n');

      final bin = Directory(
        join([UfbtPaths(home: home.path).toolchainRoots.first.path, 'bin']),
      )..createSync(recursive: true);
      final binary = 'arm-none-eabi-gcc${Platform.isWindows ? '.exe' : ''}';
      File(fakeGcc).copySync(join([bin.path, binary]));
      File(join([bin.path, 'mode'])).writeAsStringSync(mode);
    }

    test('buildAll returns the failure whole when gcc says why', () async {
      deploy('talk');

      final results = await builder.buildAll(appDir: app);

      final failure = results.single.failure;
      expect(results.single.success, isFalse);
      expect(failure, isNot(isA<FapEnvironmentException>()));
      expect(failure?.output, contains("unknown type name 'NfcListener'"));
      expect(failure?.diagnostics, contains('arm-none-eabi-gcc'));
    });

    test('buildOne does the same', () async {
      deploy('talk');

      final results = await builder.buildOne(appDir: app, appid: 'hello');

      expect(
        results.single.failure?.output,
        contains("unknown type name 'NfcListener'"),
      );
    });

    test(
      'a gcc that says nothing is thrown on, with what ran in the log',
      () async {
        deploy('silent');

        await expectLater(
          builder.buildAll(appDir: app),
          throwsA(isA<FapToolchainException>()),
        );
        // The exception's own line is only "failed with exit code 1"; with a
        // quiet logger, what ran reaches the log only as part of
        // [FapBuildException.reported].
        expect(errors.map((event) => event.message), [
          allOf(
            contains('it wrote nothing to stdout or stderr'),
            contains('arm-none-eabi-gcc'),
          ),
        ]);
      },
    );
  });
}
