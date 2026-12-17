import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'dart:io';

import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/scan_entry.dart';
import 'photo_file_recovery.dart';

class StorageService {
  static final StorageService _instance = StorageService._internal();
  factory StorageService() => _instance;
  StorageService._internal();

  static const _entriesKey = 'scan_entries';
  static const _photoTasksKey = 'pending_photo_tasks_v1';
  static const _corruptEntriesBackupKey = 'scan_entries_corrupt_backup_v1';
  static const _corruptTasksBackupKey = 'pending_photo_tasks_corrupt_backup_v1';

  final List<ScanEntry> _entries = [];
  final Map<String, Map<String, dynamic>> _pendingPhotoTasks = {};

  Timer? _saveDebounceTimer;
  Future<void> _persistChain = Future.value();
  bool _initialized = false;
  Future<void>? _initFuture;
  bool _metadataCorrupt = false;
  String? _corruptEntriesRaw;
  String? _corruptTasksRaw;
  int _idCounter = 0;

  List<ScanEntry> get entries => List.unmodifiable(_entries);

  Future<void> init() async {
    if (_initialized) return;
    final pending = _initFuture;
    if (pending != null) return pending;

    final initialization = _initialize();
    _initFuture = initialization;
    try {
      await initialization;
    } catch (_) {
      if (identical(_initFuture, initialization)) {
        _initFuture = null;
      }
      rethrow;
    }
  }

  Future<void> _initialize() async {
    if (_initialized) return;
    final prefs = await SharedPreferences.getInstance();
    final data = prefs.getString(_entriesKey);
    final taskData = prefs.getString(_photoTasksKey);
    var metadataCorrupt = false;
    _metadataCorrupt = false;
    _corruptEntriesRaw = null;
    _corruptTasksRaw = null;
    _entries.clear();
    _pendingPhotoTasks.clear();

    if (data != null && data.isNotEmpty) {
      try {
        final decoded = json.decode(data);
        if (decoded is! List) {
          throw const FormatException('Format riwayat bukan daftar');
        }
        _entries.addAll(decoded
            .whereType<Map>()
            .map((e) => ScanEntry.fromMap(Map<String, dynamic>.from(e))));
      } catch (e) {
        // Jangan menganggap riwayat kosong: file foto lama mungkin masih
        // menjadi satu-satunya salinan yang dapat diselamatkan.
        metadataCorrupt = true;
        _corruptEntriesRaw = data;
        debugPrint('Metadata riwayat scan rusak; cleanup foto dilewati: $e');
      }
    }
    if (taskData != null && taskData.isNotEmpty) {
      try {
        final decoded = json.decode(taskData);
        if (decoded is! List) {
          throw const FormatException('Format antrean foto bukan daftar');
        }
        for (final raw in decoded.whereType<Map>()) {
          final task = Map<String, dynamic>.from(raw);
          final id = task['entryId']?.toString();
          if (id != null && id.isNotEmpty) {
            _pendingPhotoTasks[id] = task;
          }
        }
      } catch (e) {
        // RAW bisa menjadi sumber pemulihan terakhir bila antrean rusak.
        metadataCorrupt = true;
        _corruptTasksRaw = taskData;
        debugPrint('Metadata antrean foto rusak; cleanup foto dilewati: $e');
      }
    }

    if (!metadataCorrupt) {
      // Normalisasi data lama: foto lama hanya menyimpan path di `value`.
      // Simpan ulang dengan imagePath yang eksplisit dan path yang sudah
      // direlokasi bila file masih dapat ditemukan.
      await _repairImageReferences();
      await cleanupOrphanPhotoFiles();
    }
    _metadataCorrupt = metadataCorrupt;
    // Saat metadata korup, startup tetap berjalan tetapi tidak melakukan
    // operasi destruktif terhadap foto/RAW. Pemulihan metadata perlu tindakan
    // khusus; jangan menimpa sumber yang mungkin masih dapat diselamatkan.
    _initialized = true;
  }

  Future<List<ScanEntry>> loadAll() async {
    if (!_initialized) await init();
    return entries;
  }

