import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import '../core/ufbt_paths.dart';
import '../log/logger.dart';
import 'api_symbols.dart';
import 'app_manifest.dart';
import 'elf_manifest.dart';
import 'fastfap.dart';
import 'file_assets.dart';
import 'icon.dart';
import 'icon_assets.dart';
import 'sdk_opts.dart';
import 'source_glob.dart';
import 'tool_runner.dart';

class FapBuildResult {
  const FapBuildResult({
    required this.success,
    required this.app,
    this.fap,
    this.debugElf,
    this.unresolvedSymbols = const [],
    this.error,
    this.failure,
    this.distPath,
  });

  final bool success;
  final FlipperApplication? app;
  final File? fap;
  final File? debugElf;

  /// Symbols the built file imports that the firmware's API lacks or disables.
  /// Only a plugin has any, since the app that loads it may provide them; any
  /// other app fails to build.
  final List<String> unresolvedSymbols;
  final String? error;

  /// What [error] was read from, with the tool's output and what ran: a
  /// caller that shows a failure needs more than its one line. Null on
  /// success; without output or diagnostics when this library refused the
  /// app itself rather than a tool failing, as on a target it does not
  /// support or the strict import check.
  final FapBuildException? failure;

  /// Where the artifact belongs on the SD card, relative to its root, the way
  /// fbt lays out `dist_entries`. Null for plugins embedded into their app.
  final String? distPath;
}

class FapBuilder {
  FapBuilder({required this.logger, required this.paths});

  final UfbtLogger logger;
  final UfbtPaths paths;

  static const String metaSection = '.fapmeta';
  static const String fileAssetsSection = '.fapassets';

  static List<String> manifestDefines(List<String> cdefines) =>
      cdefines.map(SdkOpts.unquote).toList();

  Directory get _sdkDir => paths.currentSdkDir;

  Map<String, dynamic> get _components {
    final file = File(UfbtPaths.join(_sdkDir.path, 'components.json'));
    if (!file.existsSync()) {
      throw const FapEnvironmentException(
        'SDK is not deployed: components.json not found',
      );
    }
    final json = jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
    return Map<String, dynamic>.from(json['components'] as Map);
  }

  Directory _component(String key) =>
      Directory(UfbtPaths.join(_sdkDir.path, _components[key] as String));

  String _tool(String name) {
    final binary = 'arm-none-eabi-$name${Platform.isWindows ? '.exe' : ''}';
    for (final root in paths.toolchainRoots) {
      final file = File(UfbtPaths.join(root.path, 'bin', binary));
      if (file.existsSync()) return file.path;
    }
    throw FapEnvironmentException(
      'Toolchain binary not found: $binary in ${paths.toolchainDir.path}',
    );
  }

  /// Builds the app called [appid], after the plugins embedded in it, and
  /// nothing else the manifest has - or, without an [appid], everything.
  ///
  /// Returns that app or, without an [appid], the first a user can run, and the
  /// last built when there is none. When something does not build, returns that
  /// failure. Throws when the manifest has no app called [appid], or when the
  /// SDK or the toolchain is what failed.
  Future<FapBuildResult> build({
    required Directory appDir,
    String? appid,
    Directory? outputDir,
  }) async {
    if (appid != null) {
      final results = await buildOne(
        appDir: appDir,
        appid: appid,
        outputDir: outputDir,
      );
      return results.last;
    }
    final results = await buildAll(appDir: appDir, outputDir: outputDir);
    return results.where((result) => !result.success).firstOrNull ??
        results.where((result) => result.app!.isRunnable).firstOrNull ??
        results.last;
  }

  /// Builds every app of the manifest, whatever its type, where ufbt builds
  /// only external apps and plugins. As in fbt, plugins become `.fal` and the
  /// ones marked `fal_embedded` are packed into the assets of the app they
  /// belong to, so they have to be built first.
  Future<List<FapBuildResult>> buildAll({
    required Directory appDir,
    Directory? outputDir,
  }) async {
    final apps = FlipperApplication.loadManifest(appDir);
    if (apps.isEmpty) {
      throw const FapBuildException('No application found in manifest');
    }
    final out = outputDir ?? Directory('${appDir.path}/dist');
    final embedded = apps.where(_isEmbeddedPlugin).toList();
    final ordered = [...embedded, ...apps.where((a) => !_isEmbeddedPlugin(a))];
    return _buildInOrder(ordered, out, apps);
  }

