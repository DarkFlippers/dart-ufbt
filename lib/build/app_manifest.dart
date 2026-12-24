import 'dart:io';

import 'fam_parser.dart';

class FlipperManifestException implements Exception {
  const FlipperManifestException(this.message);

  final String message;

  @override
  String toString() => message;
}

enum FlipperAppType {
  service('Service'),
  system('System'),
  app('App'),
  debug('Debug'),
  archive('Archive'),
  settings('Settings'),
  startup('StartupHook'),
  external('External'),
  menuExternal('MenuExternal'),
  extSettings('ExtSettings'),
  metapackage('Package'),
  plugin('Plugin');

  const FlipperAppType(this.value);

  final String value;

  static FlipperAppType? byMemberName(String name) => switch (name) {
    'SERVICE' => service,
    'SYSTEM' => system,
    'APP' => app,
    'DEBUG' => debug,
    'ARCHIVE' => archive,
    'SETTINGS' => settings,
    'STARTUP' => startup,
    'EXTERNAL' => external,
    'MENUEXTERNAL' => menuExternal,
    'EXTSETTINGS' => extSettings,
    'METAPACKAGE' => metapackage,
    'PLUGIN' => plugin,
    _ => null,
  };
}

class FlipperLibrary {
  const FlipperLibrary({
    required this.name,
    required this.fapIncludePaths,
    required this.sources,
    required this.cflags,
    required this.cdefines,
    required this.cincludes,
  });

  final String name;
  final List<String> fapIncludePaths;
  final List<String> sources;
  final List<String> cflags;
  final List<String> cdefines;
  final List<String> cincludes;

  static FlipperLibrary fromCall(FamCall call) {
    final name = _string(call['name']) ?? '';
    return FlipperLibrary(
      name: name,
      fapIncludePaths: _strings(call['fap_include_paths']) ?? const ['.'],
      sources: _strings(call['sources']) ?? const ['*.c*'],
      cflags: _strings(call['cflags']) ?? const [],
      cdefines: _libraryDefines(call['cdefines'], 'library $name'),
      cincludes: _strings(call['cincludes']) ?? const [],
    );
  }
}

class FlipperApplication {
  FlipperApplication({
    required this.appid,
    required this.apptype,
    required this.name,
    required this.entryPoint,
    required this.stackSize,
    required this.sources,
    required this.fapVersion,
    required this.fapIcon,
    required this.fapLibs,
    required this.fapCategory,
    required this.fapAuthor,
    required this.fapDescription,
    required this.fapWeburl,
    required this.cdefines,
    required this.fapIconAssets,
    required this.fapIconAssetsSymbol,
    required this.fapPrivateLibs,
    required this.fapFileAssets,
    required this.targets,
    required this.requires,
    required this.falEmbedded,
    required this.appDir,
  });

  static final RegExp appIdRegex = RegExp(r'^[a-z0-9_]+$');
  static const String manifestName = 'application.fam';

  final String appid;
  final FlipperAppType apptype;
  final String name;
  final String? entryPoint;
  final int stackSize;
  final List<String> sources;
  final List<int> fapVersion;
  final String? fapIcon;
  final List<String> fapLibs;
  final String fapCategory;
  final String fapAuthor;
  final String fapDescription;
  final String fapWeburl;
  final List<String> cdefines;
  final String? fapIconAssets;
  final String? fapIconAssetsSymbol;
  final List<FlipperLibrary> fapPrivateLibs;
  final String? fapFileAssets;
  final List<String> targets;
  final List<String> requires;
  final bool falEmbedded;
  final Directory appDir;

  bool get isExternal =>
      apptype == FlipperAppType.external ||
      apptype == FlipperAppType.menuExternal ||
      apptype == FlipperAppType.extSettings ||
      apptype == FlipperAppType.plugin;

  /// Whether this is an app for a user to start from the SD card, rather than
  /// a plugin another app loads. Not a debug app either: ufbt does not build
  /// those, and `FapBuilder.buildAll`, which does, must not take one for the
  /// app.
  bool get isRunnable => isExternal && apptype != FlipperAppType.plugin;

  bool get doStrictImportChecks => apptype != FlipperAppType.plugin;

  String get artifactExtension =>
      apptype == FlipperAppType.plugin ? 'fal' : 'fap';

  bool supportsHardwareTarget(String target) =>
      targets.contains(target) || targets.contains('all');

  int get versionAsInt =>
      ((fapVersion[0] & 0xFFFF) << 16) | (fapVersion[1] & 0xFFFF);

  static List<FlipperApplication> loadManifest(
    Directory appDir, {
    Map<String, String> environment = const {},
  }) {
    final file = File('${appDir.path}${Platform.pathSeparator}$manifestName');
    if (!file.existsSync()) {
      throw FlipperManifestException('App manifest not found at ${file.path}');
    }

    final calls = FamParser.parseCalls(
      file.readAsStringSync(),
      const {'App'},
      manifestPath: file.path,
      environment: environment,
    );
    if (calls.isEmpty) {
      throw FlipperManifestException('No App() found in ${file.path}');
    }
    return calls.map((call) => fromCall(call, appDir)).toList();
  }

