import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:image/image.dart' as image;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:termulscan/models/scan_entry.dart';
import 'package:termulscan/services/photo_task_recovery_service.dart';
import 'package:termulscan/services/storage_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final storage = StorageService();
  final recovery = PhotoTaskRecoveryService.instance;

  setUp(() => SharedPreferences.setMockInitialValues({}));

  Future<ScanEntry> addPhoto({
    required String id,
    bool gallery = false,
    bool withCoordinates = false,
    bool validRaw = true,
  }) async {
    final directory =
        await Directory.systemTemp.createTemp('termulscan-recovery-');
    addTearDown(() => directory.delete(recursive: true));
    final publicPath = '${directory.path}/photo.jpg';
    final original = image.encodeJpg(image.Image(width: 800, height: 600));
    await File(publicPath).writeAsBytes(original);
    await File(storage.rawPathFor(publicPath)).writeAsBytes(
      validRaw ? original : <int>[0],
    );
    final entry = ScanEntry(
      id: id,
      type: ScanType.photo,
      value: publicPath,
      imagePath: publicPath,
      timestamp: DateTime(2026, 1, 1),
      latitude: withCoordinates ? -6.25 : null,
      longitude: withCoordinates ? 106.81 : null,
      locationAccuracyMeters: withCoordinates ? 8 : null,
    );
    await storage.addPhotoEntryWithTask(entry, allowFreshLocation: !gallery);
    return entry;
  }

  test('gallery and camera photos without GPS finish without retry tasks',
      () async {
    for (final gallery in [true, false]) {
      final entry =
          await addPhoto(id: 'no-coordinates-$gallery', gallery: gallery);
      final path = entry.displayImagePath!;
      final before = await File(path).readAsBytes();

      final foreground = recovery.processEntry(entry.id);
      final retry = recovery.processEntry(entry.id);
      expect(retry, same(foreground));
      await foreground;

      expect(await File(path).readAsBytes(), isNot(equals(before)));
      expect(storage.getPhotoTask(entry.id), isNull);
      expect(await File(storage.rawPathFor(path)).exists(), isFalse);
      expect((await storage.getEntry(entry.id))?.latitude, isNull);
    }
  });

  test('a failed render keeps the raw photo and leaves history address unset',
      () async {
    final entry = await addPhoto(
      id: 'broken-raw',
      withCoordinates: true,
      validRaw: false,
    );
    final path = entry.displayImagePath!;
    final before = await File(path).readAsBytes();

    await http.runWithClient(
      () => expectLater(recovery.processEntry(entry.id), throwsStateError),
      () => MockClient((_) async => http.Response(
            '{"address":{"road":"Jalan Contoh","country_code":"id"}}',
            200,
            headers: {'content-type': 'application/json'},
          )),
    );

    expect(await File(path).readAsBytes(), before);
    expect((await storage.getEntry(entry.id))?.locationName, isNull);
    expect(storage.getPhotoTask(entry.id)?['watermarkCompleted'], isFalse);
    expect(await File(storage.rawPathFor(path)).exists(), isTrue);
  });
}
