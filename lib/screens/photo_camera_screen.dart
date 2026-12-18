import 'dart:async';
import 'dart:io';

import 'package:camera/camera.dart';
import 'package:flutter/material.dart';

import '../services/location_service.dart';

typedef CameraShot = ({String path, DateTime timestamp, LocationFix location});

class PhotoCameraScreen extends StatefulWidget {
  final bool locationGranted;

  const PhotoCameraScreen({super.key, required this.locationGranted});

  @override
  State<PhotoCameraScreen> createState() => _PhotoCameraScreenState();
}

class _PhotoCameraScreenState extends State<PhotoCameraScreen>
    with WidgetsBindingObserver {
  final _location = LocationService();
  CameraController? _controller;
  Future<void> _cameraQueue = Future.value();
  Timer? _locationTimer;
  int? _locationSession;
  int? _locationRefreshSession;
  int _activation = 0;
  bool _active = false;
  bool _takingPhoto = false;
  bool _locationUnavailable = false;
  String? _cameraError;
  LocationFix _currentLocation = LocationService.unavailableFix;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _resume();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _resume();
    } else if (state != AppLifecycleState.inactive) {
      _pause();
    }
  }

  void _resume() {
    if (_active) return;
    _active = true;
    final activation = ++_activation;
    if (widget.locationGranted) unawaited(_startLocation(activation));
    _cameraQueue = _cameraQueue.then((_) => _openCamera(activation));
  }

  Future<void> _openCamera(int activation) async {
    if (!mounted || !_active || activation != _activation || _controller != null) {
      return;
    }
    CameraController? opening;
    try {
      final cameras = await availableCameras();
      if (!mounted || !_active || activation != _activation) return;
      if (cameras.isEmpty) {
        setState(() => _cameraError = 'Kamera tidak ditemukan.');
        return;
      }
      final selected = cameras.firstWhere(
        (camera) => camera.lensDirection == CameraLensDirection.back,
        orElse: () => cameras.first,
      );
      opening = CameraController(
        selected,
        ResolutionPreset.veryHigh,
        enableAudio: false,
      );
      await opening.initialize();
      if (!mounted || !_active || activation != _activation) return;
      setState(() {
        _controller = opening;
        _cameraError = null;
      });
      opening = null;
    } catch (error) {
      if (!mounted || !_active || activation != _activation) return;
      debugPrint('Kamera foto gagal dibuka: $error');
      setState(() => _cameraError =
          'Kamera tidak bisa dibuka. Periksa izin kamera dan coba lagi.');
    } finally {
      await _disposeController(opening);
    }
  }

  void _pause() {
    if (!_active) return;
    _active = false;
    _activation++;
    _locationTimer?.cancel();
    _locationTimer = null;
    final session = _locationSession;
    _locationSession = null;
    _locationUnavailable = false;
    _currentLocation = LocationService.unavailableFix;
    if (session != null) unawaited(_location.stopCameraLocation(session));
    final controller = _controller;
    _controller = null;
    _cameraQueue = _cameraQueue.then((_) => _disposeController(controller));
  }

  Future<void> _disposeController(CameraController? controller) async {
    try {
      await controller?.dispose();
    } catch (error) {
      debugPrint('Kamera foto gagal ditutup: $error');
    }
  }

  Future<void> _startLocation(int activation) async {
    final session = await _location.startCameraLocation();
    if (!mounted || !_active || activation != _activation) {
      if (session != null) await _location.stopCameraLocation(session);
      return;
    }
    if (session == null) {
      setState(() => _locationUnavailable = true);
      return;
    }
    _locationSession = session;
    unawaited(_refreshCameraLocation(session));
    _locationTimer = Timer.periodic(const Duration(milliseconds: 350), (_) {
      unawaited(_refreshCameraLocation(session));
    });
  }

  Future<void> _refreshCameraLocation(int session) async {
    if (_locationRefreshSession == session || _takingPhoto) return;
    _locationRefreshSession = session;
    try {
      final fix = await _location.getCameraLocationStatus(session);
      if (!mounted || _locationSession != session || _takingPhoto) return;
      if (_currentLocation != fix) setState(() => _currentLocation = fix);
    } finally {
      if (_locationRefreshSession == session) _locationRefreshSession = null;
    }
  }

  Future<void> _takePhoto() async {
    final controller = _controller;
    if (!_active || _takingPhoto || controller == null) return;
    setState(() => _takingPhoto = true);
    final activation = _activation;
    String? temporaryPath;
    try {
      final time = DateTime.now();
      final session = _locationSession;
      final coordinates = session == null
          ? Future.value(LocationService.unavailableFix)
          : _location.captureCameraLocation(session);

      final photo = await controller.takePicture();
      temporaryPath = photo.path;
      final fix = await coordinates;
      if (!mounted || !_active || activation != _activation) return;
      Navigator.of(context).pop<CameraShot>((
        path: photo.path,
        timestamp: time,
        location: fix,
      ));
      temporaryPath = null;
    } catch (error) {
      debugPrint('Kamera gagal mengambil foto: $error');
      if (mounted && _active) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Foto gagal diambil. Coba lagi.')),
        );
      }
    } finally {
      if (temporaryPath != null) {
        try {
          await File(temporaryPath).delete();
        } on FileSystemException catch (error) {
          debugPrint('File kamera sementara gagal dihapus: $error');
        }
      }
      if (mounted) setState(() => _takingPhoto = false);
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _pause();
    super.dispose();
  }

  String get _statusText {
    if (_takingPhoto) return 'Menyiapkan foto…';
    if (!widget.locationGranted) return 'Foto tanpa lokasi';
    if (_locationUnavailable) return 'Lokasi tidak tersedia';
    final lat = _currentLocation.lat;
    final lng = _currentLocation.lng;
    if (lat == null || lng == null) return 'Mencari lokasi…';
    final source = _currentLocation.isFallback
        ? 'Lokasi terakhir'
        : switch (_currentLocation.provider) {
            'gps' => 'GPS satelit',
            'network' => 'Lokasi jaringan',
            _ => 'Lokasi perangkat',
          };
    final accuracy = _currentLocation.accuracy;
    final label = accuracy == null ? source : '$source · ±${accuracy.round()} m';
    return '$label\n${lat.toStringAsFixed(6)}, ${lng.toStringAsFixed(6)}';
  }

  @override
  Widget build(BuildContext context) {
    final controller = _controller;
    final error = _cameraError;
    return PopScope(
      canPop: !_takingPhoto,
      child: Scaffold(
        backgroundColor: Colors.black,
        appBar: AppBar(title: const Text('Ambil foto')),
        body: SafeArea(
          child: Column(
            children: [
              Expanded(
                child: Center(
                  child: controller != null
                      ? CameraPreview(controller)
                      : error == null
                          ? const CircularProgressIndicator()
                          : Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Text(error,
                                    style:
                                        const TextStyle(color: Colors.white)),
                                TextButton(
                                  onPressed: () {
                                    setState(() => _cameraError = null);
                                    _cameraQueue = _cameraQueue
                                        .then((_) => _openCamera(_activation));
                                  },
                                  child: const Text('Coba lagi'),
                                ),
                              ],
                            ),
                ),
              ),
              Text(
                _statusText,
                textAlign: TextAlign.center,
                style: const TextStyle(color: Colors.white70),
              ),
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 16),
                child: IconButton.filled(
                  tooltip: 'Ambil foto',
                  iconSize: 36,
                  onPressed:
                      controller == null || _takingPhoto ? null : _takePhoto,
                  icon: const Icon(Icons.camera_alt_outlined),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