  static FlipperApplication fromCall(FamCall call, Directory appDir) {
    final appid = _string(call['appid']);
    if (appid == null || !appIdRegex.hasMatch(appid)) {
      throw FlipperManifestException(
        "Invalid appid '$appid'. Must match regex '${appIdRegex.pattern}'",
      );
    }

    final typeValue = call['apptype'];
    final apptype = typeValue is FamName
        ? FlipperAppType.byMemberName(typeValue.tail)
        : null;
    if (apptype == null) {
      throw FlipperManifestException('Unknown apptype for $appid');
    }

    final libs = <FlipperLibrary>[];
    final rawLibs = call['fap_private_libs'];
    if (rawLibs is List) {
      for (final lib in rawLibs) {
        if (lib is FamCall) libs.add(FlipperLibrary.fromCall(lib));
      }
    }

    return FlipperApplication(
      appid: appid,
      apptype: apptype,
      name: _string(call['name']) ?? '',
      entryPoint: _string(call['entry_point']),
      stackSize: apptype == FlipperAppType.plugin
          ? 0
          : _int(call['stack_size']) ?? 2048,
      sources: _strings(call['sources']) ?? const ['*.c*'],
      fapVersion: _version(call, appid),
      fapIcon: _string(call['fap_icon']),
      fapLibs: _strings(call['fap_libs']) ?? const [],
      fapCategory: _string(call['fap_category']) ?? '',
      fapAuthor: _string(call['fap_author']) ?? '',
      fapDescription: _string(call['fap_description']) ?? '',
      fapWeburl: _string(call['fap_weburl']) ?? '',
      cdefines: _appDefines(call['cdefines'], appid),
      fapIconAssets: _string(call['fap_icon_assets']),
      fapIconAssetsSymbol: _string(call['fap_icon_assets_symbol']),
      fapPrivateLibs: libs,
      fapFileAssets: _string(call['fap_file_assets']),
      targets: _strings(call['targets']) ?? const ['all'],
      requires: _strings(call['requires']) ?? const [],
      falEmbedded: _bool(call['fal_embedded']) ?? false,
      appDir: appDir,
    );
  }

  static List<int> _version(FamCall call, String appid) {
    if (!call.kwargs.containsKey('fap_version')) return const [0, 1];

    final raw = call['fap_version'];
    final parts = switch (raw) {
      final String text => [
        for (final part in text.split('.')) int.tryParse(part, radix: 10),
      ],
      final List<Object?> list => list,
      _ => const <Object?>[],
    };
    final version = parts.whereType<int>().toList();
    if (version.length < 2 || version.length != parts.length) {
      final hint = raw is double
          ? '. A number drops its trailing zeros: 1.10 becomes 1.1'
          : '';
      throw FlipperManifestException(
        'Invalid fap_version ${FamParser.str(raw)} for $appid: expected whole '
        'numbers, as "1.2" or (1, 2)$hint',
      );
    }
    return version;
  }
}

/// The `cdefines` of an app. fbt unpacks them into a list of its own, so each
/// item is an entry, and of a dict only the names are left.
List<String> _appDefines(Object? value, String appid) =>
    _defines(switch (value) {
      final List<Object?> list => list,
      final Map<Object?, Object?> map => map.keys,
      _ => [value],
    }, appid);

/// The `cdefines` of a private library. These reach SCons as they are, and
/// there a tuple or a dict outside a list is one entry, and a string is split
/// on whitespace.
List<String> _libraryDefines(Object? value, String library) =>
    _defines(switch (value) {
      final String text => RegExp(r'\S+').allMatches(text).map((m) => m[0]),
      final List<Object?> list when !FamParser.isTuple(list) => list,
      _ => [value],
    }, library);

/// [entries] as `NAME` or `NAME=VALUE`, as SCons renders a list of them: a
/// string, a `(name, value)` pair, or a dict of names to values. A value of
/// None, or a tuple of the name alone, leaves the bare name, and an entry of
/// None is skipped.
///
/// Any other entry is refused, as SCons refuses it. A define that is dropped
/// instead is a build that fails somewhere else, or one that succeeds and is
/// wrong.
List<String> _defines(Iterable<Object?> entries, String owner) {
  String define(Object? name, Object? value) => value == null
      ? FamParser.str(name)
      : '${FamParser.str(name)}=${FamParser.str(value)}';

  return [
    for (final entry in entries)
      ...switch (entry) {
        null => const <String>[],
        final String text => [text],
        [final name] => [FamParser.str(name)],
        [final name, final value] => [define(name, value)],
        final Map<Object?, Object?> map => [
          for (final MapEntry(:key, :value) in map.entries) define(key, value),
        ],
        _ => throw FlipperManifestException(
          'Invalid cdefines entry ${FamParser.str(entry)} in $owner: expected '
          '"NAME", "NAME=VALUE" or ("NAME", "VALUE")',
        ),
      },
  ];
}

String? _string(Object? value) => value is String ? value : null;

int? _int(Object? value) => value is int ? value : null;

bool? _bool(Object? value) => value is bool ? value : null;

List<String>? _strings(Object? value) {
  if (value is String) return [value];
  if (value is! List) return null;
  return value.whereType<String>().toList();
}