  Future<void> add(ScanEntry entry) async {
    _entries.insert(0, entry);
    _triggerSave();
  }

  /// Commit foto baru dan task pemulihannya dalam satu snapshot metadata.
  /// Jika persistensi gagal, keduanya dikembalikan bersama-sama sehingga foto
  /// tidak tertinggal sebagai riwayat tanpa sumber recovery.
  Future<void> addPhotoEntryWithTask(
    ScanEntry entry, {
    double? latitude,
    double? longitude,
    bool allowFreshLocation = true,
  }) async {
    if (!entry.isPhoto) {
      throw ArgumentError.value(entry.type, 'entry.type', 'Harus berupa foto');
    }
    if (_entries.any((item) => item.id == entry.id) ||
        _pendingPhotoTasks.containsKey(entry.id)) {
      throw StateError('ID foto sudah digunakan: ${entry.id}');
    }

    _saveDebounceTimer?.cancel();
    _entries.insert(0, entry);
    _pendingPhotoTasks[entry.id] = {
      'entryId': entry.id,
      'createdAt': DateTime.now().toIso8601String(),
      'attempts': 0,
      'watermarkCompleted': false,
      'addressResolved': false,
      'addressAttempts': 0,
      'retryExhausted': false,
      'allowFreshLocation': allowFreshLocation,
      if (latitude != null) 'latitude': latitude,
      if (longitude != null) 'longitude': longitude,
    };

    try {
      await _persist();
    } catch (_) {
      _entries.removeWhere((item) => item.id == entry.id);
      _pendingPhotoTasks.remove(entry.id);
      try {
        await _persist();
      } catch (repairError) {
        debugPrint('Gagal rollback foto ${entry.id} setelah commit gagal: $repairError');
      }
      rethrow;
    }
  }

  Future<void> addEntry(ScanEntry entry) => add(entry);

  Future<ScanEntry?> getEntry(String id) async {
    try {
      return _entries.firstWhere((e) => e.id == id);
    } catch (_) {
      return null;
    }
  }

  Future<ScanEntry?> getEntryByImagePath(String path) async {
    if (!_initialized) await init();
    try {
      return _entries.firstWhere((e) => e.displayImagePath == path);
    } catch (_) {
      return null;
    }
  }

  Future<void> update(ScanEntry entry) async {
    final index = _entries.indexWhere((e) => e.id == entry.id);
    if (index != -1) {
      _entries[index] = entry;
      _triggerSave();
    }
  }

  Future<void> updateEntry(ScanEntry entry) => update(entry);

  Future<void> deleteEntry(String id) async {
    final index = _entries.indexWhere((e) => e.id == id);
    if (index == -1) return;

    final entry = _entries.removeAt(index);
    final previousTask = _pendingPhotoTasks.remove(id);

    // Persist the removal before deleting files. If Android kills the process
    // between these operations, startup cleanup can remove orphan files;
    // deleting files first could instead resurrect a history row with a
    // permanently missing photo.
    _saveDebounceTimer?.cancel();
    try {
      await _persist();
    } catch (_) {
      // A failed write must not leave the UI's in-memory history deleted.
      // Restore only this entry/task so unrelated changes made meanwhile stay.
      if (!_entries.any((e) => e.id == id)) {
        final restoreIndex = index > _entries.length ? _entries.length : index;
        _entries.insert(restoreIndex, entry);
      }
      if (previousTask != null) {
        _pendingPhotoTasks.putIfAbsent(
          id,
          () => Map<String, dynamic>.from(previousTask),
        );
      }
      try {
        await _persist();
      } catch (repairError) {
        debugPrint('Gagal memulihkan riwayat setelah penghapusan gagal: $repairError');
      }
      rethrow;
    }
    await _deleteEntryFiles(entry);
  }

