import 'dart:convert';
import 'dart:io';

import 'package:dartufbt/dartufbt.dart';
import 'package:test/test.dart';

/// Holds the manifest reader to what fbt's own loader and SCons make of the
/// same files.
/// `tool/record_manifests.py` writes the answers; a manifest added here needs
/// it run again.
void main() {
  final root = Directory(UfbtPaths.join('test', 'manifests'));
  final expected = jsonDecode(
    File(UfbtPaths.join(root.path, 'expected.json')).readAsStringSync(),
  ) as Map<String, dynamic>;

  List<FlipperApplication> load(String name) => FlipperApplication.loadManifest(
    Directory(UfbtPaths.join(root.path, name)),
  );

  test('every manifest has a recorded answer', () {
    final manifests = root.listSync().whereType<Directory>().map(
      (dir) => dir.uri.pathSegments.lastWhere((segment) => segment.isNotEmpty),
    );
    expect(manifests, unorderedEquals(expected.keys));
  });

  for (final MapEntry(key: name, value: apps) in expected.entries) {
    if (apps case {'refused': final String reason}) {
      test('$name is refused, as fbt refuses it: $reason', () {
        // The fixture is named after the field at fault.
        final field = name.startsWith('version') ? 'fap_version' : 'cdefines';
        expect(() => load(name), _refuses(field));
      });
    } else {
      test('$name reads as fbt reads it', () {
        expect(load(name).map(_application).toList(), apps);
      });
    }
  }

  // The app that loads a plugin may provide it. `FapBuilder` refuses any other
  // app that does, as it would not start.
  test('only a plugin may import what the firmware does not have', () {
    final dir = Directory.systemTemp.createTempSync('app_manifest');
    addTearDown(() => dir.deleteSync(recursive: true));
    File(UfbtPaths.join(dir.path, 'application.fam')).writeAsStringSync(
      'App(appid="game", apptype=FlipperAppType.EXTERNAL)\n'
      'App(appid="level", apptype=FlipperAppType.PLUGIN, requires=["game"])\n',
    );

    expect(
      {
        for (final app in FlipperApplication.loadManifest(dir))
          app.appid: app.doStrictImportChecks,
      },
      {'game': true, 'level': false},
    );
  });

  test('a refusal says where to look', () {
    void refused(String name, String where) =>
        expect(() => load(name), _refuses(where));

    refused('version_float', 'for version_float');
    refused('version_float', '1.10 becomes 1.1');
    refused('defines_number', 'in defines_number');
    refused('defines_number_in_lib', 'in library lib');
  });

  test('Windows line endings read as Python reads them', () {
    final dir = Directory.systemTemp.createTempSync('app_manifest');
    addTearDown(() => dir.deleteSync(recursive: true));
    File(UfbtPaths.join(dir.path, 'application.fam')).writeAsStringSync(
      'App(\r\n'
      '    appid="crlf",\r\n'
      '    apptype=FlipperAppType.EXTERNAL,\r\n'
      '    fap_description="""Two\r\nlines""",\r\n'
      ')\r\n',
    );

    final app = FlipperApplication.loadManifest(dir).single;

    expect(app.fapDescription, 'Two\nlines');
  });

  test('a settings app is one to build and install, as a .fap', () {
    final app = load('settings').single;

    expect(app.isExternal, isTrue);
    expect(app.artifactExtension, 'fap');
  });
}

Matcher _refuses(String saying) => throwsA(
  isA<FlipperManifestException>().having(
    (e) => e.message,
    'message',
    contains(saying),
  ),
);

Map<String, Object?> _application(FlipperApplication app) => {
  'appid': app.appid,
  'apptype': app.apptype.value,
  'name': app.name,
  'entry_point': app.entryPoint,
  'stack_size': app.stackSize,
  'sources': app.sources,
  'fap_version': app.fapVersion,
  'fap_icon': app.fapIcon,
  'fap_libs': app.fapLibs,
  'fap_category': app.fapCategory,
  'fap_author': app.fapAuthor,
  'fap_description': app.fapDescription,
  'fap_weburl': app.fapWeburl,
  'cdefines': app.cdefines,
  'fap_icon_assets': app.fapIconAssets,
  'fap_icon_assets_symbol': app.fapIconAssetsSymbol,
  'fap_private_libs': [for (final lib in app.fapPrivateLibs) _library(lib)],
  'fap_file_assets': app.fapFileAssets,
  'targets': app.targets,
  'requires': app.requires,
  'fal_embedded': app.falEmbedded,
};

Map<String, Object?> _library(FlipperLibrary lib) => {
  'name': lib.name,
  'fap_include_paths': lib.fapIncludePaths,
  'sources': lib.sources,
  'cflags': lib.cflags,
  'cdefines': lib.cdefines,
  'cincludes': lib.cincludes,
};
