import 'dart:convert';
import 'dart:io';

import 'package:dartufbt/dartufbt.dart';
import 'package:test/test.dart';

/// An SDK with nothing in it but what the builder reads, and a toolchain that
/// does what it is told.
///
/// The tools are one program compiled from Dart, because the builder looks for
/// `arm-none-eabi-gcc.exe` on Windows and a script would not be one. It reads
/// what to do from a `mode` file beside it: the builder passes it this
/// process's environment, and a test has no way to add a variable to that.
class FakeToolchain {
  FakeToolchain._(this._tool);

  final String _tool;

  /// Compiles the tools. Call it in `setUpAll`: it deletes them after the last
  /// test.
  static Future<FakeToolchain> compile() async {
    final dir = Directory.systemTemp.createTempSync('fake_toolchain');
    addTearDown(() => dir.deleteSync(recursive: true));
    final source = File(UfbtPaths.join(dir.path, 'fake_tool.dart'))
      ..writeAsStringSync(_source);
    final tool = UfbtPaths.join(dir.path, 'tool$_exe');
    final compiled = await Process.run(Platform.resolvedExecutable, [
      'compile',
      'exe',
      source.path,
      '-o',
      tool,
    ]);
    expect(compiled.exitCode, 0, reason: '${compiled.stderr}');
    return FakeToolchain._(tool);
  }

  /// Deploys the SDK and the tools into [home]. In [mode] `talk` they fail with
  /// a compile error, in `silent` without a word, and in `work` they succeed.
  /// What they build then is an empty ELF with the bytes of each added section
  /// after it: a test can search it for text, but cannot look up an added
  /// section by name.
  void deploy(Directory home, String mode) {
    final paths = UfbtPaths(home: home.path);
    final sdk = paths.currentSdkDir.path;
    final headers = Directory(UfbtPaths.join(sdk, 'sdk_headers'))
      ..createSync(recursive: true);
    File(UfbtPaths.join(sdk, 'components.json')).writeAsStringSync(
      jsonEncode({
        'components': {'sdk_headers.dir': 'sdk_headers', 'lib.dir': 'lib'},
      }),
    );
    File(UfbtPaths.join(headers.path, 'sdk.opts')).writeAsStringSync(
      jsonEncode({
        'app_ep_subst': '@APP_EP@',
        'sdk_path_subst': '@SDK@',
        'map_file_subst': '@MAP@',
        'hardware': '7',
        'sdk_symbols': '@SDK@/api_symbols.csv',
      }),
    );
    File(UfbtPaths.join(headers.path, 'api_symbols.csv'))
        .writeAsStringSync('entry,status,name,type,params\nVersion,+,1.0,,\n');

    final bin = Directory(
      UfbtPaths.join(paths.toolchainRoots.first.path, 'bin'),
    )..createSync(recursive: true);
    for (final name in ['gcc', 'objcopy', 'nm']) {
      File(_tool)
          .copySync(UfbtPaths.join(bin.path, 'arm-none-eabi-$name$_exe'));
    }
    File(UfbtPaths.join(bin.path, 'mode')).writeAsStringSync(mode);
  }

  static final String _exe = Platform.isWindows ? '.exe' : '';

  static const String _source = r'''
import 'dart:io';
import 'dart:typed_data';

void main(List<String> args) {
  final self = File(Platform.resolvedExecutable);
  final mode = File(
    '${self.parent.path}${Platform.pathSeparator}mode',
  ).readAsStringSync();
  if (mode != 'work') {
    if (mode == 'talk') {
      stderr.writeln("hello.c:1:1: error: unknown type name 'NfcListener'");
    }
    exitCode = 1;
    return;
  }
  final name = self.uri.pathSegments.last;
  if (name.contains('gcc')) {
    File(args[args.indexOf('-o') + 1]).writeAsBytesSync(emptyElf());
  } else if (name.contains('objcopy')) {
    final [..., from, to] = args;
    final out = BytesBuilder()..add(File(from).readAsBytesSync());
    for (var i = 0; i < args.length; i++) {
      if (args[i] != '--add-section') continue;
      final added = args[i + 1];
      out.add(
        File(added.substring(added.indexOf('=') + 1)).readAsBytesSync(),
      );
    }
    File(to).writeAsBytesSync(out.takeBytes());
  }
}

/// An ELF32 file with a symbol table, which is empty, and nothing to relocate.
Uint8List emptyElf() {
  const header = 52, section = 40;
  final data = ByteData(header + 2 * section)
    ..setUint32(0, 0x7F454C46)
    ..setUint8(4, 1)
    ..setUint8(5, 1)
    ..setUint32(0x20, header, Endian.little)
    ..setUint16(0x2E, section, Endian.little)
    ..setUint16(0x30, 2, Endian.little)
    ..setUint32(header + section + 4, 2, Endian.little);
  return data.buffer.asUint8List();
}
''';
}
