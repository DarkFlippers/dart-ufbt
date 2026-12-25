import 'dart:convert';
import 'dart:io';

import 'package:dartufbt/dartufbt.dart';
import 'package:test/test.dart';

import 'fake_toolchain.dart';

/// Which plugins an app carries when it was built here before.
///
/// The builder keeps its work folder between builds, and packed every plugin it
/// found there: one that had been renamed since was in the app twice, under both
/// names. DarkFlippers/qUnleashed#729
void main() {
  late FakeToolchain toolchain;
  late Directory home;
  late Directory source;
  late FapBuilder builder;

  setUpAll(() async => toolchain = await FakeToolchain.compile());

  setUp(() {
    home = Directory.systemTemp.createTempSync('fap_plugins_home');
    source = Directory.systemTemp.createTempSync('fap_plugins_app');
    File(UfbtPaths.join(source.path, 'hello.c')).writeAsStringSync('int x;\n');
    toolchain.deploy(home, 'work');
    builder = FapBuilder(
      logger: UfbtLogger(sink: (_) {}),
      paths: UfbtPaths(home: home.path),
    );
  });

  tearDown(() {
    home.deleteSync(recursive: true);
    source.deleteSync(recursive: true);
  });

  /// Writes a manifest of [apps], each with the plugins embedded in it.
  void manifest(Map<String, List<String>> apps) {
    File(UfbtPaths.join(source.path, 'application.fam')).writeAsStringSync(
      [
        for (final MapEntry(key: app, value: plugins) in apps.entries) ...[
          'App(appid="$app", apptype=FlipperAppType.EXTERNAL, '
              'entry_point="${app}_main")',
          for (final plugin in plugins)
            'App(appid="$plugin", apptype=FlipperAppType.PLUGIN, '
                'entry_point="${plugin}_ep", requires=["$app"], '
                'fal_embedded=True)',
        ],
      ].join('\n'),
    );
  }

  /// The plugins in the built file of the app that [result] is for.
  List<String> carried(FapBuildResult result) => [
    for (final match in RegExp(
      r'plugins/(\w+)\.fal',
    ).allMatches(latin1.decode(result.fap!.readAsBytesSync())))
      match[1]!,
  ];

  for (final (how, appid) in [('with every app', null), ('alone', 'hello')]) {
    test('an app built $how carries the plugins it has now', () async {
      manifest({
        'hello': ['same', 'old_name', 'removed'],
      });
      final before = await builder.build(appDir: source, appid: appid);
      expect(carried(before), ['old_name', 'removed', 'same']);

      manifest({
        'hello': ['same', 'new_name'],
      });
      final after = await builder.build(appDir: source, appid: appid);
      expect(carried(after), ['new_name', 'same']);
    });
  }

  test('and so does each app of a manifest that has more than one', () async {
    manifest({
      'hello': ['hello_old'],
      'other': ['other_old'],
    });
    await builder.buildAll(appDir: source);

    manifest({
      'hello': ['hello_new'],
      'other': ['other_new'],
    });
    final results = await builder.buildAll(appDir: source);
    expect(
      {
        for (final result in results)
          if (result.app!.isRunnable) result.app!.appid: carried(result),
      },
      {
        'hello': ['hello_new'],
        'other': ['other_new'],
      },
    );
  });
}
