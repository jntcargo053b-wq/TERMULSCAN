import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;

typedef LocationFix = ({
  double? lat,
  double? lng,
  double? accuracy,
  int? ageMillis,
  String? provider,
  bool isFallback,
});

class LocationService {
  static final _instance = LocationService._();
  factory LocationService() => _instance;
  LocationService._();

  static const _channel = MethodChannel('com.termulscan.app/location');
  static const LocationFix unavailableFix = (
    lat: null,
    lng: null,
    accuracy: null,
    ageMillis: null,
    provider: null,
    isFallback: false,
  );

  static ({double? lat, double? lng, String? address})? _cachedLocation;
  static DateTime? _cacheTime;
  // Cache koordinat sementara: 8 detik, bukan 30 detik
  // terlalu lama untuk skenario user berpindah lokasi cepat antar scan,
  // bisa nempelin koordinat/alamat basi ke entry yang sebenarnya beda titik.
  static const _cacheDuration = Duration(seconds: 8);
  static const _addressCacheCapacity = 100;
  static const _maxHouseNumberDistanceMeters = 15.0;
  final _addressCache = <(double, double, bool), String>{};
  final _addressCacheOrder = <(double, double, bool)>[];
  final _inFlightGeocodes = <(double, double, bool), Future<String?>>{};
  int _nextCameraSession = 0;

  static bool hasValidCoordinates(double? latitude, double? longitude) =>
      latitude != null &&
      longitude != null &&
      latitude.isFinite &&
      longitude.isFinite &&
      latitude.abs() <= 90 &&
      longitude.abs() <= 180;

  Future<LocationFix> getCoordinatesOnly() => _readFix('getLocation');

  Future<int?> startCameraLocation() async {
    final session = ++_nextCameraSession;
    try {
      final started = await _channel.invokeMethod<bool>(
        'startCameraLocation',
        {'sessionId': session},
      );
      return started == true ? session : null;
    } catch (_) {
      return null;
    }
  }

  Future<void> stopCameraLocation(int session) async {
    try {
      await _channel.invokeMethod<void>(
        'stopCameraLocation',
        {'sessionId': session},
      );
    } catch (_) {
      // Activity shutdown also stops the native listener.
    }
  }

  Future<LocationFix> getCameraLocationStatus(int session) =>
      _readFix('getCameraLocationStatus', session: session)
          .timeout(const Duration(seconds: 1), onTimeout: () => unavailableFix);

  Future<LocationFix> captureCameraLocation(int session) =>
      _readFix('captureCameraLocation', session: session).timeout(
        const Duration(milliseconds: 1700),
        onTimeout: () => unavailableFix,
      );

  Future<LocationFix> _readFix(String method, {int? session}) async {
    try {
      final result = await _channel.invokeMethod<Map>(
        method,
        session == null ? null : {'sessionId': session},
      );
      if (result == null) return unavailableFix;
      final lat = (result['lat'] as num?)?.toDouble();
      final lng = (result['lng'] as num?)?.toDouble();
      if (!hasValidCoordinates(lat, lng)) return unavailableFix;
      final accuracy = (result['accuracy'] as num?)?.toDouble();
      return (
        lat: lat,
        lng: lng,
        accuracy: accuracy != null && accuracy.isFinite && accuracy > 0
            ? accuracy
            : null,
        ageMillis: (result['ageMillis'] as num?)?.toInt(),
        provider: result['provider']?.toString(),
        isFallback: result['isFallback'] == true,
      );
    } catch (_) {
      return unavailableFix;
    }
  }

  Future<({double? lat, double? lng, String? address})> getLocation({
    bool withAddress = true,
    bool forceRefresh = false,
  }) async {
    if (!forceRefresh &&
        _cachedLocation != null &&
        _cacheTime != null &&
        DateTime.now().difference(_cacheTime!) < _cacheDuration) {
      final cached = _cachedLocation!;
      if (!withAddress || cached.address != null) {
        return cached;
      }
    }

    final coords = await getCoordinatesOnly();
    if (coords.lat == null || coords.lng == null) {
      return (lat: null, lng: null, address: null);
    }

    String? address;
    if (withAddress) {
      address = await _reverseGeocode(coords.lat!, coords.lng!, accuracy: coords.accuracy);
    }

    final result = (lat: coords.lat, lng: coords.lng, address: address);
    _cachedLocation = result;
    _cacheTime = DateTime.now();
    return result;
  }