  Future<void> clear() async {
    final oldEntries = List<ScanEntry>.from(_entries);
    final oldTasks = _pendingPhotoTasks.map(
      (id, task) => MapEntry(id, Map<String, dynamic>.from(task)),
    );
    _entries.clear();
    _pendingPhotoTasks.clear();

    // Commit the empty history/task queue first. If the process stops during
    // file cleanup, startup orphan cleanup can finish removing leftover files.
    _saveDebounceTimer?.cancel();
    try {
      await _persist();
    } catch (_) {
      // Restore the old history/task queue if the durable clear failed.
      // Keep entries/tasks created concurrently while persistence was pending.
      final existingIds = _entries.map((entry) => entry.id).toSet();
      final missingEntries = oldEntries
          .where((entry) => !existingIds.contains(entry.id))
          .toList();
      _entries.insertAll(0, missingEntries);
      for (final item in oldTasks.entries) {
        _pendingPhotoTasks.putIfAbsent(
          item.key,
          () => Map<String, dynamic>.from(item.value),
        );
      }
      try {
        await _persist();
      } catch (repairError) {
        debugPrint('Gagal memulihkan riwayat setelah hapus semua gagal: $repairError');
      }
      rethrow;
    }
    for (final entry in oldEntries) {
      await _deleteEntryFiles(entry);
    }
  }

  String generateId() {
    _idCounter = (_idCounter + 1) % 1000000;
    return '${DateTime.now().millisecondsSinceEpoch}_$_idCounter';
  }

  static const MethodChannel _locationChannel =
      MethodChannel('com.termulscan.app/location');

  Future<int?> getAvailableStorageBytes() async {
    try {
      final result =
          await _locationChannel.invokeMethod<Map<dynamic, dynamic>>('getStorageInfo');
      return (result?['availableBytes'] as num?)?.toInt();
    } catch (_) {
      return null;
    }
  }

  Future<int?> getTotalStorageBytes() async {
    try {
      final result =
          await _locationChannel.invokeMethod<Map<dynamic, dynamic>>('getStorageInfo');
      return (result?['totalBytes'] as num?)?.toInt();
    } catch (_) {
      return null;
    }
  }

  Future<void> cleanupOrphanPhotoFiles() async {
    Directory dir;
    try {
      dir = await _photosDir();
    } catch (_) {
      return;
    }

    final referenced = <String>{};
    for (final entry in _entries) {
      if (!entry.isPhoto) continue;
      final path = entry.displayImagePath;
      if (path != null && path.isNotEmpty) {
        referenced.add(File(path).absolute.path);
        // RAW is needed only while a persisted recovery task is pending.
        // Keeping it for every historical photo can silently double storage
        // usage if a task was lost/corrupted after the public photo was saved.
        if (_pendingPhotoTasks.containsKey(entry.id)) {
          referenced.add(File(rawPathFor(path)).absolute.path);
        }
      }
    }

    // A pending recovery task owns its RAW file even if the public path has
    // temporarily disappeared from history. Entries without a task no longer
    // need RAW once startup has loaded and repaired the persisted state.
    for (final task in _pendingPhotoTasks.values) {
      final entryId = task['entryId']?.toString();
      if (entryId == null) continue;
      try {
        final entry = _entries.firstWhere((e) => e.id == entryId);
        final publicPath = entry.displayImagePath;
        if (publicPath != null && publicPath.isNotEmpty) {
          referenced.add(File(publicPath).absolute.path);
          referenced.add(File(rawPathFor(publicPath)).absolute.path);
        }
      } catch (_) {}
    }

    // Repair interrupted watermark replacement before orphan cleanup.
    // A crash can occur after the old destination was renamed to .wm_backup_
    // but before the temporary output was renamed into place.
    await PhotoFileRecovery.recoverWatermarkArtifacts(dir);

    try {
      await for (final entity in dir.list(followLinks: false)) {
        if (entity is! File) continue;
        final name = entity.uri.pathSegments.isNotEmpty
            ? entity.uri.pathSegments.last
            : '';
        if (!name.startsWith('photo_')) continue;
        final absolute = entity.absolute.path;
        if (referenced.contains(absolute)) continue;
        // Only remove files belonging to our own generated photo naming scheme.
        if (!RegExp(r'^photo_\d+_\d+(_raw)?\.[a-z0-9]{2,5}$',
                caseSensitive: false)
            .hasMatch(name)) {
          continue;
        }
        try {
          await entity.delete();
        } catch (_) {}
      }
    } catch (_) {}
  }

