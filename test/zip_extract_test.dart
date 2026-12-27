import 'dart:io';

import 'package:archive/archive_io.dart';
import 'package:dartufbt/core/zip_extract.dart';
import 'package:dartufbt/log/logger.dart';
import 'package:test/test.dart';

void main() {
  late Directory base;
  late Directory target;

  setUp(() {
    base = Directory.systemTemp.createTempSync('dartufbt_zip');
    // Two levels down, so an entry that got out still lands in [base].
    target = Directory('${base.path}/state/sdk');
  });
  tearDown(() => base.deleteSync(recursive: true));

  /// Every file below [base] after a zip with [names] was unpacked, by path
  /// from there.
  Future<List<String>> unpack(List<String> names) async {
    final archive = Archive();
    for (final name in names) {
      archive.addFile(
        ArchiveFile.string(name.replaceAll(r'\', '|'), 'content'),
      );
    }
    // ZipEncoder writes a backslash as `/`, so it is put in afterwards.
    final bytes = [
      for (final byte in ZipEncoder().encodeBytes(archive))
        byte == 0x7c ? 0x5c : byte, // | to \
    ];
    expect([
      for (final entry in ZipDecoder().decodeBytes(bytes)) entry.name,
    ], names);
    final zip = File('${base.path}/a.zip')..writeAsBytesSync(bytes);
    try {
      await extractZip(zip, target, UfbtLogger());
    } finally {
      zip.deleteSync();
    }
    return [
      for (final entity in base.listSync(recursive: true))
        if (entity is File)
          entity.path
              .substring(base.path.length + 1)
              .replaceAll(Platform.pathSeparator, '/'),
    ]..sort();
  }

  test('puts every file under the target', () async {
    expect(
      await unpack([
        'a.txt',
        'lib/b.txt',
        r'lib\c.txt',
        '/d.txt',
        './e.txt',
        'lib/./f.txt',
      ]),
      [
        'state/sdk/a.txt',
        'state/sdk/d.txt',
        'state/sdk/e.txt',
        'state/sdk/lib/b.txt',
        'state/sdk/lib/c.txt',
        'state/sdk/lib/f.txt',
      ],
    );
  });

  test('skips an entry that would leave the target, and goes on', () async {
    expect(
      await unpack([
        '../evil',
        '../../evil',
        'lib/../../evil',
        r'..\evil',
        r'lib\..\..\evil',
        '..',
        'a.txt',
      ]),
      ['state/sdk/a.txt'],
    );
  });

  // Windows cannot write a file to these paths. Elsewhere `.. ` is a plain
  // name, and the file is unpacked.
  for (final name in ['.. /evil', '.. /.. /evil', 'lib/.. /.. /evil', '.. ']) {
    test('lets "$name" write nothing outside the target', () async {
      try {
        expect(await unpack([name]), ['state/sdk/$name']);
      } on FileSystemException {
        if (!Platform.isWindows) rethrow;
      }

      expect(base.listSync(), hasLength(1));
      expect(target.parent.listSync(), hasLength(1));
    });
  }
}
