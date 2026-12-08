import 'dart:io';

import 'package:dartufbt/dartufbt.dart';
import 'package:test/test.dart';

/// An environment failure is thrown on so the caller can build elsewhere - and
/// that used to mean nobody logged what ran, because the caller's own line is
/// the one-line `toString`. Driven by an SDK that is not there, the one
/// environment failure reachable without a toolchain.
void main() {
  late Directory home;
  late Directory app;
  late List<UfbtMessageEvent> errors;
  late FapBuilder builder;

  setUp(() {
    home = Directory.systemTemp.createTempSync('fap_builder_home');
    app = Directory.systemTemp.createTempSync('fap_builder_app');
    File('${app.path}${Platform.pathSeparator}application.fam')
        .writeAsStringSync(
          'App(appid="hello", apptype=FlipperAppType.EXTERNAL, '
          'entry_point="hello_main")\n',
        );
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
}
