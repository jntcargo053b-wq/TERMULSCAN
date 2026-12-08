import 'dart:async';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:gal/gal.dart';
import 'package:image_picker/image_picker.dart';
import 'package:gap/gap.dart';
import 'package:intl/intl.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:mobile_scanner/mobile_scanner.dart';

import '../models/scan_entry.dart';
import '../services/location_service.dart';
import '../services/storage_service.dart';
import '../services/watermark_service.dart';
import '../services/receipt_ocr_service.dart';
import '../theme/app_theme.dart';
import 'watermark_settings.dart';
import 'watermark_settings_sheet.dart';

class PhotoScanScreen extends StatefulWidget {
  /// Hasil barcode/QR yang didapat dari layar scan sebelumnya (opsional).
  /// Jika diset, kamera akan langsung terbuka tanpa menampilkan tombol.
  final String? initialBarcode;

  const PhotoScanScreen({super.key, this.initialBarcode});

  @override
  State<PhotoScanScreen> createState() => _PhotoScanScreenState();
}

class _PhotoScanScreenState extends State<PhotoScanScreen> {
  final _picker = ImagePicker();
  final _storage = StorageService();
  final _loc = LocationService();
  final _wmSettings = WatermarkSettings();
  late final Future<void> _settingsReady;

  bool _isSaving = false;
  int _photoCount = 0;
  bool _locationGranted = false;

  /// Barcode yang akan dicantumkan di watermark.
  /// Diisi dari widget.initialBarcode (bisa null).
  String? _barcode;

  /// Antrian burn watermark — FIFO chained Future. Lihat penjelasan di
  /// _burnWatermark kenapa pola ini dipakai (bukan single Completer lock).
  Future<void> _burnQueue = Future.value();