  /// Storage foto aplikasi yang stabil. Android tetap memakai external app
  /// storage agar tidak membebani internal storage; fallback ke Documents.
  Future<Directory> _photosBaseDir() async {
    if (Platform.isAndroid) {
      try {
        final extDir = await getExternalStorageDirectory();
        if (extDir != null) return extDir;
      } catch (_) {}
    }
    return getApplicationDocumentsDirectory();
  }

  Future<Directory> _photosDir() async {
    final base = await _photosBaseDir();
    final dir = Directory('${base.path}/photos');
    if (!await dir.exists()) await dir.create(recursive: true);
    return dir;
  }

  Future<String> savePhoto(String sourcePath) async {
    final source = File(sourcePath);
    if (!await source.exists()) {
      throw FileSystemException('File foto sumber tidak ditemukan', sourcePath);
    }

    final photosDir = await _photosDir();
    final extension = _extensionOf(sourcePath);
    final stamp = DateTime.now().microsecondsSinceEpoch;
    final fileName = 'photo_${stamp}_${_idCounter + 1}.$extension';
    final destination = File('${photosDir.path}/$fileName');

    await source.copy(destination.path);
    if (!await destination.exists() || await destination.length() == 0) {
      try {
        await destination.delete();
      } catch (_) {}
      throw FileSystemException('Foto gagal disimpan', destination.path);
    }
    return destination.path;
  }

  String _extensionOf(String path) {
    final clean = path.split('?').first;
    final dot = clean.lastIndexOf('.');
    if (dot < 0 || dot == clean.length - 1) return 'jpg';
    final ext = clean.substring(dot + 1).toLowerCase();
    return RegExp(r'^[a-z0-9]{2,5}$').hasMatch(ext) ? ext : 'jpg';
  }

  String rawPathFor(String publicPath) {
    final dotIndex = publicPath.lastIndexOf('.');
    if (dotIndex == -1) return '${publicPath}_raw';
    return '${publicPath.substring(0, dotIndex)}_raw${publicPath.substring(dotIndex)}';
  }

  Future<void> savePhotoRawCopy(String sourcePath, String publicPath) async {
    final source = File(sourcePath);
    if (!await source.exists()) {
      throw FileSystemException('File sumber raw tidak ditemukan', sourcePath);
    }
    final raw = File(rawPathFor(publicPath));
    await source.copy(raw.path);
    if (!await raw.exists() || await raw.length() == 0) {
      throw FileSystemException('Raw foto gagal disimpan', raw.path);
    }
  }

  /// Resolve path foto yang disimpan di history. Jika absolute path lama
  /// sudah tidak valid, cari filename yang sama di storage app saat ini.
  Future<String?> resolveImagePath(ScanEntry entry) async {
    final candidates = <String>[];
    final primary = entry.displayImagePath;
    if (primary != null && primary.isNotEmpty) candidates.add(primary);

    final fileName = entry.imageFileName;
    if (fileName.isNotEmpty) {
      final dirs = await _candidatePhotoDirs();
      for (final dir in dirs) candidates.add('${dir.path}/$fileName');
    }

    final seen = <String>{};
    for (final path in candidates) {
      if (!seen.add(path)) continue;
      try {
        final file = File(path);
        if (await file.exists() && await file.length() > 0) {
          if (path != primary && entry.isPhoto) {
            await update(entry.copyWith(imagePath: path, value: path));
          }
          return path;
        }
      } catch (_) {}
    }
    return null;
  }

  Future<List<Directory>> _candidatePhotoDirs() async {
    final dirs = <Directory>[];
    final currentBase = await _photosBaseDir();
    dirs.add(Directory('${currentBase.path}/photos'));

    // Lokasi yang dipakai versi sebelumnya: Documents/photos.
    final documents = await getApplicationDocumentsDirectory();
    dirs.add(Directory('${documents.path}/photos'));

    if (Platform.isAndroid) {
      try {
        final external = await getExternalStorageDirectory();
        if (external != null) dirs.add(Directory('${external.path}/photos'));
      } catch (_) {}
    }

    final unique = <String>{};
    return dirs.where((d) => unique.add(d.path)).toList();
  }

