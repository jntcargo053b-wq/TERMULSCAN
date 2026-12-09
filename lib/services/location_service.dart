import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;

class LocationService {
  static final _instance = LocationService._();
  factory LocationService() => _instance;
  LocationService._();

  static const _channel = MethodChannel('com.termulscan.app/location');

  static ({double? lat, double? lng, String? address})? _cachedLocation;
  static DateTime? _cacheTime;
  // Cache koordinat sementara: 8 detik, bukan 30 detik
  // terlalu lama untuk skenario user berpindah lokasi cepat antar scan,
  // bisa nempelin koordinat/alamat basi ke entry yang sebenarnya beda titik.
  static const _cacheDuration = Duration(seconds: 8);
  static const _addressCacheCapacity = 100;
  static const _addressGridMeters = 1.0;
  final Map<String, String> _addressCache = {};
  final List<String> _addressCacheOrder = [];
  final Map<String, Future<String?>> _inFlightGeocodes = {};

  Future<({double? lat, double? lng, double? accuracy, int? ageMillis, String? provider, bool isFallback})> getCoordinatesOnly({bool forceFresh = false}) async {
    try {
      final result = await _channel.invokeMethod<Map>('getLocation', {'forceFresh': forceFresh});
      if (result == null) return (lat: null, lng: null, accuracy: null, ageMillis: null, provider: null, isFallback: false);
      final lat = (result['lat'] as num?)?.toDouble();
      final lng = (result['lng'] as num?)?.toDouble();
      final accuracy = (result['accuracy'] as num?)?.toDouble();
      final ageMillis = (result['ageMillis'] as num?)?.toInt();
      final provider = result['provider']?.toString();
      final isFallback = result['isFallback'] == true;
      return (lat: lat, lng: lng, accuracy: accuracy, ageMillis: ageMillis, provider: provider, isFallback: isFallback);
    } catch (e) {
      return (lat: null, lng: null, accuracy: null, ageMillis: null, provider: null, isFallback: false);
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
    final key = _addressKey(lat, lng);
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
      final result = await _doReverseGeocode(lat, lng, accuracy: accuracy);
      if (result != null && result.isNotEmpty) _putCachedAddress(key, result);
      if (!completer.isCompleted) completer.complete(result);
    }).catchError((_) {
      if (!completer.isCompleted) completer.complete(null);
    });
    return request;
  }

  /// A 1 m grid in metres. Longitude cells scale with latitude so the
  /// cache remains approximately square outside the equator.
  String _addressKey(double lat, double lng) {
    const metresPerDegreeLatitude = 111320.0;
    final metresPerDegreeLongitude =
        (metresPerDegreeLatitude * math.cos(lat * math.pi / 180)).abs();
    final latCell = (lat * metresPerDegreeLatitude / _addressGridMeters).round();
    final lngCell =
        (lng * math.max(1.0, metresPerDegreeLongitude) / _addressGridMeters)
            .round();
    return '$latCell,$lngCell';
  }

  String? _getCachedAddress(String key) {
    final value = _addressCache[key];
    if (value == null) return null;
    _addressCacheOrder.remove(key);
    _addressCacheOrder.add(key);
    return value;
  }

  void _putCachedAddress(String key, String address) {
    if (_addressCache.containsKey(key)) {
      _addressCacheOrder.remove(key);
    } else if (_addressCache.length >= _addressCacheCapacity) {
      _addressCache.remove(_addressCacheOrder.removeAt(0));
    }
    _addressCache[key] = address;
    _addressCacheOrder.add(key);
  }

  Future<String?> _doReverseGeocode(double lat, double lng, {double? accuracy}) async {
    try {
      // Akurasi adalah metadata kualitas fix, bukan alasan untuk menggeser
      // tingkat detail reverse geocode dari titik koordinat yang sama.
      // Nominatim tetap boleh mengembalikan alamat administratif jika jalan
      // tidak tersedia pada koordinat tersebut.
      const zoom = 18;
      final uri = Uri.parse(
        'https://nominatim.openstreetmap.org/reverse'
        '?lat=$lat&lon=$lng&format=json&addressdetails=1&zoom=$zoom',
      );
      final response = await http.get(uri, headers: {
        'User-Agent': 'TERMULScan/1.0 (https://github.com/termulscan/termulscan)',
        'Accept-Language': 'id',
      }).timeout(const Duration(seconds: 5));
      if (response.statusCode != 200) return null;
      final data = json.decode(response.body);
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
      addPart(addr['house_number'] != null && addr['road'] != null
          ? "${addr['road']} No. ${addr['house_number']}"
          : null);
      if (parts.isEmpty) {
        addPart(addr['road'] ?? addr['pedestrian'] ?? addr['path'] ??
            addr['residential']);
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
      return parts.isNotEmpty ? parts.join(', ') : data['display_name'];
    } catch (e) {
      return null;
    }
  }
}
