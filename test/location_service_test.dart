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

  test('each photo requests a fresh fix, even if the coordinates repeat',
      () async {
    final messenger = binding.defaultBinaryMessenger;
    var requests = 0;
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'getLocation');
      expect(call.arguments['forceFresh'], isTrue);
      requests++;
      return {'lat': -6.21, 'lng': 106.81, 'isFallback': requests == 3};
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

    final first = await location.getCaptureCoordinates();
    final second = await location.getCaptureCoordinates();
    final third = await location.getCaptureCoordinates();

    expect((first.lat, first.lng), (-6.21, 106.81));
    expect((second.lat, second.lng), (-6.21, 106.81));
    expect(third, LocationService.unavailableFix);
    expect(requests, 3);
  });

  test('a failed fresh request leaves the photo without coordinates', () async {
    final messenger = binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (_) async => null);
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

    expect(
        await location.getCaptureCoordinates(), LocationService.unavailableFix);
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