  Future<void> _repairImageReferences() async {
    var changed = false;
    for (var i = 0; i < _entries.length; i++) {
      final entry = _entries[i];
      if (!entry.isPhoto) continue;

      final resolved = await resolveImagePath(entry);
      if (resolved != null &&
          (entry.imagePath != resolved || entry.value != resolved)) {
        _entries[i] = entry.copyWith(value: resolved, imagePath: resolved);
        changed = true;
      } else if (resolved == null && entry.imagePath == null && entry.value.isNotEmpty) {
        // Tetap isi imagePath agar entry baru/hasil migrasi konsisten.
        _entries[i] = entry.copyWith(imagePath: entry.value);
        changed = true;
      }
    }
    if (changed) await _persist();
  }

  Future<void> _deleteEntryFiles(ScanEntry entry) async {
    final paths = <String>{};
    final image = entry.displayImagePath;
    if (image != null && image.isNotEmpty) {
      // Jangan menghapus file yang masih direferensikan entry lain.
      final referencedElsewhere = _entries.any((other) =>
          other.id != entry.id && other.displayImagePath == image);
      if (!referencedElsewhere) {
        paths.add(image);
        paths.add(rawPathFor(image));
      }
    }
    for (final path in paths) {
      try {
        final file = File(path);
        if (await file.exists()) await file.delete();
      } catch (_) {}
    }
  }

  /// Jadwalkan snapshot terbaru. Jika write sebelumnya masih berjalan,
  /// snapshot baru diantrikan setelahnya — tidak pernah dibuang.
  void _triggerSave() {
    _saveDebounceTimer?.cancel();
    _saveDebounceTimer = Timer(const Duration(milliseconds: 500), () {
      unawaited(_persist().catchError((Object error) {
        debugPrint('Gagal menyimpan riwayat scan: $error');
      }));
    });
  }

  Future<void> flush() async {
    _saveDebounceTimer?.cancel();
    await _persist();
  }

  Future<void> _preserveCorruptMetadata(SharedPreferences prefs) async {
    if (!_metadataCorrupt) return;

    if (_corruptEntriesRaw != null) {
      final existing = prefs.getString(_corruptEntriesBackupKey);
      if (existing != null && existing != _corruptEntriesRaw) {
        throw StateError(
          'Cadangan metadata riwayat sebelumnya masih ada; '
          'metadata rusak terbaru tidak akan menimpa cadangan lama',
        );
      }
      if (existing == null) {
        final saved = await prefs.setString(
          _corruptEntriesBackupKey,
          _corruptEntriesRaw!,
        );
        if (!saved) {
          throw StateError('Cadangan metadata riwayat rusak gagal disimpan');
        }
      }
    }

    if (_corruptTasksRaw != null) {
      final existing = prefs.getString(_corruptTasksBackupKey);
      if (existing != null && existing != _corruptTasksRaw) {
        throw StateError(
          'Cadangan metadata antrean sebelumnya masih ada; '
          'metadata rusak terbaru tidak akan menimpa cadangan lama',
        );
      }
      if (existing == null) {
        final saved = await prefs.setString(
          _corruptTasksBackupKey,
          _corruptTasksRaw!,
        );
        if (!saved) {
          throw StateError('Cadangan metadata antrean foto rusak gagal disimpan');
        }
      }
    }

    // Clear the guard only after every damaged source has a durable backup.
    _metadataCorrupt = false;
  }

