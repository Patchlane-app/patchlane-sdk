import 'dart:io';

import 'package:patchlane_client/src/told.dart';
import 'package:test/test.dart';

void main() {
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('told'));
  tearDown(() => dir.deleteSync(recursive: true));

  test('knows what was told last, also in the next process', () {
    final file = File('${dir.path}/told');
    expect(Told(file).has('r1 1 '), isFalse);
    Told(file).keep('r1 1 ');
    expect(Told(file).has('r1 1 '), isTrue);
    expect(Told(file).has('r1 2 '), isFalse);
    Told(file).keep('r1 2 ');
    expect(Told(file).has('r1 1 '), isFalse);
    Told(file).forget();
    expect(Told(file).has('r1 2 '), isFalse);
    Told(file).forget();
  });

  test('a folder that is gone is told again, and breaks nothing', () {
    final told = Told(File('${dir.path}/none/told'))..keep('r1 1 ');
    expect(told.has('r1 1 '), isFalse);
  });
}
