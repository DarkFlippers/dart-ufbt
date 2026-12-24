import 'dart:io';

import 'package:dartufbt/dartufbt.dart';
import 'package:test/test.dart';

/// Which of the apps a manifest builds [FapBuilder.build] returns.
///
/// The caller installs that file under the name of the app it asked for. An
/// app with an embedded plugin came back as the plugin: plugins are built
/// first, and were taken for apps.
void main() {
  late Directory dir;

  setUp(() => dir = Directory.systemTemp.createTempSync('fap_builder_choice'));
  tearDown(() => dir.deleteSync(recursive: true));

  /// Builds a manifest of [apps], in the order the real builder does them.
  Future<FapBuildResult> build(List<String> apps, {String? appid}) {
    File(UfbtPaths.join(dir.path, 'application.fam'))
        .writeAsStringSync(apps.join('\n'));
    return _BuiltAlready(dir).build(appDir: dir, appid: appid);
  }

  const app =
      'App(appid="hello", apptype=FlipperAppType.EXTERNAL, '
      'entry_point="hello_main")';
  const embedded =
      'App(appid="hello_plugin", apptype=FlipperAppType.PLUGIN, '
      'entry_point="hello_plugin_ep", requires=["hello"], fal_embedded=True)';
  const separate =
      'App(appid="other_plugin", apptype=FlipperAppType.PLUGIN, '
      'entry_point="other_plugin_ep", requires=["hello"])';

  test('an app with an embedded plugin is the app', () async {
    final result = await build([app, embedded]);
    expect(result.app!.appid, 'hello');
  });

  test('and one whose manifest names a plugin first', () async {
    final result = await build([separate, app]);
    expect(result.app!.appid, 'hello');
  });

  /// An app of [type] with nothing else to tell it from the one it is beside.
  String other(String type) =>
      'App(appid="other", apptype=FlipperAppType.$type, '
      'entry_point="other_main")';

  test('and one whose manifest names a debug app first', () async {
    final result = await build([other('DEBUG'), app]);
    expect(result.app!.appid, 'hello');
  });

  for (final type in ['MENUEXTERNAL', 'EXTSETTINGS']) {
    test('$type is an app too', () async {
      final result = await build([
        'App(appid="hello", apptype=FlipperAppType.$type, '
            'entry_point="hello_main")',
        embedded,
      ]);
      expect(result.app!.appid, 'hello');
    });
  }

  test(
    'a manifest with no app to run is refused, saying what it has',
    () async {
      await expectLater(
        build([separate, other('SERVICE'), other('DEBUG')]),
        throwsA(
          isA<FapBuildException>().having(
            (e) => '$e',
            'message',
            contains(
              'only other_plugin (Plugin), other (Service), other (Debug)',
            ),
          ),
        ),
      );
    },
  );

  test('a plugin can still be asked for by name', () async {
    final result = await build([app, embedded], appid: 'hello_plugin');
    expect(result.app!.appid, 'hello_plugin');
  });

  test('a name the manifest does not have is refused', () async {
    await expectLater(
      build([app, embedded], appid: 'nobody'),
      throwsA(
        isA<FapBuildException>().having(
          (e) => '$e',
          'message',
          contains(
            'No app "nobody" in manifest, only '
            'hello_plugin (Plugin), hello (External)',
          ),
        ),
      ),
    );
  });
}

/// The builder with the compiling left out, which needs a toolchain.
class _BuiltAlready extends FapBuilder {
  _BuiltAlready(Directory home)
    : super(
        logger: UfbtLogger(sink: (_) {}),
        paths: UfbtPaths(home: home.path),
      );

  @override
  Future<List<FapBuildResult>> buildAll({
    required Directory appDir,
    Directory? outputDir,
  }) async {
    final apps = FlipperApplication.loadManifest(appDir);
    return [
      for (final app in [
        ...apps.where((app) => app.falEmbedded),
        ...apps.where((app) => !app.falEmbedded),
      ])
        FapBuildResult(success: true, app: app),
    ];
  }
}