  Future<void> _persist() async {
    // Capture snapshot immediately, but serialize only inside the ordered
    // persistence chain. This prevents a slower compute() from allowing an
    // older snapshot to overwrite a newer snapshot.
    final entriesSnapshot = _entries.map((e) => e.toMap()).toList();
    final tasksSnapshot = _pendingPhotoTasks.values
        .map((task) => Map<String, dynamic>.from(task))
        .toList();

    // Recover the queue after a failed write, but preserve this operation's
    // error for callers that must not proceed destructively (for example,
    // deleting photo files before the history deletion is durable).
    final previousWrite = _persistChain.catchError((Object _) {});
    _persistChain = previousWrite.then((_) async {
      try {
        // History kecil tetap cepat; history besar memakai isolate tanpa
        // mengubah urutan commit snapshot.
        final entriesJson = entriesSnapshot.length >= 300
            ? await compute(_encodeJsonList, entriesSnapshot)
            : json.encode(entriesSnapshot);
        final tasksJson = tasksSnapshot.length >= 300
            ? await compute(_encodeJsonList, tasksSnapshot)
            : json.encode(tasksSnapshot);

        final prefs = await SharedPreferences.getInstance();
        // Preserve the exact damaged source before any later write can replace
        // it. If backup persistence fails, abort this write and keep originals.
        await _preserveCorruptMetadata(prefs);
        final entriesSaved = await prefs.setString(_entriesKey, entriesJson);
        if (!entriesSaved) {
          throw StateError('Riwayat scan gagal disimpan ke penyimpanan lokal');
        }
        final tasksSaved = await prefs.setString(_photoTasksKey, tasksJson);
        if (!tasksSaved) {
          throw StateError('Antrean pemulihan foto gagal disimpan');
        }
      } catch (e) {
        debugPrint('Error saving scan storage: $e');
        rethrow;
      }
    });
    return _persistChain;
  }

  /// Simpan task sebelum proses GPS/watermark background dimulai.
  Future<void> enqueuePhotoTask(
    String entryId, {
    double? latitude,
    double? longitude,
    bool allowFreshLocation = true,
  }) async {
    final previous = _pendingPhotoTasks[entryId];
    _pendingPhotoTasks[entryId] = {
      'entryId': entryId,
      'createdAt': previous?['createdAt'] ?? DateTime.now().toIso8601String(),
      'attempts': (previous?['attempts'] as int?) ?? 0,
      'watermarkCompleted': previous?['watermarkCompleted'] == true,
      'addressResolved': previous?['addressResolved'] == true,
      'addressAttempts': (previous?['addressAttempts'] as int?) ?? 0,
      'retryExhausted': previous?['retryExhausted'] == true,
      'allowFreshLocation': allowFreshLocation && previous?['allowFreshLocation'] != false,
      // Capture-time coordinates are persisted with the task. Recovery must
      // never silently replace an old photo's location with the phone's
      // current location after the process has been killed.
      if (latitude != null)
        'latitude': latitude
      else if (previous?['latitude'] != null)
        'latitude': previous!['latitude'],
      if (longitude != null)
        'longitude': longitude
      else if (previous?['longitude'] != null)
        'longitude': previous!['longitude'],
    };

    try {
      await _persist();
    } catch (_) {
      // Do not report an in-memory recovery task as durable when enqueue
      // failed. Restore the previous task (including capture coordinates),
      // or remove the newly created task, then best-effort persist that state.
      if (previous == null) {
        _pendingPhotoTasks.remove(entryId);
      } else {
        _pendingPhotoTasks[entryId] = Map<String, dynamic>.from(previous);
      }
      try {
        await _persist();
      } catch (repairError) {
        debugPrint('Gagal memulihkan task foto $entryId setelah enqueue gagal: $repairError');
      }
      rethrow;
    }
  }

  List<String> get pendingPhotoTaskIds => List.unmodifiable(_pendingPhotoTasks.keys);

  Map<String, dynamic>? getPhotoTask(String entryId) {
    final task = _pendingPhotoTasks[entryId];
    return task == null ? null : Map<String, dynamic>.from(task);
  }

  Future<void> _cleanupRawForEntry(String entryId) async {
    try {
      final entry = await getEntry(entryId);
      final publicPath = entry?.displayImagePath;
      if (publicPath == null || publicPath.isEmpty) return;
      final raw = File(rawPathFor(publicPath));
      if (await raw.exists()) await raw.delete();
    } catch (_) {
      // Kegagalan hapus RAW tidak boleh menggagalkan penyelesaian task.
    }
  }

