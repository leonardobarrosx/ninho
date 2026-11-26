import 'package:flutter_test/flutter_test.dart';
import 'package:ninho/data.dart';
import 'package:ninho/domain.dart';

void main() {
  test('only JPEG, PNG and WebP photos go to the top of the list', () {
    expect(imageKind([0xff, 0xd8, 0xff, 0xe0]), 'jpg');
    expect(
      imageKind([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 0]),
      'png',
    );
    expect(imageKind('RIFF\x00\x00\x00\x00WEBPVP8 '.codeUnits), 'webp');
    expect(imageKind('GIF89a'.codeUnits), isNull);
    expect(imageKind([0xff]), isNull);
  });

  test('file names are version 4 UUIDs, as the database expects', () {
    final id = randomId();
    expect(
      id,
      matches(
        RegExp(
          r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
        ),
      ),
    );
    expect(randomId(), isNot(id));
  });
}