  /// Builds the app called [appid], after the plugins embedded in it, and
  /// nothing else the manifest has. Stops at the first that fails, so the last
  /// result is the app, or what stopped it.
  Future<List<FapBuildResult>> buildOne({
    required Directory appDir,
    required String appid,
    Directory? outputDir,
  }) async {
    final apps = FlipperApplication.loadManifest(appDir);
    final app = apps.where((a) => a.appid == appid).firstOrNull;
    if (app == null) {
      throw FapBuildException('No app "$appid" in manifest');
    }
    final out = outputDir ?? Directory('${appDir.path}/dist');
    final embedded = apps.where(
      (plugin) => _isEmbeddedPlugin(plugin) && plugin.requires.contains(appid),
    );
    return _buildInOrder([...embedded, app], out, apps);
  }

  /// Builds [ordered], which has the embedded plugins before the apps they
  /// belong to, and stops at the first that fails.
  Future<List<FapBuildResult>> _buildInOrder(
    List<FlipperApplication> ordered,
    Directory outputDir,
    List<FlipperApplication> manifest,
  ) async {
    // An app packs all that is in its [_packedAssetsDir], so a plugin that was
    // renamed or removed since the last build would be packed too. Cleared
    // before the first build, as plugins are put there before their app is
    // built.
    for (final app in ordered) {
      final assets = _packedAssetsDir(app.appid);
      if (assets.existsSync()) assets.deleteSync(recursive: true);
    }

    final results = <FapBuildResult>[];
    for (final app in ordered) {
      try {
        results.add(await _buildApp(app, outputDir, manifest));
      } on FapEnvironmentException {
        rethrow;
      } on FapBuildException catch (e) {
        logger.error(e.reported);
        results.add(
          FapBuildResult(success: false, app: app, error: '$e', failure: e),
        );
        break;
      }
    }
    return results;
  }

  /// Where the app called [appid] is built. It outlives the build.
  Directory _workDir(String appid) =>
      Directory(UfbtPaths.join(paths.stateDir.path, 'build', appid));

  /// What the app called [appid] packs beside its own file assets, when it has
  /// embedded plugins. They are in `plugins`.
  Directory _packedAssetsDir(String appid) =>
      Directory(UfbtPaths.join(_workDir(appid).path, 'assets'));

  static bool _isEmbeddedPlugin(FlipperApplication app) =>
      app.apptype == FlipperAppType.plugin && app.falEmbedded;

