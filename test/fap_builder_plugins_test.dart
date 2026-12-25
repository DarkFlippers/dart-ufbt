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
  List<String> carried(FapBuildResult result) {
    expect(
      result.success,
      isTrue,
      reason: '${result.failure?.reported}\n${result.failure?.output}',
    );
    return [
      for (final match in RegExp(
        r'plugins/(\w+)\.fal',
      ).allMatches(latin1.decode(result.fap!.readAsBytesSync())))
        match[1]!,
    ];
  }

  for (final (how, appid) in [('buildAll', null), ('buildOne', 'hello')]) {
    test(
      'an app built again by $how has only the plugins it has now',
      () async {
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
      },
    );
  }

  test('each app of a manifest with two has only its own', () async {
    Future<Map<String, List<String>>> build(String plugin) async {
      manifest({
        'hello': ['hello_$plugin'],
        'other': ['other_$plugin'],
      });
      final results = await builder.buildAll(appDir: source);
      return {
        for (final result in results)
          if (result.app!.isRunnable) result.app!.appid: carried(result),
      };
    }

    expect(await build('old'), {
      'hello': ['hello_old'],
      'other': ['other_old'],
    });
    expect(await build('new'), {
      'hello': ['hello_new'],
      'other': ['other_new'],
    });
  });

  // Clearing the folder after a build would pass the tests above, and leave
  // what earlier versions of this package put there.
  test('a plugin an earlier version of the builder left is left out', () async {
    manifest({
      'hello': ['plugin'],
    });
    await builder.build(appDir: source);
    final [plugin] = home
        .listSync(recursive: true)
        .whereType<File>()
        .where((file) => file.parent.path.endsWith('plugins'))
        .toList();
    plugin.copySync(UfbtPaths.join(plugin.parent.path, 'left.fal'));

    expect(carried(await builder.build(appDir: source)), ['plugin']);
  });
}