  Future<String?> reverseGeocode(double lat, double lng, {double? accuracy}) async {
    return await _reverseGeocode(lat, lng, accuracy: accuracy);
  }

  Future<void> updateAddressForEntry({
    required String entryId,
    required double lat,
    required double lng,
    required Future<void> Function(String entryId, String address) onAddressReceived,
    double? accuracy,
  }) async {
    try {
      final address = await _reverseGeocode(lat, lng, accuracy: accuracy);
      if (address != null) {
        await onAddressReceived(entryId, address);
        if (_cachedLocation != null &&
            _cachedLocation!.lat == lat &&
            _cachedLocation!.lng == lng) {
          _cachedLocation = (lat: lat, lng: lng, address: address);
          _cacheTime = DateTime.now();
        }
      }
    } catch (e) {
      // ignore
    }
  }

  // Sebelumnya tiap _reverseGeocode() dipanggil fire-and-forget tanpa
  // batasan sama sekali (unawaited_futures) — kalau beberapa scan terjadi
  // berdekatan dan request lama belum selesai, request baru langsung
  // ditembak paralel, gampang menumpuk dan melanggar batas ~1 req/detik
  // punya Nominatim. Sekarang semua request dirantai lewat satu antrian
  // dengan jeda minimal, jadi "menumpuk" berubah jadi antre rapi.
  Future<void> _geocodeChain = Future.value();
  DateTime? _lastGeocodeStart;
  static const _minGeocodeGap = Duration(milliseconds: 1100);

  Future<String?> _reverseGeocode(double lat, double lng, {double? accuracy}) {
    if (!hasValidCoordinates(lat, lng)) return Future.value(null);
    final allowHouseNumber = accuracy != null &&
        accuracy.isFinite &&
        accuracy > 0 &&
        accuracy <= _maxHouseNumberDistanceMeters;
    final key = (lat, lng, allowHouseNumber);
    final cached = _getCachedAddress(key);
    if (cached != null) return Future.value(cached);

    final inFlight = _inFlightGeocodes[key];
    if (inFlight != null) return inFlight;

    final completer = Completer<String?>();
    final request = completer.future;
    _inFlightGeocodes[key] = request;
    request.whenComplete(() {
      if (identical(_inFlightGeocodes[key], request)) {
        _inFlightGeocodes.remove(key);
      }
    });
    _geocodeChain = _geocodeChain.then((_) async {
      final now = DateTime.now();
      if (_lastGeocodeStart != null) {
        final elapsed = now.difference(_lastGeocodeStart!);
        if (elapsed < _minGeocodeGap) {
          await Future.delayed(_minGeocodeGap - elapsed);
        }
      }
      _lastGeocodeStart = DateTime.now();
      final result =
          await _doReverseGeocode(lat, lng, allowHouseNumber: allowHouseNumber);
      if (result != null && result.isNotEmpty) _putCachedAddress(key, result);
      if (!completer.isCompleted) completer.complete(result);
    }).catchError((_) {
      if (!completer.isCompleted) completer.complete(null);
    });
    return request;
  }

  String? _getCachedAddress((double, double, bool) key) {
    final value = _addressCache[key];
    if (value == null) return null;
    _addressCacheOrder.remove(key);
    _addressCacheOrder.add(key);
    return value;
  }

  void _putCachedAddress((double, double, bool) key, String address) {
    if (_addressCache.containsKey(key)) {
      _addressCacheOrder.remove(key);
    } else if (_addressCache.length >= _addressCacheCapacity) {
      _addressCache.remove(_addressCacheOrder.removeAt(0));
    }
    _addressCache[key] = address;
    _addressCacheOrder.add(key);
  }