  Future<FapBuildResult> _buildApp(
    FlipperApplication app,
    Directory outputDir,
    List<FlipperApplication> manifest,
  ) async {
    final headersDir = _component('sdk_headers.dir');
    final libDir = _component('lib.dir');

    _currentAppDir = app.appDir.absolute.path;
    final workDir = _workDir(app.appid)..createSync(recursive: true);

    final debugElf = File('${workDir.path}_d.elf');

    final opts = SdkOpts.load(
      headersDir,
      appEntry: app.entryPoint ?? '',
      mapFile: debugElf.path,
    );
    final symbols = SdkApiSymbols.load(File(opts.sdkSymbols));

    if (!app.supportsHardwareTarget('f${opts.hardware}')) {
      throw FapBuildException(
        '${app.appid} does not support target f${opts.hardware}',
      );
    }

    final includePaths = <String>[];
    final defines = <String>[
      'FAP_VERSION="${app.fapVersion.join('.')}"',
      ...manifestDefines(app.cdefines),
    ];

    File? iconsSource;
    if (app.fapIconAssets != null) {
      final bundleName = '${app.fapIconAssetsSymbol ?? app.appid}_icons';
      logger.build('ICONS', UfbtPaths.join(workDir.path, '$bundleName.c'));
      iconsSource = const IconAssetsCompiler()
          .compile(
            inputDir: Directory(
              UfbtPaths.join(app.appDir.path, app.fapIconAssets!),
            ),
            outputDir: workDir,
            bundleName: bundleName,
          )
          .source;
    }

    final privateLibs = <String>[];
    for (final lib in app.fapPrivateLibs) {
      privateLibs.add(
        await _buildPrivateLib(app, lib, opts, workDir, includePaths),
      );
    }
    includePaths.addAll([workDir.path, app.appDir.path]);

    final sources = SourceGlob.gather(app.appDir, [...app.sources, '!lib']);
    if (sources.isEmpty) {
      throw FapBuildException('No source files found for ${app.appid}');
    }
    if (iconsSource != null &&
        !sources.any((source) => source.path == iconsSource!.path)) {
      sources.add(iconsSource);
    }

    final objects = <String>[];
    final task = logger.progress('', total: sources.length);
    var compiled = 0;
    for (final source in sources) {
      objects.add(
        await _compile(
          source: source,
          workDir: workDir,
          opts: opts,
          includePaths: includePaths,
          defines: defines,
          extraFlags: const [],
        ),
      );
      task.update(current: ++compiled);
    }
    task.finish();

    final linker = sources.any((source) => _isCpp(source.path)) ? 'g++' : 'gcc';

    logger.build('LINK', debugElf.path);
    await _run(_tool(linker), [
      '-o',
      debugElf.path,
      ...opts.linkerArgs,
      ...objects,
      '-L${libDir.path}',
      ...opts.linkerLibs.map((lib) => '-l$lib'),
      ...app.fapLibs.map((lib) => '-l$lib'),
      ...privateLibs,
      ...app.fapLibs.map((lib) => '-l$lib'),
    ]);

    final fap = File(
      UfbtPaths.join(workDir.path, '${app.appid}.${app.artifactExtension}'),
    );

    logger.build('APPMETA', UfbtPaths.join(workDir.path, metaSection));
    final metaFile = File(UfbtPaths.join(workDir.path, metaSection));
    metaFile.writeAsBytesSync(
      ElfManifest.assemble(
        app: app,
        hardwareTarget: int.parse(opts.hardware),
        sdkVersion: symbols.versionAsInt,
        icon: app.fapIcon == null
            ? null
            : ElfManifest.iconBytes(
                const IconCodec().fileToImage(
                  File(UfbtPaths.join(app.appDir.path, app.fapIcon!)),
                ),
              ),
      ),
    );

    final objcopyArgs = <String>[
      '--remove-section',
      '.ARM.attributes',
      '--add-section',
      '$metaSection=${metaFile.path}',
      '--set-section-flags',
      '$metaSection=contents,noload,readonly,data',
    ];

    final assetsDirs = <Directory>[
      if (app.fapFileAssets != null)
        Directory(UfbtPaths.join(app.appDir.path, app.fapFileAssets!)),
      if (manifest.any(
        (plugin) =>
            _isEmbeddedPlugin(plugin) && plugin.requires.contains(app.appid),
      ))
        _packedAssetsDir(app.appid),
    ];

    if (assetsDirs.isNotEmpty) {
      final assetsFile = File(UfbtPaths.join(workDir.path, fileAssetsSection));
      logger.build('APPFILE', assetsFile.path);
      FileBundler(assetsDirs).export(assetsFile);
      objcopyArgs.addAll([
        '--add-section',
        '$fileAssetsSection=${assetsFile.path}',
        '--set-section-flags',
        '$fileAssetsSection=contents,noload,readonly,data',
      ]);
    }

    logger.build('FAP', fap.path);
    await _run(_tool('objcopy'), [
      ...objcopyArgs,
      '--strip-debug',
      '--strip-unneeded',
      '--add-gnu-debuglink=${debugElf.path}',
      debugElf.path,
      fap.path,
    ]);

    await _fastFap(fap, workDir);

    final unresolved = await _validateImports(fap, symbols, app, opts);

    final artifactName = fap.uri.pathSegments.last;
    if (_isEmbeddedPlugin(app)) {
      for (final parent in app.requires) {
        final dir = Directory(
          UfbtPaths.join(_packedAssetsDir(parent).path, 'plugins'),
        )..createSync(recursive: true);
        final embedded = UfbtPaths.join(dir.path, artifactName);
        logger.build('EMBED', embedded);
        fap.copySync(embedded);
      }
    }

    outputDir.createSync(recursive: true);
    final installed = File(UfbtPaths.join(outputDir.path, artifactName));
    fap.copySync(installed.path);

    return FapBuildResult(
      success: true,
      app: app,
      fap: installed,
      debugElf: debugElf,
      unresolvedSymbols: unresolved,
      distPath: _distPath(app, artifactName),
    );
  }

  static String? _distPath(FlipperApplication app, String artifactName) {
    if (app.apptype != FlipperAppType.plugin) {
      return 'apps/${app.fapCategory}/$artifactName';
    }
    if (app.falEmbedded) return null;
    final parent = app.requires.isEmpty ? '' : app.requires.first;
    return 'apps_data/$parent/plugins/$artifactName';
  }

  Future<String> _buildPrivateLib(
    FlipperApplication app,
    FlipperLibrary lib,
    SdkOpts opts,
    Directory workDir,
    List<String> includePaths,
  ) async {
    final libRoot = Directory(UfbtPaths.join(app.appDir.path, 'lib', lib.name));
    if (!libRoot.existsSync()) {
      throw FapBuildException('Private library not found: ${libRoot.path}');
    }

    for (final include in lib.fapIncludePaths) {
      final path = include == '.'
          ? libRoot.path
          : UfbtPaths.join(libRoot.path, include);
      if (!includePaths.contains(path)) includePaths.add(path);
    }

    final sources = SourceGlob.gather(libRoot, lib.sources);
    final compilable = sources
        .where((file) => _isCompilable(file.path))
        .toList();
    if (compilable.isEmpty) {
      throw FapBuildException(
        'No sources gathered for private library ${lib.name}',
      );
    }

    final libIncludes = <String>[
      ...includePaths,
      ...lib.cincludes.map((path) => UfbtPaths.join(app.appDir.path, path)),
    ];

    final objects = <String>[];
    for (final source in compilable) {
      objects.add(
        await _compile(
          source: source,
          workDir: workDir,
          opts: opts,
          includePaths: libIncludes,
          defines: manifestDefines(lib.cdefines),
          extraFlags: lib.cflags,
        ),
      );
    }

    final archive = File(UfbtPaths.join(workDir.path, lib.name));
    if (archive.existsSync()) archive.deleteSync();
    logger.build('AR', archive.path);
    await _run(_tool('ar'), ['rc', archive.path, ...objects]);
    logger.build('RANLIB', archive.path);
    await _run(_tool('ranlib'), [archive.path]);
    return archive.path;
  }

