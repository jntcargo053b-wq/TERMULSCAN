import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:termulscan/services/location_service.dart';

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('com.termulscan.app/location');
  final location = LocationService();

  test('camera status, shutter fix, and cleanup use one active session',
      () async {
    final messenger = binding.defaultBinaryMessenger;
    final calls = <String>[];
    int? session;
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      if (call.method == 'startCameraLocation') {
        session = call.arguments['sessionId'] as int;
        return true;
      }
      expect(call.arguments['sessionId'], session);
      switch (call.method) {
        case 'getCameraLocationStatus':
          return {'lat': -6.21, 'lng': 106.81, 'accuracy': 22};
        case 'captureCameraLocation':
          return {'lat': -6.22, 'lng': 106.82, 'accuracy': 8, 'ageMillis': 500};
        case 'stopCameraLocation':
          return null;
        default:
          fail('Unexpected location request: ${call.method}');
      }
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

    final active = (await location.startCameraLocation())!;
    expect((await location.getCameraLocationStatus(active)).lat, -6.21);
    final shutter = await location.captureCameraLocation(active);
    expect((shutter.lat, shutter.lng, shutter.accuracy, shutter.ageMillis),
        (-6.22, 106.82, 8.0, 500));
    await location.stopCameraLocation(active);
    expect(calls, [
      'startCameraLocation',
      'getCameraLocationStatus',
      'captureCameraLocation',
      'stopCameraLocation',
    ]);
  });

  test('shutter keeps the last eligible location when native returns it',
      () async {
    final messenger = binding.defaultBinaryMessenger;
    var fallback = false;
    messenger.setMockMethodCallHandler(channel, (_) async {
      if (fallback) {
        return {
          'lat': -6.22,
          'lng': 106.82,
          'accuracy': 25,
          'ageMillis': 12000,
          'isFallback': true,
        };
      }
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

    expect(await location.captureCameraLocation(1),
        LocationService.unavailableFix);
    fallback = true;
    final fix = await location.captureCameraLocation(1);
    expect((fix.lat, fix.lng, fix.accuracy, fix.ageMillis, fix.isFallback),
        (-6.22, 106.82, 25.0, 12000, true));
  });

  test('reverse geocode only uses a number from a nearby address match',
      () async {
    const latitude = -6.200000;
    const longitude = 106.800000;
    const address = {
      'road': 'Jalan Contoh',
      'house_number': 'A1 - B33',
      'suburb': 'Kelurahan Contoh',
      'city': 'Kota Contoh',
      'state': 'Provinsi Contoh',
      'postcode': '12345',
      'country_code': 'id',
    };
    const withoutNumber =
        'Jalan Contoh, Kelurahan Contoh, Kota Contoh, Provinsi Contoh, 12345';

    final cases = [
      (
        type: 'amenity',
        category: 'amenity',
        requestedLng: longitude,
        matchLng: 106.7995372,
        expected: withoutNumber,
      ),
      (
        type: 'shop',
        category: 'shop',
        requestedLng: longitude + 0.001,
        matchLng: longitude + 0.001,
        expected: withoutNumber,
      ),
      (
        type: 'house',
        category: 'place',
        requestedLng: longitude + 0.002,
        matchLng: longitude + 0.0025,
        expected: withoutNumber,
      ),
      (
        type: 'house',
        category: 'place',
        requestedLng: longitude + 0.003,
        matchLng: longitude + 0.00302,
        expected:
            'Jalan Contoh No. A1 - B33, Kelurahan Contoh, Kota Contoh, Provinsi Contoh, 12345',
      ),
    ];

    for (final testCase in cases) {
      final result = await http.runWithClient(
        () => location.reverseGeocode(latitude, testCase.requestedLng,
            accuracy: 8),
        () => MockClient((request) async {
          expect(request.url.queryParameters['format'], 'jsonv2');
          return http.Response(
            jsonEncode({
              'addresstype': testCase.type,
              'category': testCase.category,
              'lat': '$latitude',
              'lon': '${testCase.matchLng}',
              'address': address,
            }),
            200,
            headers: {'content-type': 'application/json'},
          );
        }),
      );
      expect(result, testCase.expected, reason: testCase.type);
    }

    // Use the same point with weaker accuracy after the full address is cached.
    final precise = cases.last;
    final approximate = await http.runWithClient(
      () =>
          location.reverseGeocode(latitude, precise.requestedLng, accuracy: 30),
      () => MockClient((_) async => http.Response(
            jsonEncode({
              'addresstype': precise.type,
              'category': precise.category,
              'lat': '$latitude',
              'lon': '${precise.matchLng}',
              'address': address,
            }),
            200,
            headers: {'content-type': 'application/json'},
          )),
    );
    expect(approximate, withoutNumber);
  });

  test('invalid coordinates cannot enter the address lookup', () async {
    expect(await location.reverseGeocode(double.nan, 106.8), isNull);
    expect(await location.reverseGeocode(-6.2, 181), isNull);
  });

  test(
      'reverse geocode omits display name with an ambiguous Indonesian district',
      () async {
    final address = await http.runWithClient(
      () => location.reverseGeocode(-6.25, 106.82),
      () => MockClient((_) async => http.Response(
            jsonEncode({
              'display_name': 'Kecamatan Meragukan, Indonesia',
              'address': {
                'city_district': 'Kecamatan Meragukan',
                'country': 'Indonesia',
                'country_code': 'id',
              },
            }),
            200,
            headers: {'content-type': 'application/json'},
          )),
    );

    expect(address, isNull);
  });
}