  @override
  void initState() {
    super.initState();
    _barcode = widget.initialBarcode;
    // Request location only when taking a new camera photo. Gallery imports
    // must not prompt for or depend on the device's current GPS location.
    _settingsReady = _wmSettings.load();

    // Jika ada barcode, langsung buka kamera setelah layout selesai.
    if (_barcode != null && _barcode!.isNotEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _takePhoto();
      });
    }
  }

  @override
  void dispose() {
    super.dispose();
  }

  // ============================================================================
  // Izin
  // ============================================================================

  Future<void> _checkLocationPermission() async {
    final status = await Permission.location.status;
    if (!status.isGranted) {
      final result = await Permission.location.request();
      if (mounted) setState(() => _locationGranted = result.isGranted);
    } else {
      if (mounted) setState(() => _locationGranted = true);
    }
  }

  Future<bool> _ensureGalleryPermission() async {
    var status = await Permission.photos.status;
    if (status.isGranted || status.isLimited) return true;
    status = await Permission.photos.request();
    if (status.isGranted || status.isLimited) return true;
    if (status.isPermanentlyDenied && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: const Text(
              'Izin galeri ditolak permanen — aktifkan manual di Pengaturan'),
          duration: const Duration(seconds: 4),
          action: SnackBarAction(
            label: 'BUKA SETTING',
            onPressed: openAppSettings,
          ),
        ),
      );
    }
    return false;
  }

  // ============================================================================
  // Pemindaian barcode dari gambar galeri
  // ============================================================================

  /// Scan barcode/QR dari file gambar (dipakai untuk foto yang dipilih dari
  /// galeri, di mana barcode tidak diketahui lebih dulu seperti dari layar
  /// scan kamera langsung).
  ///
  /// Pakai `mobile_scanner` yang SUDAH jadi dependency app ini
  /// (`controller.analyzeImage()`). Versi mobile_scanner 3.x: analyzeImage()
  /// mengembalikan bool dan hasil barcode dikirim lewat stream `barcodes`.
  Future<String?> _scanBarcodeFromImage(String imagePath) async {
    final controller = MobileScannerController();
    StreamSubscription<BarcodeCapture>? sub;
    try {
      final completer = Completer<String?>();
      sub = controller.barcodes.listen((capture) {
        for (final barcode in capture.barcodes) {
          if (barcode.rawValue != null && barcode.rawValue!.isNotEmpty) {
            if (!completer.isCompleted) completer.complete(barcode.rawValue);
            return;
          }
        }
      });

      final found = await controller
          .analyzeImage(imagePath)
          .timeout(const Duration(seconds: 5));
      if (!found) return null;

      return await completer.future.timeout(
        const Duration(seconds: 3),
        onTimeout: () => null,
      );
    } catch (e) {
      debugPrint('Gagal scan barcode dari gambar: $e');
      return null;
    } finally {
      await sub?.cancel();
      controller.dispose();
    }
  }

  // ============================================================================
  // Metode utama: ambil foto dari kamera
  // ============================================================================

  Future<void> _takePhoto() async {
    if (_isSaving) return;
    await _settingsReady;
    if (mounted) setState(() => _isSaving = true);

    var captureStage = 'memeriksa izin lokasi';
    String? cameraTempPath;
    try {
      if (!_locationGranted) {
        await _checkLocationPermission();
        if (!_locationGranted) {
          _showError('Izin lokasi diperlukan untuk menandai foto');
          return;
        }
      }

      // Mulai mencari GPS sebelum kamera dibuka, tanpa menahan UI kamera.
      // Hasil ini menjadi cadangan jika refresh setelah foto belum mendapat fix.
      final preCameraCoordsFuture = _loc.getCoordinatesOnly();

      final availableStorage = await _storage.getAvailableStorageBytes();
      if (availableStorage != null && availableStorage < 100 * 1024 * 1024) {
        _showError('Penyimpanan hampir penuh. Kosongkan ruang sebelum mengambil foto.');
        return;
      }
      if (availableStorage != null && availableStorage < 300 * 1024 * 1024 && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Penyimpanan sangat rendah. Foto mungkin gagal disimpan.'),
            duration: Duration(seconds: 3),
          ),
        );
      } else if (availableStorage != null &&
          availableStorage < 1024 * 1024 * 1024 && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Penyimpanan mulai rendah.'),
            duration: Duration(seconds: 2),
          ),
        );
      }

      captureStage = 'membuka kamera';
      final xfile = await _picker.pickImage(
        source: ImageSource.camera,
        // POD evidence must keep AWB/label text legible after watermarking.
        // 2048 px + quality 85 balances detail and local storage usage.
        maxWidth: 2048,
        imageQuality: 85,
        preferredCameraDevice: CameraDevice.rear,
      );
      if (xfile == null) return;
      cameraTempPath = xfile.path;

      // Catat waktu sedekat mungkin dengan saat kamera mengembalikan foto.
      // GPS dimulai paralel dengan pratinjau agar tidak menambah waktu tunggu
      // setelah pengguna menekan tombol konfirmasi.
      final capturedAt = DateTime.now();
      // Ambil ulang setelah kamera selesai agar koordinat mengikuti waktu foto.
      // Jika refresh gagal, gunakan fix yang sudah didapat saat kamera dibuka.
      final coordsFuture = (() async {
        // Batasi refresh agar tidak membuat preview/simpan menunggu terlalu lama.
        // Prewarm sudah berjalan sebelum kamera dibuka.
        final fresh = await _loc.getCoordinatesOnly(forceFresh: true).timeout(
          const Duration(seconds: 5),
          onTimeout: () => (
            lat: null,
            lng: null,
            accuracy: null,
            ageMillis: null,
            provider: null,
            isFallback: false,
          ),
        ).catchError((Object error) {
          debugPrint('Refresh GPS setelah kamera gagal: $error');
          return (
            lat: null,
            lng: null,
            accuracy: null,
            ageMillis: null,
            provider: null,
            isFallback: false,
          );
        });
        final earlier = await preCameraCoordsFuture.timeout(
          const Duration(seconds: 2),
          onTimeout: () => fresh,
        );
        if (fresh.lat == null || fresh.lng == null) return earlier;
        if (earlier.lat == null || earlier.lng == null) return fresh;
        // Dua permintaan dapat mengembalikan cache provider yang berbeda.
        // Pilih titik lebih baru, bukan sekadar hasil permintaan terakhir.
        final freshAge = fresh.ageMillis ?? 999999999;
        final earlierAge = earlier.ageMillis ?? 999999999;
        return earlierAge < freshAge ? earlier : fresh;
      })();

      HapticFeedback.mediumImpact();
      captureStage = 'menampilkan pratinjau foto';
      final confirmed = await _showPreviewAndConfirm(
        xfile.path,
        capturedAt: capturedAt,
        coordinatesFuture: coordsFuture,
      );
      if (!mounted) return;
      if (!confirmed) return;

      captureStage = 'menyalin foto, menyimpan riwayat, GPS, dan watermark';
      final entry = await _savePhotoWithCaptureLocation(
        xfile.path,
        isGallery: false,
        capturedAt: capturedAt,
        captureCoordsFuture: coordsFuture,
        onStageChanged: (stage) => captureStage = stage,
      );
      _finishSavingPhoto(entry);
    } catch (e, st) {
      debugPrint('Capture gagal pada tahap "$captureStage": $e\\n$st');
      if (mounted) _showError('Gagal ambil foto saat $captureStage: $e');
    } finally {
      // File picker tidak lagi diperlukan setelah salinan aplikasi dibuat.
      // Berlaku juga saat preview dibatalkan atau penyimpanan gagal.
      if (cameraTempPath != null) _deleteTempFile(cameraTempPath);
      if (mounted) setState(() => _isSaving = false);
    }
  }

  // ============================================================================
  // Ambil dari galeri (dengan scan barcode otomatis dari gambar)
  // ============================================================================

  Future<void> _pickFromGallery() async {
    if (_isSaving) return;
    await _settingsReady;
    if (mounted) setState(() => _isSaving = true);

    try {
      // Foto galeri tidak menggunakan lokasi perangkat saat impor.

      final availableStorage = await _storage.getAvailableStorageBytes();
      if (availableStorage != null && availableStorage < 100 * 1024 * 1024) {
        _showError('Penyimpanan hampir penuh. Kosongkan ruang sebelum mengambil foto.');
        return;
      }
      if (availableStorage != null && availableStorage < 300 * 1024 * 1024 && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Penyimpanan sangat rendah. Foto mungkin gagal disimpan.'),
            duration: Duration(seconds: 3),
          ),
        );
      } else if (availableStorage != null &&
          availableStorage < 1024 * 1024 * 1024 && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Penyimpanan mulai rendah.'),
            duration: Duration(seconds: 2),
          ),
        );
      }

      final xfile = await _picker.pickImage(
        source: ImageSource.gallery,
        // Keep enough source detail for barcode/OCR and POD label inspection.
        maxWidth: 2048,
        imageQuality: 85,
      );
      if (xfile == null) return;

      // Jika workflow berasal dari scanner, AWB awal adalah sumber kebenaran.
      // Jangan biarkan barcode lain dari foto galeri mengganti AWB yang sedang
      // diproses. Pada workflow foto mandiri, barcode boleh dideteksi dari foto.
      if (widget.initialBarcode == null || widget.initialBarcode!.isEmpty) {
        String? scannedBarcode;
        try {
          scannedBarcode = await _scanBarcodeFromImage(xfile.path);
        } catch (e) {
          debugPrint('Barcode scan gambar gagal: $e');
        }

        if (scannedBarcode != null && scannedBarcode.trim().isNotEmpty) {
          final value = scannedBarcode.trim();
          if (mounted) setState(() => _barcode = value);
          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(
                content: Text('✓ Barcode terdeteksi: $value'),
                duration: const Duration(seconds: 2),
                backgroundColor: Colors.green,
              ),
            );
          }
        } else {
          // Barcode tidak ditemukan: OCR menjadi fallback, bukan pengganti
          // scanner barcode. AWB hanya diisi bila ada label eksplisit dan
          // hasilnya tidak ambigu.
          try {
            final recognizedText =
                await ReceiptOcrService.recognizeText(xfile.path);
            final ocrAwb =
                ReceiptOcrService.extractAwbCandidate(recognizedText);
            if (ocrAwb != null) {
              if (mounted) setState(() => _barcode = ocrAwb);
              if (mounted) {
                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(
                    content: Text('✓ AWB terdeteksi melalui OCR: $ocrAwb'),
                    duration: const Duration(seconds: 3),
                    backgroundColor: Colors.green,
                  ),
                );
              }
            } else {
              if (mounted) setState(() => _barcode = null);
              if (mounted) {
                ScaffoldMessenger.of(context).showSnackBar(
                  const SnackBar(
                    content: Text(
                      'Barcode dan AWB berlabel tidak ditemukan. Periksa foto atau input AWB manual.',
                    ),
                    duration: Duration(seconds: 3),
                    backgroundColor: Colors.orange,
                  ),
                );
              }
            }
          } catch (e) {
            if (mounted) setState(() => _barcode = null);
            debugPrint('OCR foto galeri gagal: $e');
            if (mounted) {
              ScaffoldMessenger.of(context).showSnackBar(
                const SnackBar(
                  content: Text(
                    'Barcode tidak ditemukan dan OCR gagal. AWB dapat diisi manual.',
                  ),
                  duration: Duration(seconds: 3),
                  backgroundColor: Colors.orange,
                ),
              );
            }
          }
        }
      }

      // Pakai satu timestamp impor untuk preview dan watermark tersimpan.
      final importedAt = DateTime.now();
      final confirmed = await _showPreviewAndConfirm(
        xfile.path,
        capturedAt: importedAt,
        isGallery: true,
      );
      if (!mounted) return;
      if (!confirmed) {
        _deleteTempFile(xfile.path);
        return;
      }

      final entry = await _savePhotoWithCaptureLocation(
        xfile.path,
        isGallery: true,
        capturedAt: importedAt,
      );
      _finishSavingPhoto(entry);
    } catch (e) {
      if (mounted) _showError('Gagal memilih foto: $e');
    } finally {
      if (mounted) setState(() => _isSaving = false);
    }
  }

  /// Shared camera/gallery path. A valid latitude/longitude is captured as-is;
  /// accuracy is informational and never blocks saving a photo.
  Future<ScanEntry> _savePhotoWithCaptureLocation(
    String sourcePath, {
    required bool isGallery,
    DateTime? capturedAt,
    Future<({double? lat, double? lng, double? accuracy, int? ageMillis, String? provider, bool isFallback})>? captureCoordsFuture,
    void Function(String stage)? onStageChanged,
  }) async {
    // Untuk kamera, waktu shutter sudah diberikan dari _takePhoto.
    // Untuk impor galeri, timestamp tetap dibuat saat proses penyimpanan.
    final photoCapturedAt = capturedAt ?? DateTime.now();
    onStageChanged?.call('menyalin foto ke penyimpanan aplikasi');
    final savedPath = await _storage.savePhoto(sourcePath);

    try {
      // Raw copy is the immutable recovery source. If anything fails before
      // an entry is persisted, clean up both copies so no orphan files remain.
      onStageChanged?.call('membuat salinan foto asli untuk pemulihan');
      await _storage.savePhotoRawCopy(sourcePath, savedPath);

      onStageChanged?.call('mengambil koordinat GPS');
      // GPS adalah metadata opsional: kegagalan provider tidak boleh
      // menggagalkan foto yang sudah disalin ke penyimpanan aplikasi.
      final captureCoords = isGallery
          ? null
          : await (captureCoordsFuture ?? _loc.getCoordinatesOnly())
              .timeout(
                const Duration(seconds: 12),
                onTimeout: () => (
                  lat: null,
                  lng: null,
                  accuracy: null,
                  ageMillis: null,
                  provider: null,
                  isFallback: false,
                ),
              )
              .catchError((Object error) {
                debugPrint('GPS simpan foto gagal: $error');
                return (
                  lat: null,
                  lng: null,
                  accuracy: null,
                  ageMillis: null,
                  provider: null,
                  isFallback: false,
                );
              });

      // Persist the history entry and recovery task BEFORE burning the
      // watermark. If Android kills the process during image processing, the
      // next launch can recover the exact capture using the raw file and the
      // capture-time coordinates.
      final entry = ScanEntry(
        id: _storage.generateId(),
        type: ScanType.photo,
        value: savedPath,
        imagePath: savedPath,
        timestamp: photoCapturedAt,
        latitude: captureCoords?.lat,
        longitude: captureCoords?.lng,
        locationAccuracyMeters: captureCoords?.accuracy,
        locationAgeMillis: captureCoords?.ageMillis,
        locationProvider: captureCoords?.provider,
        locationIsFallback: captureCoords?.isFallback ?? false,
        locationName: null,
        scanResult: _barcode,
      );
      onStageChanged?.call('menyimpan riwayat dan antrean pemulihan foto');
      await _storage.addPhotoEntryWithTask(
        entry,
        latitude: captureCoords?.lat,
        longitude: captureCoords?.lng,
        allowFreshLocation: !isGallery,
      );

      String locationText = isGallery
          ? ''
          : (captureCoords!.lat == null || captureCoords.lng == null
              ? 'Lokasi tidak tersedia'
              : '');
      bool addressResolved = false;
      onStageChanged?.call('mencari alamat GPS');
      if (!isGallery && captureCoords!.lat != null && captureCoords.lng != null) {
        try {
          final address = await _loc
              .reverseGeocode(
                captureCoords.lat!,
                captureCoords.lng!,
                accuracy: captureCoords.accuracy,
              )
              // Alamat hanya pelengkap; jangan menahan proses watermark terlalu lama.
              .timeout(const Duration(milliseconds: 1500), onTimeout: () => null);
          if (address != null && address.trim().isNotEmpty) {
            locationText = address.trim();
            addressResolved = true;
            await _storage.update(entry.copyWith(locationName: locationText));
          }
        } catch (e) {
          debugPrint('Reverse geocode capture gagal: $e');
        }
      }

      try {
        onStageChanged?.call('membuat watermark foto');
        await _burnWatermark(
          sourcePath: savedPath,
          destPath: savedPath,
          timestamp: photoCapturedAt,
          latitude: captureCoords?.lat,
          longitude: captureCoords?.lng,
          locationText: locationText,
          barcode: _barcode,
          isGallery: isGallery,
        );
      } catch (_) {
        // Keep the entry + recovery task. The raw file is intentionally kept
        // so PhotoTaskRecoveryService can retry after the next app start.
        rethrow;
      }

      // Watermark sudah berhasil. Task hanya boleh dihapus bila alamat juga
      // sudah berhasil; jika geocoding gagal, recovery akan retry alamat
      // menggunakan koordinat capture yang tersimpan tanpa menggeser lokasi.
      onStageChanged?.call('menyelesaikan status penyimpanan foto');
      await _storage.markPhotoTaskWatermarkCompleted(entry.id);
      if (addressResolved) {
        await _storage.markPhotoTaskAddressResolved(entry.id);
        try {
          await _storage.markPhotoTaskCompleted(entry.id);
        } catch (e) {
          // Jika persist status gagal, task tetap pending dan aman untuk di-retry
          // pada startup berikutnya. Jangan menganggap penyimpanan foto gagal.
          debugPrint('Gagal menandai photo task selesai: $e');
        }
      }

      return await _storage.getEntry(entry.id) ?? entry;
    } catch (_) {
      // If the entry was not persisted yet, remove the public/raw files.
      // Once an entry exists, recovery owns those files and must keep them.
      final rawPath = _storage.rawPathFor(savedPath);
      final persisted = (await _storage.getEntryByImagePath(savedPath)) != null;
      if (!persisted) {
        try {
          final f = File(savedPath);
          if (await f.exists()) await f.delete();
        } catch (_) {}
        try {
          final f = File(rawPath);
          if (await f.exists()) await f.delete();
        } catch (_) {}
      }
      rethrow;
    }
  }

  void _finishSavingPhoto(ScanEntry entry) {
    if (!mounted) return;
    setState(() {
      _photoCount++;
      _isSaving = false;
    });

    // Jika foto berasal dari workflow Scan AWB, kembali ke scanner utama
    // setelah berhasil. Scanner akan langsung aktif lagi untuk AWB berikutnya.
    // Workflow foto mandiri tetap berada di layar ini seperti sebelumnya.
    if (widget.initialBarcode != null && widget.initialBarcode!.isNotEmpty) {
      Navigator.pop(context, entry);
      return;
    }

    _showSuccess(entry);
  }

  // ============================================================================
  // Watermark dengan antrian FIFO
  // ============================================================================

  /// Membakar watermark, diserialisasi lewat [_burnQueue] via chained Future
  /// (bukan single Completer lock — pola itu bocor kalau ada 3+ pemanggil
  /// bersamaan). Setiap panggilan mengembalikan Future terpisah yang
  /// resolve/error sesuai hasil burn PANGGILAN INI SAJA; kegagalan satu burn
  /// tidak menghentikan antrian burn lain di belakangnya.
  Future<void> _burnWatermark({
    required String sourcePath,
    required String destPath,
    required DateTime timestamp,
    required String locationText,
    double? latitude,
    double? longitude,
    String? barcode,
    bool isGallery = false,
  }) {
    final completer = Completer<void>();
    _burnQueue = _burnQueue.then((_) async {
      try {
        if (!File(sourcePath).existsSync()) {
          // JANGAN fallback ke file publik yang sudah ber-watermark — akan
          // menumpuk watermark baru di atas watermark lama.
          throw Exception(
              'File sumber watermark tidak ditemukan: $sourcePath (raw copy hilang)');
        }

        Uint8List? logoBytes;
        if (_wmSettings.hasLogo) {
          final logoFile = File(_wmSettings.logoPath!);
          if (await logoFile.exists()) {
            final length = await logoFile.length();
            // Hindari menahan asset logo multi-MB di setiap item queue.
            if (length <= 512 * 1024) {
              logoBytes = await logoFile.readAsBytes();
            }
          }
        }

        final lines = <String>[
          '${isGallery ? 'WAKTU IMPOR' : 'WAKTU'}: ${DateFormat('yyyy-MM-dd HH:mm:ss').format(timestamp)}',
          if (isGallery) 'SUMBER: FOTO GALERI',
          if (latitude != null && longitude != null)
            'GPS: ${latitude.toStringAsFixed(6)}, ${longitude.toStringAsFixed(6)}',
          if (locationText.trim().isNotEmpty) 'ALAMAT: ${locationText.trim()}',
          if (barcode != null && barcode.isNotEmpty) 'AWB: $barcode',
          if (_wmSettings.operatorName.trim().isNotEmpty)
            'Operator: ${_wmSettings.operatorName.trim()}',
          if (_wmSettings.watermarkStyle == 'timemark' && _wmSettings.customText.trim().isNotEmpty)
            'CUSTOM_TEXT: ${_wmSettings.customText.trim()}',
        ];

        await WatermarkService.burn(
          sourcePath: sourcePath,
          destPath: destPath,
          lines: lines,
          logoBytes: logoBytes,
          style: _wmSettings.watermarkStyle,
          position: _wmSettings.watermarkPosition,
        );

        if (!completer.isCompleted) completer.complete();
      } catch (e, st) {
        debugPrint('Watermark error: $e\n$st');
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              backgroundColor: AppTheme.error,
              duration: const Duration(seconds: 3),
              content: Text('⚠️ Gagal menandai watermark: $e'),
            ),
          );
        }
        if (!completer.isCompleted) completer.completeError(e, st);
      }
      // Selalu resolve normal di sini supaya antrian tetap lanjut memproses
      // burn berikutnya walau burn ini gagal (error sudah disalurkan lewat
      // `completer` di atas, terpisah dari resolusi _burnQueue).
    });
    return completer.future;
  }

  // ============================================================================
  // UI Helpers
  // ============================================================================

  Future<bool> _showPreviewAndConfirm(
    String path, {
    DateTime? capturedAt,
    bool isGallery = false,
    Future<({double? lat, double? lng, double? accuracy, int? ageMillis, String? provider, bool isFallback})>? coordinatesFuture,
  }) async {
    final result = await Navigator.of(context).push<bool>(
      MaterialPageRoute(
        fullscreenDialog: true,
        builder: (_) => _PhotoPreviewScreen(
          imagePath: path,
          barcode: _barcode,
          capturedAt: capturedAt,
          isGallery: isGallery,
          coordinatesFuture: coordinatesFuture,
          settings: _wmSettings,
        ),
      ),
    );
    return result ?? false;
  }

  void _deleteTempFile(String path) {
    try {
      final f = File(path);
      if (f.existsSync()) f.deleteSync();
    } catch (_) {
      // Abaikan
    }
  }

  void _showError(String msg) {
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(backgroundColor: AppTheme.error, content: Text(msg)),
      );
    }
  }

  void _showSuccess(ScanEntry entry) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        backgroundColor: Colors.green.shade700,
        duration: const Duration(seconds: 4),
        content: Row(
          children: [
            const Icon(Icons.check_circle, color: Colors.white, size: 18),
            const Gap(8),
            Expanded(
              child: Text(
                'Foto tersimpan  •  ${entry.locationName ?? entry.coordinatesString}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ],
        ),
        action: SnackBarAction(
          label: 'KE GALERI',
          textColor: Colors.white,
          onPressed: () => _saveToGallery(entry.value),
        ),
      ),
    );
  }

  Future<void> _saveToGallery(String filePath) async {
    final granted = await _ensureGalleryPermission();
    if (!granted) return;
    try {
      await Gal.putImage(filePath, album: 'TermulScan');
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          backgroundColor: Colors.green.shade700,
          duration: const Duration(seconds: 2),
          content: const Text('✓ Foto tersimpan ke galeri'),
        ),
      );
    } on GalException catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          backgroundColor: AppTheme.error,
          content: Text('Gagal menyimpan ke galeri: ${e.type.message}'),
        ),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          backgroundColor: AppTheme.error,
          content: Text('Gagal menyimpan ke galeri: $e'),
        ),
      );
    }
  }

  // ============================================================================
  // Build
  // ============================================================================

  @override
  Widget build(BuildContext context) {
    final hasBarcode = _barcode != null && _barcode!.isNotEmpty;

    return Scaffold(
      backgroundColor: AppTheme.bg,
      appBar: AppBar(
        title: Text(hasBarcode ? 'Foto dengan Scan' : 'Ambil Foto'),
        leading: IconButton(
          icon: const Icon(Icons.arrow_back),
          onPressed: () => Navigator.pop(context, _photoCount),
        ),
      ),
      body: Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Container(
                width: 76,
                height: 76,
                decoration: BoxDecoration(
                  color: AppTheme.accent.withValues(alpha: 0.10),
                  borderRadius: BorderRadius.circular(22),
                  border: Border.all(color: AppTheme.accent.withValues(alpha: 0.25)),
                ),
                child: const Icon(
                  Icons.add_a_photo_outlined,
                  size: 38,
                  color: AppTheme.accent,
                ),
              ),
              const Gap(18),
              Text(
                hasBarcode ? 'Ambil foto untuk AWB' : 'Dokumentasi Foto',
                textAlign: TextAlign.center,
                style: Theme.of(context).textTheme.titleLarge?.copyWith(fontSize: 21),
              ),
              const Gap(10),
              Text(
                hasBarcode
                    ? 'Barcode akan dicantumkan pada watermark foto.'
                    : 'Foto akan diberi watermark waktu dan lokasi secara otomatis.',
                textAlign: TextAlign.center,
                style: Theme.of(context).textTheme.bodyMedium,
              ),
              if (hasBarcode) ...[
                const Gap(16),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: AppTheme.surface,
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: AppTheme.border),
                  ),
                  child: Row(
                    children: [
                      const Icon(Icons.qr_code_2, color: AppTheme.accent),
                      const Gap(10),
                      Expanded(
                        child: Text(
                          _barcode!,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            color: AppTheme.textPrimary,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
              if (_photoCount > 0) ...[
                const Gap(16),
                Text(
                  'Foto tersimpan sesi ini: $_photoCount',
                  style: Theme.of(context).textTheme.bodyMedium,
                ),
              ],
              const Gap(28),
              SizedBox(
                width: double.infinity,
                height: 56,
                child: ElevatedButton.icon(
                  onPressed: _isSaving ? null : _takePhoto,
                  icon: const Icon(Icons.camera_alt),
                  label: const Text('AMBIL FOTO'),
                ),
              ),
              const Gap(12),
              SizedBox(
                width: double.infinity,
                height: 52,
                child: OutlinedButton.icon(
                  onPressed: _isSaving ? null : _pickFromGallery,
                  icon: const Icon(Icons.photo_library_outlined),
                  label: const Text('PILIH DARI GALERI'),
                ),
              ),
              const Gap(12),
              TextButton.icon(
                onPressed: () {
                  showModalBottomSheet(
                    context: context,
                    isScrollControlled: true,
                    backgroundColor: const Color(0xFF1E1E1E),
                    shape: const RoundedRectangleBorder(
                      borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
                    ),
                    builder: (_) => const WatermarkSettingsSheet(),
                  );
                },
                icon: const Icon(Icons.settings_outlined),
                label: const Text('Pengaturan watermark'),
              ),
              if (_isSaving) ...[
                const Gap(18),
                const LinearProgressIndicator(),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _PhotoPreviewScreen extends StatefulWidget {
  final String imagePath;
  final String? barcode;
  final DateTime? capturedAt;
  final bool isGallery;
  final Future<({double? lat, double? lng, double? accuracy, int? ageMillis, String? provider, bool isFallback})>? coordinatesFuture;
  final WatermarkSettings settings;

  const _PhotoPreviewScreen({
    required this.imagePath,
    required this.settings,
    this.barcode,
    this.capturedAt,
    this.isGallery = false,
    this.coordinatesFuture,
  });

  @override
  State<_PhotoPreviewScreen> createState() => _PhotoPreviewScreenState();
}

class _PhotoPreviewScreenState extends State<_PhotoPreviewScreen> {
  String? _renderedPath;
  bool _rendering = false;
  bool _lateRenderPending = false;
  String? _previewWarning;

  @override
  void initState() {
    super.initState();
    _prepareWatermarkPreview();
  }

  Future<void> _prepareWatermarkPreview() async {
    // Cegah render ganda jika retry dipicu berulang sebelum frame diperbarui.
    if (_rendering || _lateRenderPending || _renderedPath != null || widget.capturedAt == null) return;
    setState(() {
      _rendering = true;
      _previewWarning = null;
    });
    String? temporaryPath;
    try {
      // Jangan biarkan GPS yang lambat menahan pratinjau tanpa batas.
      // Future asli tetap dipakai oleh proses simpan agar lokasi tidak hilang.
      final coords = await widget.coordinatesFuture?.timeout(
        const Duration(seconds: 3),
        onTimeout: () => (
          lat: null,
          lng: null,
          accuracy: null,
          ageMillis: null,
          provider: null,
          isFallback: false,
        ),
      ).catchError((Object error) {
        debugPrint('GPS preview tidak tersedia: $error');
        return (
          lat: null,
          lng: null,
          accuracy: null,
          ageMillis: null,
          provider: null,
          isFallback: false,
        );
      });
      if (!mounted) return;
      if (!widget.isGallery && (coords?.lat == null || coords?.lng == null)) {
        setState(() => _previewWarning =
            'GPS sedang mencari koordinat. Foto tetap bisa disimpan; lokasi akan diperbarui jika ditemukan.');
      }
      final source = File(widget.imagePath);
      if (!await source.exists()) {
        if (mounted) {
          setState(() => _previewWarning =
              'File foto belum tersedia. Coba lagi preview atau ambil ulang foto.');
        }
        return;
      }
      // Gunakan resolver alamat yang sama dengan proses simpan. Jika layanan
      // online lambat, preview tetap tampil dengan koordinat yang tersedia.
      String? previewAddress;
      if (!widget.isGallery && coords?.lat != null && coords?.lng != null) {
        try {
          previewAddress = await LocationService().reverseGeocode(
            coords!.lat!,
            coords.lng!,
            accuracy: coords.accuracy,
          ).timeout(const Duration(milliseconds: 1500));
        } catch (error) {
          debugPrint('Alamat preview belum tersedia: $error');
        }
      }
      if (!mounted) return;
      temporaryPath = '${widget.imagePath}.preview_wm_${DateTime.now().microsecondsSinceEpoch}.jpg';
      final lines = <String>[
        '${widget.isGallery ? 'WAKTU IMPOR' : 'WAKTU'}: ${DateFormat('yyyy-MM-dd HH:mm:ss').format(widget.capturedAt!)}',
        if (widget.isGallery) 'SUMBER: FOTO GALERI',
        if (coords?.lat != null && coords?.lng != null)
          'GPS: ${coords!.lat!.toStringAsFixed(6)}, ${coords.lng!.toStringAsFixed(6)}',
        if (previewAddress != null && previewAddress.trim().isNotEmpty)
          'ALAMAT: $previewAddress',
        // Alamat mungkin belum tersedia saat pratinjau; simpan mencoba lagi.
        if (!widget.isGallery && (coords?.lat == null || coords?.lng == null))
          'ALAMAT: Lokasi tidak tersedia',
        if (widget.barcode != null && widget.barcode!.isNotEmpty)
          'AWB: ${widget.barcode}',
        if (widget.settings.operatorName.trim().isNotEmpty)
          'Operator: ${widget.settings.operatorName.trim()}',
        if (widget.settings.watermarkStyle == 'timemark' &&
            widget.settings.customText.trim().isNotEmpty)
          'CUSTOM_TEXT: ${widget.settings.customText.trim()}',
      ];
      Uint8List? logoBytes;
      if (widget.settings.hasLogo) {
        final logo = File(widget.settings.logoPath!);
        if (await logo.exists() && await logo.length() <= 512 * 1024) {
          logoBytes = await logo.readAsBytes();
        }
      }
      final burnFuture = WatermarkService.burn(
        sourcePath: widget.imagePath,
        destPath: temporaryPath,
        lines: lines,
        logoBytes: logoBytes,
        style: widget.settings.watermarkStyle,
        position: widget.settings.watermarkPosition,
      );
      try {
        await burnFuture.timeout(const Duration(seconds: 20));
      } on TimeoutException {
        // Timeout hanya membebaskan UI, tidak menghentikan isolate renderer.
        // Jangan hapus file yang mungkin masih ditulis. Bersihkan setelah
        // pekerjaan aslinya selesai, baik berhasil maupun gagal.
        final latePath = temporaryPath;
        temporaryPath = null;
        _lateRenderPending = true;
        unawaited(burnFuture.then(
          (_) async {
            try {
              await File(latePath).delete();
            } catch (_) {}
          },
          onError: (Object error, StackTrace stack) async {
            debugPrint('Renderer preview terlambat gagal: $error');
            try {
              await File(latePath).delete();
            } catch (_) {}
          },
        ).whenComplete(() {
          if (mounted) {
            setState(() => _lateRenderPending = false);
          } else {
            _lateRenderPending = false;
          }
        }));
        rethrow;
      }
      if (!mounted) return;
      setState(() => _renderedPath = temporaryPath);
      temporaryPath = null;
    } on TimeoutException catch (error) {
      debugPrint('Preview watermark melewati batas waktu: $error');
      if (mounted) {
        setState(() => _previewWarning =
            'Pratinjau terlalu lama. Tunggu proses lama selesai sebelum mencoba lagi; foto asli aman.');
      }
    } catch (error) {
      debugPrint('Preview watermark gagal: $error');
      if (mounted) {
        setState(() => _previewWarning = 'Pratinjau watermark tidak tersedia. Foto asli tetap aman.');
      }
    } finally {
      if (temporaryPath != null) {
        try {
          await File(temporaryPath).delete();
        } catch (_) {}
      }
      if (mounted) setState(() => _rendering = false);
    }
  }

  @override
  void dispose() {
    final path = _renderedPath;
    if (path != null) {
      // File preview bukan file sumber; aman dihapus setelah widget ditutup.
      FileImage(File(path)).evict().then((_) async {
        try {
          final file = File(path);
          if (await file.exists()) await file.delete();
        } catch (_) {}
      });
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final hasBarcode = widget.barcode != null && widget.barcode!.isNotEmpty;
    return PopScope(
      canPop: !_rendering,
      child: Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        title: const Text('Pratinjau Foto'),
      ),
      body: SafeArea(
        child: Column(
          children: [
            Expanded(
              child: InteractiveViewer(
                minScale: 0.5,
                maxScale: 4,
                child: Center(
                  child: Image.file(
                    File(_renderedPath ?? widget.imagePath),
                    key: ValueKey(_renderedPath ?? widget.imagePath),
                    fit: BoxFit.contain,
                    errorBuilder: (_, __, ___) => const Icon(
                      Icons.broken_image_outlined,
                      size: 64,
                      color: Colors.white54,
                    ),
                  ),
                ),
              ),
            ),
            if (_rendering)
              const Padding(
                padding: EdgeInsets.all(8),
                child: Text('Menyiapkan preview watermark…',
                    style: TextStyle(color: Colors.white70)),
              ),
            if (_renderedPath != null)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
                child: Text(widget.isGallery
                ? 'Pratinjau impor: foto galeri tidak memakai GPS perangkat'
                : 'Pratinjau: alamat lengkap ditambahkan saat menyimpan',
                    textAlign: TextAlign.center,
                    style: TextStyle(color: Colors.white70)),
              ),
            if (_previewWarning != null)
              Padding(
                padding: const EdgeInsets.all(8),
                child: Text(_previewWarning!,
                    style: const TextStyle(color: Colors.orangeAccent)),
              ),
            if (!_rendering && _renderedPath == null && widget.capturedAt != null)
              TextButton.icon(
                onPressed: _lateRenderPending ? null : _prepareWatermarkPreview,
                icon: const Icon(Icons.refresh),
                label: const Text('COBA LAGI PREVIEW'),
              ),
            if (hasBarcode)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                child: Text(
                  'Barcode: ${widget.barcode}',
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.center,
                  style: const TextStyle(color: Colors.white70),
                ),
              ),
            Padding(
              padding: const EdgeInsets.all(16),
              child: Row(
                children: [
                  Expanded(
                    child: OutlinedButton.icon(
                      onPressed: _rendering ? null : () => Navigator.pop(context, false),
                      icon: const Icon(Icons.refresh),
                      label: const Text('ULANGI'),
                      style: OutlinedButton.styleFrom(
                        foregroundColor: Colors.white,
                        side: const BorderSide(color: Colors.white54),
                      ),
                    ),
                  ),
                  const Gap(12),
                  Expanded(
                    child: ElevatedButton.icon(
                      onPressed: _rendering ? null : () => Navigator.pop(context, true),
                      icon: const Icon(Icons.check),
                      label: const Text('GUNAKAN'),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
      ),
    );
  }
}