  Future<void> markPhotoTaskCompleted(String entryId) async {
    final previousTask = _pendingPhotoTasks.remove(entryId);
    if (previousTask == null) {
      await _cleanupRawForEntry(entryId);
      return;
    }

    try {
      // Persist task completion before deleting the only recovery source.
      await _persist();
    } catch (_) {
      _pendingPhotoTasks.putIfAbsent(
        entryId,
        () => Map<String, dynamic>.from(previousTask),
      );
      try {
        await _persist();
      } catch (repairError) {
        debugPrint('Gagal memulihkan antrean foto $entryId: $repairError');
      }
      rethrow;
    }
    await _cleanupRawForEntry(entryId);
  }

  Future<void> _setPhotoTaskFieldsAndPersist(
    String entryId,
    Map<String, Object> fields,
  ) async {
    final task = _pendingPhotoTasks[entryId];
    if (task == null) return;

    final previousValues = <String, Object?>{};
    final hadPreviousValues = <String, bool>{};
    for (final field in fields.keys) {
      hadPreviousValues[field] = task.containsKey(field);
      previousValues[field] = task[field];
    }
    task.addAll(fields);
    try {
      await _persist();
    } catch (_) {
      // Treat related task metadata as one state transition. In particular,
      // a retry count and its timestamp must never advance independently.
      for (final field in fields.keys) {
        if (hadPreviousValues[field] == true) {
          task[field] = previousValues[field];
        } else {
          task.remove(field);
        }
      }
      try {
        await _persist();
      } catch (repairError) {
        debugPrint('Gagal memulihkan field task $entryId: $repairError');
      }
      rethrow;
    }
  }

  Future<void> _setPhotoTaskFieldAndPersist(
    String entryId,
    String field,
    Object value,
  ) =>
      _setPhotoTaskFieldsAndPersist(entryId, {field: value});

  Future<void> markPhotoTaskWatermarkCompleted(
    String entryId, {
    bool addressResolved = false,
  }) =>
      _setPhotoTaskFieldsAndPersist(entryId, {
        'watermarkCompleted': true,
        if (addressResolved) 'addressResolved': true,
      });

  Future<void> markPhotoTaskAddressResolved(String entryId) =>
      _setPhotoTaskFieldAndPersist(entryId, 'addressResolved', true);

  /// Membuka kembali task yang sebelumnya dijeda setelah retry otomatis habis.
  /// Status watermark/alamat yang sudah berhasil tetap dipertahankan.
  Future<void> resetPhotoTaskForManualRetry(String entryId) async {
    final task = _pendingPhotoTasks[entryId];
    if (task == null) return;
    await _setPhotoTaskFieldsAndPersist(entryId, {
      'attempts': 0,
      'addressAttempts': 0,
      'retryExhausted': false,
    });
  }

  Future<void> markPhotoTaskRetryExhausted(String entryId) async {
    // Retry exhaustion is a paused state, not permission to discard the
    // original capture. Keep the task persisted so startup cleanup continues
    // to treat its RAW file as referenced and available for manual recovery.
    await _setPhotoTaskFieldAndPersist(entryId, 'retryExhausted', true);
  }

  Future<void> markPhotoTaskAttempt(String entryId) async {
    final task = _pendingPhotoTasks[entryId];
    if (task == null) return;
    await _setPhotoTaskFieldsAndPersist(entryId, {
      'attempts': ((task['attempts'] as int?) ?? 0) + 1,
      'lastAttemptAt': DateTime.now().toIso8601String(),
    });
  }

  /// Address enrichment has its own retry budget so network failures do not
  /// consume attempts reserved for watermark recovery.
  Future<void> markPhotoTaskAddressAttempt(String entryId) async {
    final task = _pendingPhotoTasks[entryId];
    if (task == null) return;
    await _setPhotoTaskFieldsAndPersist(entryId, {
      'addressAttempts': ((task['addressAttempts'] as int?) ?? 0) + 1,
      'lastAddressAttemptAt': DateTime.now().toIso8601String(),
    });
  }

}


String _encodeJsonList(List<Map<String, dynamic>> value) => json.encode(value);
