import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';
import 'package:intl/intl.dart';

import '../screens/watermark_settings.dart';
import 'location_service.dart';
import 'storage_service.dart';
import 'watermark_service.dart';

/// Memproses pipeline foto di luar Widget State.
///
/// Service ini sengaja tidak menyimpan BuildContext/State/ScaffoldMessenger,
/// sehingga task background tidak menahan PhotoScanScreen setelah dispose().
class PhotoTaskRecoveryService {
  PhotoTaskRecoveryService._();
  static final instance = PhotoTaskRecoveryService._();

  final _storage = StorageService();
  final _location = LocationService();
  final _settings = WatermarkSettings();
  Future<void> _chain = Future.value();
  final _inFlight = <String, Future<void>>{};
  bool _runningRecovery = false;
  Timer? _monitorTimer;

  void startMonitoring() {
    _monitorTimer?.cancel();
    _monitorTimer = Timer.periodic(const Duration(minutes: 2), (_) {
      unawaited(recoverPending());
    });
  }

  void disposeMonitoring() {
    _monitorTimer?.cancel();
    _monitorTimer = null;
  }

  /// Retry manual hanya memakai koordinat yang tersimpan pada saat capture.
  Future<void> retryEntryManually(String entryId) =>
      _queueEntry(entryId, resetRetries: true);

  Future<void> recoverPending() async {
    if (_runningRecovery) return;
    _runningRecovery = true;
    try {
      for (final entryId in List<String>.from(_storage.pendingPhotoTaskIds)) {
        try {
          await processEntry(entryId);
        } catch (e, st) {
          // Satu foto yang gagal tidak boleh menghentikan pemulihan foto lain.
          // Task yang gagal tetap tersimpan untuk percobaan berikutnya.
          debugPrint('Photo recovery task $entryId gagal: $e\\n$st');
        }
      }
    } catch (e, st) {
      // Kegagalan memuat pengaturan/plugin tidak boleh membuat startup gagal.
      // Antrean tetap tersimpan untuk percobaan monitoring berikutnya.
      debugPrint('Photo recovery startup gagal: $e\\n$st');
    } finally {
      _runningRecovery = false;
    }
  }

  /// Foreground saving and background recovery share the same render queue.
  Future<void> processEntry(String entryId) => _queueEntry(entryId);

  Future<void> _queueEntry(String entryId, {bool resetRetries = false}) {
    final existing = _inFlight[entryId];
    if (existing != null) {
      if (!resetRetries) return existing;
      return existing.catchError((Object _, StackTrace __) {}).then(
            (_) => _queueEntry(entryId, resetRetries: true),
          );
    }

    final work = _chain.then((_) async {
      if (resetRetries) await _storage.resetPhotoTaskForManualRetry(entryId);
      await _processOne(entryId);
    }).whenComplete(() {
      _inFlight.remove(entryId);
    });
    _inFlight[entryId] = work;
    _chain = work.catchError((Object _, StackTrace __) {});
    return work;
  }