  String _objectPath(File source, Directory workDir) {
    var relative = source.absolute.path;
    for (final root in [workDir.absolute.path, _currentAppDir!]) {
      if (relative.startsWith(root)) {
        relative = relative.substring(root.length);
        break;
      }
    }
    relative = relative.replaceAll(RegExp(r'^[/\\]+'), '');
    final dot = relative.lastIndexOf('.');
    final withoutExtension = dot < 0 ? relative : relative.substring(0, dot);
    return UfbtPaths.join(workDir.path, '$withoutExtension.o');
  }

  String? _currentAppDir;

  Future<String> _compile({
    required File source,
    required Directory workDir,
    required SdkOpts opts,
    required List<String> includePaths,
    required List<String> defines,
    required List<String> extraFlags,
  }) async {
    final isCpp = _isCpp(source.path);
    final object = File(_objectPath(source, workDir));
    object.parent.createSync(recursive: true);

    logger.build(isCpp ? 'CPP' : 'CC', source.path);
    await _run(_tool(isCpp ? 'g++' : 'gcc'), [
      '-o',
      object.path,
      '-c',
      ...(isCpp ? opts.cppArgs : opts.ccArgs),
      ...extraFlags,
      ...defines.map((define) => '-D$define'),
      ...includePaths.map((path) => '-I$path'),
      source.path,
    ]);
    return object.path;
  }

  Future<void> _fastFap(File fap, Directory workDir) async {
    final sections = const FastFap().buildSections(fap);
    if (sections.isEmpty) return;

    logger.build('FASTFAP', fap.path);
    final tempDir = Directory(UfbtPaths.join(workDir.path, 'fastfap'))
      ..createSync(recursive: true);

    for (final section in sections) {
      final name = md5.convert(utf8.encode(section.name)).toString();
      final file = File(UfbtPaths.join(tempDir.path, '$name.bin'))
        ..writeAsBytesSync(section.data);
      await _run(_tool('objcopy'), [
        '--add-section',
        '${section.name}=${file.path}',
        fap.path,
      ]);
    }
    tempDir.deleteSync(recursive: true);
  }

  Future<List<String>> _validateImports(
    File fap,
    SdkApiSymbols symbols,
    FlipperApplication app,
    SdkOpts opts,
  ) async {
    final symbolTable = await _run(_tool('nm'), ['-P', '-u', fap.path]);

    final imported = <String>{};
    for (final line in const LineSplitter().convert(symbolTable)) {
      final name = line.split(RegExp(r'\s+')).first;
      if (name.isNotEmpty) imported.add(name);
    }

    final unresolved = imported.difference(symbols.valid).toList()..sort();
    logger.build(
      'APPCHK',
      fap.path,
      details: ['Target: ${opts.hardware}, API: ${symbols.version}'],
    );

    if (unresolved.isNotEmpty) {
      final disabled = unresolved.where(symbols.disabled.contains).toList();
      var message =
          '${fap.path}: app may not be runnable. Symbols not resolved '
          'using firmware\'s API: {${unresolved.join(', ')}}';
      if (disabled.isNotEmpty) {
        message += ' (in API, but disabled: {${disabled.join(', ')}})';
      }
      if (app.doStrictImportChecks) {
        throw FapBuildException(message);
      }
      logger.warning(message);
    }
    return unresolved;
  }

  /// Where tools run: the ufbt script directory, or null when the SDK has
  /// none and they should inherit this process's.
  String? get _scriptRoot {
    final dir = Directory(UfbtPaths.join(paths.sdkScriptsDir.path, 'ufbt'));
    return dir.existsSync() ? dir.path : null;
  }

  /// Runs [executable] from the script directory - see [runTool].
  Future<String> _run(String executable, List<String> arguments) => runTool(
    executable,
    arguments,
    logger: logger,
    workingDirectory: _scriptRoot,
  );

  static bool _isCpp(String path) =>
      path.endsWith('.cpp') || path.endsWith('.cc') || path.endsWith('.cxx');

  static bool _isCompilable(String path) =>
      path.endsWith('.c') ||
      _isCpp(path) ||
      path.endsWith('.s') ||
      path.endsWith('.S');
}
