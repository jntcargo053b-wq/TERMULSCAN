import 'package:camera_platform_interface/camera_platform_interface.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:termulscan/screens/photo_camera_screen.dart';

class _TestCamera extends CameraPlatform {
  @override
  Future<List<CameraDescription>> availableCameras() async => const [
        CameraDescription(
          name: 'back',
          lensDirection: CameraLensDirection.back,
          sensorOrientation: 90,
        ),
      ];

  @override
  Future<int> createCameraWithSettings(
    CameraDescription camera,
    MediaSettings? settings,
  ) async =>
      42;

  @override
  Stream<CameraInitializedEvent> onCameraInitialized(int id) => Stream.value(
        CameraInitializedEvent(
          id,
          640,
          480,
          ExposureMode.auto,
          false,
          FocusMode.auto,
          false,
        ),
      );

  @override
  Stream<CameraErrorEvent> onCameraError(int id) => Stream.multi((_) {});

  @override
  Stream<DeviceOrientationChangedEvent> onDeviceOrientationChanged() =>
      const Stream.empty();

  @override
  Future<void> initializeCamera(
    int id, {
    ImageFormatGroup imageFormatGroup = ImageFormatGroup.unknown,
  }) async {}

  @override
  Widget buildPreview(int id) => const ColoredBox(color: Colors.black);

  @override
  Future<XFile> takePicture(int id) async => XFile('/test/captured-photo.jpg');

  @override
  Future<void> dispose(int id) async {}
}

void main() {
  testWidgets('camera immediately shows and retains the latest usable location',
      (tester) async {
    final originalCamera = CameraPlatform.instance;
    CameraPlatform.instance = _TestCamera();
    addTearDown(() => CameraPlatform.instance = originalCamera);

    final messenger = tester.binding.defaultBinaryMessenger;
    const channel = MethodChannel('com.termulscan.app/location');
    const lastLocation = {
      'lat': -6.22,
      'lng': 106.82,
      'accuracy': 25,
      'provider': 'fused',
      'isFallback': true,
      'ageMillis': 4000,
    };
    var statusRequests = 0;
    messenger.setMockMethodCallHandler(channel, (call) async {
      switch (call.method) {
        case 'startCameraLocation':
          return true;
        case 'getCameraLocationStatus':
          statusRequests++;
          return lastLocation;
        case 'captureCameraLocation':
          return lastLocation;
        default:
          return null;
      }
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

    CameraShot? shot;
    await tester.pumpWidget(MaterialApp(
      home: Builder(builder: (context) {
        return TextButton(
          onPressed: () async {
            shot = await Navigator.of(context).push<CameraShot>(
              MaterialPageRoute(
                builder: (_) => const PhotoCameraScreen(locationGranted: true),
              ),
            );
          },
          child: const Text('Buka kamera'),
        );
      }),
    ));
    await tester.tap(find.text('Buka kamera'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    // The camera must request status before its first 350 ms refresh.
    expect(statusRequests, 1);
    expect(
      find.text('Lokasi terakhir · ±25 m\n-6.220000, 106.820000'),
      findsOneWidget,
    );

    await tester.tap(find.byTooltip('Ambil foto'));
    await tester.pumpAndSettle();
    expect((shot?.location.lat, shot?.location.lng), (-6.22, 106.82));
    expect(shot?.location.isFallback, isTrue);
  });
}