  Future<void> _processOne(String entryId) async {
    final task = _storage.getPhotoTask(entryId);
    if (task == null || task['retryExhausted'] == true) return;
    final entry = await _storage.getEntry(entryId);
    if (entry == null || !entry.isPhoto) {
      await _storage.markPhotoTaskCompleted(entryId);
      return;
    }

    final isGalleryImport = task['allowFreshLocation'] == false;
    final taskLat = task['latitude'];
    final taskLng = task['longitude'];
    final hasTaskCoordinates = taskLat is num && taskLng is num;
    final lat = isGalleryImport
        ? null
        : (hasTaskCoordinates ? taskLat.toDouble() : entry.latitude);
    final lng = isGalleryImport
        ? null
        : (hasTaskCoordinates ? taskLng.toDouble() : entry.longitude);
    final hasCoordinates = lat != null &&
        lng != null &&
        LocationService.hasValidCoordinates(lat, lng);
    final watermarkCompleted = task['watermarkCompleted'] == true;
    final addressResolved = task['addressResolved'] == true;

    if (watermarkCompleted && (addressResolved || !hasCoordinates)) {
      await _storage.markPhotoTaskCompleted(entryId);
      return;
    }

    final attempts = (task['attempts'] as int?) ?? 0;
    final addressAttempts = (task['addressAttempts'] as int?) ?? 0;
    if ((!watermarkCompleted && attempts >= 3) ||
        (watermarkCompleted && addressAttempts >= 3)) {
      await _storage.markPhotoTaskRetryExhausted(entryId);
      return;
    }

    final publicPath = entry.displayImagePath;
    final rawPath = publicPath == null || publicPath.isEmpty
        ? null
        : _storage.rawPathFor(publicPath);

    if (watermarkCompleted) {
      await _storage.markPhotoTaskAddressAttempt(entryId);
    } else {
      await _storage.markPhotoTaskAttempt(entryId);
    }
    final lastAttempt =
        (watermarkCompleted ? addressAttempts : attempts) + 1 >= 3;

    try {
      if (rawPath == null ||
          publicPath == null ||
          !await File(rawPath).exists()) {
        throw FileSystemException(
            'File asli untuk watermark tidak ditemukan', rawPath);
      }

      final address = hasCoordinates
          ? await _location
              .reverseGeocode(
                lat,
                lng,
                accuracy: entry.locationIsFallback
                    ? null
                    : entry.locationAccuracyMeters,
              )
              .timeout(const Duration(seconds: 3), onTimeout: () => null)
          : null;
      if (watermarkCompleted && (address == null || address.isEmpty)) {
        if (lastAttempt) await _storage.markPhotoTaskRetryExhausted(entryId);
        return;
      }

      final savedAddress = address?.trim();
      final resolved = savedAddress != null && savedAddress.isNotEmpty;
      final locationText = resolved
          ? savedAddress
          : !isGalleryImport && !hasCoordinates
              ? 'Lokasi tidak tersedia'
              : '';

      await _settings.load();
      final logoBytes = await _loadCompactLogo();
      final lines = <String>[
        '${isGalleryImport ? 'WAKTU IMPOR' : 'WAKTU'}: ${DateFormat('yyyy-MM-dd HH:mm:ss').format(entry.timestamp)}',
        if (isGalleryImport) 'SUMBER: FOTO GALERI',
        if (hasCoordinates)
          'GPS: ${lat.toStringAsFixed(6)}, ${lng.toStringAsFixed(6)}',
        if (locationText.isNotEmpty) 'ALAMAT: $locationText',
        if (entry.scanResult?.isNotEmpty == true) 'AWB: ${entry.scanResult}',
        if (_settings.operatorName.trim().isNotEmpty)
          'Operator: ${_settings.operatorName.trim()}',
        if (_settings.watermarkStyle == 'timemark' &&
            _settings.customText.trim().isNotEmpty)
          'CUSTOM_TEXT: ${_settings.customText.trim()}',
      ];
      await WatermarkService.burn(
        sourcePath: rawPath,
        destPath: publicPath,
        lines: lines,
        logoBytes: logoBytes,
        style: _settings.watermarkStyle,
        position: _settings.watermarkPosition,
      );
      await _evictPublicImage(publicPath);

      // Only publish the resolved address to history after the image has it.
      await _storage.update(entry.copyWith(
        latitude: hasCoordinates ? lat : null,
        longitude: hasCoordinates ? lng : null,
        locationName: savedAddress,
      ));
      await _storage.markPhotoTaskWatermarkCompleted(
        entryId,
        addressResolved: resolved,
      );
      if (resolved || !hasCoordinates) {
        await _storage.markPhotoTaskCompleted(entryId);
      }
    } catch (_) {
      final completionField =
          watermarkCompleted ? 'addressResolved' : 'watermarkCompleted';
      if (lastAttempt &&
          _storage.getPhotoTask(entryId)?[completionField] != true) {
        await _storage.markPhotoTaskRetryExhausted(entryId);
      }
      rethrow;
    }
  }

  Future<void> _evictPublicImage(String path) async {
    try {
      await FileImage(File(path)).evict();
    } catch (e) {
      debugPrint('Gagal memperbarui cache foto $path: $e');
    }
  }

  Future<Uint8List?> _loadCompactLogo() async {
    if (!_settings.hasLogo) return null;
    final path = _settings.logoPath;
    if (path == null || path.isEmpty) return null;
    final file = File(path);
    if (!await file.exists()) return null;
    // WatermarkService melakukan decode+resize di isolate. Batasi file logo
    // sebelum dikirim ke isolate agar antrean tidak menahan asset multi-MB.
    final bytes = await file.readAsBytes();
    if (bytes.length <= 512 * 1024) return bytes;
    return null;
  }
}