  bool _isNearbyAddress(
    Map<String, dynamic> match,
    double latitude,
    double longitude,
  ) {
    if (match['addresstype'] != 'house' && match['category'] != 'building') {
      return false;
    }
    final matchLat = double.tryParse(match['lat'].toString());
    final matchLng = double.tryParse(match['lon'].toString());
    if (matchLat == null || matchLng == null ||
        !matchLat.isFinite || !matchLng.isFinite) {
      return false;
    }

    // Pendekatan jarak lokal cukup untuk ambang beberapa meter.
    const metresPerDegree = 111320.0;
    final north = (matchLat - latitude) * metresPerDegree;
    final east = (matchLng - longitude) * metresPerDegree *
        math.cos(latitude * math.pi / 180);
    return math.sqrt(north * north + east * east) <= _maxHouseNumberDistanceMeters;
  }

  Future<String?> _doReverseGeocode(
    double lat,
    double lng, {
    required bool allowHouseNumber,
  }) async {
    try {
      // Akurasi adalah metadata kualitas fix, bukan alasan untuk menggeser
      // tingkat detail reverse geocode dari titik koordinat yang sama.
      // Nominatim tetap boleh mengembalikan alamat administratif jika jalan
      // tidak tersedia pada koordinat tersebut.
      const zoom = 18;
      final uri = Uri.parse(
        'https://nominatim.openstreetmap.org/reverse'
        '?lat=$lat&lon=$lng&format=jsonv2&addressdetails=1&zoom=$zoom',
      );
      final response = await http.get(uri, headers: {
        'User-Agent': 'TERMULScan/1.0 (https://github.com/jntcargo053b-wq/TERMULSCAN)',
        'Accept-Language': 'id',
      }).timeout(const Duration(seconds: 5));
      if (response.statusCode != 200) return null;
      final data = json.decode(response.body) as Map<String, dynamic>;
      final addr = data['address'];
      if (addr == null) return null;
      // Pertahankan komponen jalan, dusun/lingkungan, desa/kelurahan,
      // kecamatan, kabupaten/kota dan provinsi jika tersedia di OSM.
      // Jangan mengarang nomor rumah atau menggeser koordinat asli.
      final parts = <String>[];
      final seen = <String>{};
      void addPart(dynamic value) {
        if (value is! String) return;
        final cleaned = value.trim();
        if (cleaned.isEmpty) return;
        if (seen.add(cleaned.toLowerCase())) parts.add(cleaned);
      }
      final road = addr['road'] ?? addr['pedestrian'] ?? addr['path'] ??
          addr['residential'];
      final houseNumber = addr['house_number'];
      // Nominatim dapat memilih POI terdekat dan mengembalikan nomor milik
      // POI tersebut. Nomor hanya dipakai jika hasilnya alamat/bangunan dekat.
      if (allowHouseNumber && road is String && houseNumber is String &&
          houseNumber.trim().isNotEmpty && _isNearbyAddress(data, lat, lng)) {
        addPart('$road No. ${houseNumber.trim()}');
      } else {
        addPart(road);
      }
      addPart(addr['hamlet'] ?? addr['neighbourhood'] ?? addr['quarter']);
      // village/suburb mewakili desa atau kelurahan pada banyak data OSM.
      // city_district dapat berarti kecamatan, tetapi juga bisa merupakan
      // pembagian kota yang berbeda. Jangan otomatis menambahkannya setelah
      // kelurahan: ini pernah menghasilkan kecamatan salah di watermark.
      addPart(addr['village'] ?? addr['suburb']);
      // Gunakan subdistrict bila eksplisit tersedia. Field district atau
      // municipality tidak selalu setara kecamatan di setiap daerah.
      addPart(addr['subdistrict']);
      addPart(addr['city'] ?? addr['town'] ?? addr['regency'] ?? addr['county']);
      addPart(addr['state']);
      addPart(addr['postcode']);
      if (parts.isNotEmpty) return parts.join(', ');

      // display_name bisa berisi kecamatan yang sudah disaring di atas.
      // Pakai cadangan ini hanya jika alamat diketahui berada di luar Indonesia.
      final countryCode = (addr['country_code'] as String?)?.trim().toLowerCase();
      if (countryCode == null || countryCode.isEmpty || countryCode == 'id') {
        return null;
      }
      return data['display_name'] as String?;
    } catch (e) {
      return null;
    }
  }
}
