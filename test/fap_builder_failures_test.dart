import 'dart:io';

import 'package:dartufbt/dartufbt.dart';
import 'package:test/test.dart';

import 'fake_toolchain.dart';

/// What a failed build hands its caller: a result carrying the whole failure,
/// logged, when the app is at fault, and an environment failure thrown on,
/// for the caller to keep, when this computer is.
void main() {
  late Directory home;
  late Directory app;
  late List<UfbtMessageEvent> errors;
  late FapBuilder builder;

  setUp(() {
    home = Directory.systemTemp.createTempSync('fap_builder_home');
    app = Directory.systemTemp.createTempSync('fap_builder_app');
    File(UfbtPaths.join(app.path, 'application.fam')).writeAsStringSync(
      'App(appid="hello", apptype=FlipperAppType.EXTERNAL, '
      'entry_point="hello_main")\n',
    );
    File(UfbtPaths.join(app.path, 'hello.c')).writeAsStringSync('int x;\n');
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
    test('buildAll throws it on, for the caller to keep', () async {
      await expectLater(
        builder.buildAll(appDir: app),
        throwsA(isA<FapEnvironmentException>()),
      );
      expect(errors, isEmpty, reason: 'the caller would keep it twice');
    });

    test('buildOne does the same', () async {
      await expectLater(
        builder.buildOne(appDir: app, appid: 'hello'),
        throwsA(isA<FapEnvironmentException>()),
      );
      expect(errors, isEmpty, reason: 'the caller would keep it twice');
    });
  });

  group('with a gcc that fails', () {
    late FakeToolchain toolchain;

    setUpAll(() async => toolchain = await FakeToolchain.compile());

    void deploy(String mode) => toolchain.deploy(home, mode);

    test(
      'buildAll returns the failure whole when gcc rejects the source',
      () async {
        deploy('talk');

        final results = await builder.buildAll(appDir: app);

        final failure = results.single.failure;
        expect(results.single.success, isFalse);
        expect(failure, isNot(isA<FapEnvironmentException>()));
        expect(failure?.output, contains("unknown type name 'NfcListener'"));
        expect(failure?.diagnostics, contains('arm-none-eabi-gcc'));
        // The only record of it: a caller that gets a failure logs nothing.
        expect(errors.single.message, failure?.reported);
      },
    );

    test('buildOne does the same', () async {
      deploy('talk');

      final results = await builder.buildOne(appDir: app, appid: 'hello');

      final failure = results.single.failure;
      expect(failure?.output, contains("unknown type name 'NfcListener'"));
      expect(errors.single.message, failure?.reported);
    });

    test('an app is what stopped it, when a plugin of its own did', () async {
      deploy('talk');
      File(UfbtPaths.join(app.path, 'application.fam')).writeAsStringSync(
        'App(appid="hello_plugin", apptype=FlipperAppType.PLUGIN, '
        'entry_point="hello_plugin_ep", requires=["hello"], '
        'fal_embedded=True)\n',
        mode: FileMode.append,
      );

      final result = await builder.build(appDir: app, appid: 'hello');

      expect(result.success, isFalse);
      expect(result.app?.appid, 'hello_plugin', reason: 'built first');
      expect(
        result.failure?.output,
        contains("unknown type name 'NfcListener'"),
      );
    });

    // `buildAll` stops at the first app that does not build, whichever it is.
    test('an app asked for by name is built without its neighbour', () async {
      deploy('talk');
      File(UfbtPaths.join(app.path, 'application.fam')).writeAsStringSync(
        'App(appid="other", apptype=FlipperAppType.EXTERNAL, '
        'entry_point="other_main", targets=["f18"])\n'
        'App(appid="other_plugin", apptype=FlipperAppType.PLUGIN, '
        'entry_point="other_ep", requires=["other"], fal_embedded=True)\n'
        'App(appid="hello", apptype=FlipperAppType.EXTERNAL, '
        'entry_point="hello_main")\n',
      );

      final result = await builder.build(appDir: app, appid: 'hello');

      expect(result.app?.appid, 'hello');
    });

    test('a gcc that says nothing is thrown on, saying what ran', () async {
      deploy('silent');

      await expectLater(
        builder.buildAll(appDir: app),
        throwsA(
          isA<FapToolchainException>().having(
            (e) => e.reported,
            'reported',
            allOf(
              contains('it wrote nothing to stdout or stderr'),
              contains('arm-none-eabi-gcc'),
            ),
          ),
        ),
      );
      expect(errors, isEmpty, reason: 'the caller would keep it twice');
    });
  });
}
