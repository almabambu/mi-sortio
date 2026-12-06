import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:get_thumbnail_video/index.dart';
import 'package:get_thumbnail_video/video_thumbnail.dart';
import 'package:media_scanner/media_scanner.dart';
import 'package:path_provider/path_provider.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:photo_manager/photo_manager.dart';
import 'package:share_plus/share_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:video_player/video_player.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  SystemChrome.setSystemUIOverlayStyle(
    const SystemUiOverlayStyle(
      statusBarColor: Colors.transparent,
      statusBarIconBrightness: Brightness.light,
      systemNavigationBarColor: Color(0xFF121214),
      systemNavigationBarIconBrightness: Brightness.light,
    ),
  );
  runApp(const SortioApp());
}

// ============================================================================
// THEME & COLORS
// ============================================================================
class SortioColors {
  static const Color black = Color(0xFF000000);
  static const Color surface = Color(0xFF121214);
  static const Color sheet = Color(0xFF161618);
  static const Color card = Color(0xFF1C1C1E);
  static const Color cardElevated = Color(0xFF242426);
  static const Color border = Color(0xFF2C2C2E);
  static const Color borderSubtle = Color(0xFF222225);
  static const Color yellow = Color(0xFFFFD600);
  static const Color white = Color(0xFFFFFFFF);
  static const Color textSecondary = Color(0xFF9A9AA0);
  static const Color textMuted = Color(0xFF6E6E73);
  static const Color danger = Color(0xFFFF453A);
}

class SortioApp extends StatelessWidget {
  const SortioApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Sortio',
      debugShowCheckedModeBanner: false,
      theme: ThemeData.dark(useMaterial3: true).copyWith(
        scaffoldBackgroundColor: SortioColors.black,
        colorScheme: const ColorScheme.dark(
          primary: SortioColors.yellow,
          onPrimary: SortioColors.black,
          surface: SortioColors.surface,
          onSurface: SortioColors.white,
        ),
      ),
      home: const SortioHomePage(),
    );
  }
}

// ============================================================================
// VIDEO THUMBNAIL CACHE (LRU + CONCURRENCY LIMITER)
// ============================================================================
class VideoThumbCache {
  static const int _maxEntries = 260;
  static const int _maxConcurrent = 3;

  static final LinkedHashMap<String, Uint8List> _cache =
      LinkedHashMap<String, Uint8List>();
  static final Map<String, Future<Uint8List?>> _inFlight = {};
  static int _activeJobs = 0;
  static final Queue<Completer<void>> _waitQueue = Queue<Completer<void>>();

  static Uint8List? getCached(String path) => _cache[path];

  static Future<Uint8List?> load(String videoPath) {
    final existing = _cache[videoPath];
    if (existing != null) {
      _cache.remove(videoPath);
      _cache[videoPath] = existing;
      return Future.value(existing);
    }
    return _inFlight.putIfAbsent(videoPath, () => _generate(videoPath));
  }

  static Future<Uint8List?> _generate(String videoPath) async {
    if (_activeJobs >= _maxConcurrent) {
      final gate = Completer<void>();
      _waitQueue.add(gate);
      await gate.future;
    }
    _activeJobs++;
    try {
      final Uint8List? bytes = await VideoThumbnail.thumbnailData(
        video: videoPath,
        imageFormat: ImageFormat.JPEG,
        maxWidth: 260,
        maxHeight: 260,
        timeMs: 800,
        quality: 70,
      );
      if (bytes != null && bytes.isNotEmpty) {
        if (_cache.length >= _maxEntries) {
          _cache.remove(_cache.keys.first);
        }
        _cache[videoPath] = bytes;
      }
      return bytes;
    } catch (_) {
      return null;
    } finally {
      _inFlight.remove(videoPath);
      _activeJobs--;
      if (_waitQueue.isNotEmpty) {
        _waitQueue.removeFirst().complete();
      }
    }
  }

  static void renameKey(String oldPath, String newPath) {
    final bytes = _cache.remove(oldPath);
    if (bytes != null) {
      _cache[newPath] = bytes;
    }
  }
}

// ============================================================================
// DOMAIN MODELS
// ============================================================================
enum MediaType { image, video }

enum SortOrder {
  newest('Más recientes'),
  oldest('Más antiguos'),
  nameAsc('Nombre (A–Z)');

  final String label;
  const SortOrder(this.label);
}

enum DateFilterKind { all, today, last7Days, last30Days, month }

class DateFilter {
  final DateFilterKind kind;
  final String? yearMonth;

  const DateFilter.all()
      : kind = DateFilterKind.all,
        yearMonth = null;

  const DateFilter.today()
      : kind = DateFilterKind.today,
        yearMonth = null;

  const DateFilter.last7Days()
      : kind = DateFilterKind.last7Days,
        yearMonth = null;

  const DateFilter.last30Days()
      : kind = DateFilterKind.last30Days,
        yearMonth = null;

  const DateFilter.month(this.yearMonth) : kind = DateFilterKind.month;

  String get label {
    switch (kind) {
      case DateFilterKind.all:
        return 'All';
      case DateFilterKind.today:
        return 'Hoy';
      case DateFilterKind.last7Days:
        return 'Últimos 7 días';
      case DateFilterKind.last30Days:
        return 'Últimos 30 días';
      case DateFilterKind.month:
        return yearMonth ?? 'Mes';
    }
  }

  bool matches(DateTime date) {
    final now = DateTime.now();
    switch (kind) {
      case DateFilterKind.all:
        return true;
      case DateFilterKind.today:
        return date.year == now.year &&
            date.month == now.month &&
            date.day == now.day;
      case DateFilterKind.last7Days:
        return date.isAfter(now.subtract(const Duration(days: 7)));
      case DateFilterKind.last30Days:
        return date.isAfter(now.subtract(const Duration(days: 30)));
      case DateFilterKind.month:
        final ym = '${date.year}-${date.month.toString().padLeft(2, '0')}';
        return ym == yearMonth;
    }
  }

  @override
  bool operator ==(Object other) =>
      other is DateFilter && other.kind == kind && other.yearMonth == yearMonth;

  @override
  int get hashCode => Object.hash(kind, yearMonth);
}

class MediaItem {
  final String path;
  final String name;
  final String albumPath;
  final String albumName;
  final MediaType type;
  final DateTime modified;
  final int sizeBytes;
  final int? durationSeconds;
  final bool isOnSdCard;

  const MediaItem({
    required this.path,
    required this.name,
    required this.albumPath,
    required this.albumName,
    required this.type,
    required this.modified,
    required this.sizeBytes,
    this.durationSeconds,
    this.isOnSdCard = false,
  });

  MediaItem copyWith({
    String? path,
    String? name,
    String? albumPath,
    String? albumName,
    int? durationSeconds,
    bool? isOnSdCard,
  }) {
    return MediaItem(
      path: path ?? this.path,
      name: name ?? this.name,
      albumPath: albumPath ?? this.albumPath,
      albumName: albumName ?? this.albumName,
      type: type,
      modified: modified,
      sizeBytes: sizeBytes,
      durationSeconds: durationSeconds ?? this.durationSeconds,
      isOnSdCard: isOnSdCard ?? this.isOnSdCard,
    );
  }
}

class AlbumFolder {
  final String name;
  final String path;
  final int itemCount;
  final String? thumbnailPath;
  final MediaType? thumbnailType;
  final bool isOnSdCard;

  const AlbumFolder({
    required this.name,
    required this.path,
    required this.itemCount,
    required this.thumbnailPath,
    required this.thumbnailType,
    required this.isOnSdCard,
  });
}

class UndoEntry {
  final String currentFilePath;
  final String originalFilePath;
  final bool wasDeleted;
  final MediaType mediaType;
  final DateTime modified;
  final int sizeBytes;
  final int? durationSeconds;

  const UndoEntry({
    required this.currentFilePath,
    required this.originalFilePath,
    required this.wasDeleted,
    required this.mediaType,
    required this.modified,
    required this.sizeBytes,
    this.durationSeconds,
  });
}

// ============================================================================
// MAIN SCREEN
// ============================================================================
class SortioHomePage extends StatefulWidget {
  const SortioHomePage({super.key});

  @override
  State<SortioHomePage> createState() => _SortioHomePageState();
}

class _SortioHomePageState extends State<SortioHomePage>
    with WidgetsBindingObserver {
  static const String _internalStorageRoot = '/storage/emulated/0';

  static const Set<String> _imageExts = {
    'jpg',
    'jpeg',
    'png',
    'webp',
    'gif',
    'heic',
    'heif',
    'bmp',
    'avif',
  };

  static const Set<String> _videoExts = {
    'mp4',
    'mkv',
    'webm',
    'mov',
    '3gp',
    'avi',
    'm4v',
  };

  static const Set<String> _ignoredDirs = {
    'Android',
    '.thumbnails',
    '.trash',
    '.Trash',
    'lost+found',
    '.SortioTrash',
    'System Volume Information',
  };

  static const String _prefHiddenKey = 'sortio_hidden_albums';
  static const String _prefPinnedKey = 'sortio_pinned_albums';
  static const String _prefCustomKey = 'sortio_custom_albums';
  static const String _prefSortKey = 'sortio_sort_order';

  bool _hasPermission = false;
  bool _isLoading = false;
  bool _isMoving = false;
  bool _isMuted = true;
  bool _isGridExpanded = false;
  bool _isGridViewMode = false;

  List<String> _sdCardRoots = [];
  List<MediaItem> _allMedia = [];
  List<AlbumFolder> _allAlbums = [];
  final List<List<UndoEntry>> _undoStack = [];
  final Set<String> _gridSelectedPaths = {};

  Set<String> _hiddenAlbums = {};
  Set<String> _pinnedAlbums = {};
  Set<String> _customAlbums = {};
  SortOrder _sortOrder = SortOrder.newest;

  /// null = todos los álbumes seleccionados ("All")
  Set<String>? _selectedAlbumPaths;
  DateFilter _selectedDateFilter = const DateFilter.all();
  int _currentIndex = 0;

  String? _statusMessage;
  Timer? _statusTimer;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _initApp();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _statusTimer?.cancel();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _checkPermissionAndScan();
    }
  }

  Future<void> _initApp() async {
    await _loadPreferences();
    await _checkPermissionAndScan();
  }

  Future<void> _loadPreferences() async {
    final prefs = await SharedPreferences.getInstance();
    final sortName = prefs.getString(_prefSortKey);
    setState(() {
      _hiddenAlbums = (prefs.getStringList(_prefHiddenKey) ?? []).toSet();
      _pinnedAlbums = (prefs.getStringList(_prefPinnedKey) ?? []).toSet();
      _customAlbums = (prefs.getStringList(_prefCustomKey) ?? []).toSet();
      _sortOrder = SortOrder.values.firstWhere(
        (e) => e.name == sortName,
        orElse: () => SortOrder.newest,
      );
    });
  }

  Future<void> _savePreferences() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList(_prefHiddenKey, _hiddenAlbums.toList());
    await prefs.setStringList(_prefPinnedKey, _pinnedAlbums.toList());
    await prefs.setStringList(_prefCustomKey, _customAlbums.toList());
    await prefs.setString(_prefSortKey, _sortOrder.name);
  }

  Future<void> _checkPermissionAndScan() async {
    if (!Platform.isAndroid) return;
    final manageStatus = await Permission.manageExternalStorage.status;
    final legacyStatus = await Permission.storage.status;
    final granted = manageStatus.isGranted || legacyStatus.isGranted;

    if (!mounted) return;
    setState(() => _hasPermission = granted);
    if (granted && _allMedia.isEmpty) {
      await _scanStorage();
    }
  }

  Future<void> _requestStoragePermission() async {
    final status = await Permission.manageExternalStorage.request();
    if (status.isGranted) {
      setState(() => _hasPermission = true);
      await _scanStorage();
      return;
    }

    final legacy = await Permission.storage.request();
    if (legacy.isGranted) {
      setState(() => _hasPermission = true);
      await _scanStorage();
      return;
    }

    if (status.isPermanentlyDenied || status.isDenied) {
      await openAppSettings();
    }
  }

  /// Escanea memoria interna (/storage/emulated/0) y tarjetas SD en /storage/
  List<String> _discoverStorageRoots() {
    final roots = <String>[];
    if (Directory(_internalStorageRoot).existsSync()) {
      roots.add(_internalStorageRoot);
    }

    final storageDir = Directory('/storage');
    if (storageDir.existsSync()) {
      try {
        for (final entity in storageDir.listSync(followLinks: false)) {
          if (entity is Directory) {
            final name = _basename(entity.path);
            if (name == 'emulated' || name == 'self' || name.startsWith('.')) {
              continue;
            }
            try {
              entity.listSync(followLinks: false);
              if (!roots.contains(entity.path)) {
                roots.add(entity.path);
              }
            } catch (_) {}
          }
        }
      } catch (_) {}
    }

    // Respaldo con /proc/mounts si el listado directo de /storage estuviera restringido
    if (roots.length <= 1) {
      try {
        final mountsFile = File('/proc/mounts');
        if (mountsFile.existsSync()) {
          for (final line in mountsFile.readAsLinesSync()) {
            final parts = line.split(' ');
            if (parts.length >= 2) {
              final mountPoint = parts[1];
              if (mountPoint.startsWith('/storage/') &&
                  !mountPoint.startsWith('/storage/emulated') &&
                  !mountPoint.startsWith('/storage/self')) {
                final d = Directory(mountPoint);
                if (d.existsSync() && !roots.contains(mountPoint)) {
                  try {
                    d.listSync(followLinks: false);
                    roots.add(mountPoint);
                  } catch (_) {}
                }
              }
            }
          }
        }
      } catch (_) {}
    }
    return roots;
  }

  bool _isSdCardPath(String path) {
    return _sdCardRoots.any((sdRoot) => path.startsWith(sdRoot));
  }

  Future<void> _scanStorage() async {
    setState(() => _isLoading = true);
    try {
      final allRoots = _discoverStorageRoots();
      final sdRoots =
          allRoots.where((r) => r != _internalStorageRoot).toList();
      _sdCardRoots = sdRoots;

      final foundMedia = <MediaItem>[];
      for (final rootPath in allRoots) {
        final rootDir = Directory(rootPath);
        if (await rootDir.exists()) {
          final isSd = rootPath != _internalStorageRoot;
          await _walkDirectory(rootDir, rootPath, isSd, 0, foundMedia);
        }
      }

      foundMedia.sort((a, b) => b.modified.compareTo(a.modified));
      final albums = _buildAlbumsFromMedia(foundMedia);

      if (!mounted) return;
      setState(() {
        _allMedia = foundMedia;
        _allAlbums = albums;
        _isLoading = false;
        _clampCurrentIndex();
      });

      unawaited(_hydrateVideoDurations());
    } catch (e) {
      if (!mounted) return;
      setState(() => _isLoading = false);
      _showToast('Error al escanear almacenamiento: $e');
    }
  }

  Future<void> _hydrateVideoDurations() async {
    try {
      PhotoManager.setIgnorePermissionCheck(true);
      final videos = await PhotoManager.getAssetListRange(
        start: 0,
        end: 10000,
        type: RequestType.video,
      );
      if (videos.isEmpty) return;

      final durationByRelAndName = <String, int>{};
      final durationByName = <String, int>{};

      for (final asset in videos) {
        final title = asset.title?.toLowerCase();
        if (title == null || title.isEmpty || asset.duration <= 0) continue;
        final rel = (asset.relativePath ?? '')
            .replaceAll(RegExp(r'^/+|/+$'), '')
            .toLowerCase();
        durationByRelAndName['$rel/$title'] = asset.duration;
        durationByName.putIfAbsent(title, () => asset.duration);
      }

      if (!mounted) return;
      bool changed = false;
      final updated = _allMedia.map((item) {
        if (item.type != MediaType.video || item.durationSeconds != null) {
          return item;
        }
        final nameLower = item.name.toLowerCase();
        final relFolder = _basename(item.albumPath).toLowerCase();
        int? dur;
        for (final entry in durationByRelAndName.entries) {
          if (entry.key.endsWith('/$relFolder/$nameLower') ||
              entry.key == '$relFolder/$nameLower') {
            dur = entry.value;
            break;
          }
        }
        dur ??= durationByName[nameLower];
        if (dur != null && dur > 0) {
          changed = true;
          return item.copyWith(durationSeconds: dur);
        }
        return item;
      }).toList();

      if (changed && mounted) {
        setState(() => _allMedia = updated);
      }
    } catch (_) {}
  }

  Future<void> _walkDirectory(
    Directory dir,
    String storageRoot,
    bool isSd,
    int depth,
    List<MediaItem> out,
  ) async {
    if (depth > 6) return;
    final dirName = _basename(dir.path);
    if (depth > 0 && (dirName.startsWith('.') || _ignoredDirs.contains(dirName))) {
      return;
    }

    List<FileSystemEntity> entities;
    try {
      entities = dir.listSync(followLinks: false);
    } catch (_) {
      return;
    }

    if (depth > 0 && entities.any((e) => _basename(e.path) == '.nomedia')) {
      return;
    }

    for (final entity in entities) {
      if (entity is Directory) {
        await _walkDirectory(entity, storageRoot, isSd, depth + 1, out);
      } else if (entity is File) {
        final ext = _extension(entity.path);
        MediaType? type;
        if (_imageExts.contains(ext)) {
          type = MediaType.image;
        } else if (_videoExts.contains(ext)) {
          type = MediaType.video;
        }
        if (type == null) continue;

        try {
          final stat = entity.statSync();
          if (stat.size <= 0) continue;
          final parentPath = entity.parent.path;
          final albumName = parentPath == storageRoot
              ? (isSd ? 'SD Card' : 'Internal Storage')
              : _basename(parentPath);
          out.add(
            MediaItem(
              path: entity.path,
              name: _basename(entity.path),
              albumPath: parentPath,
              albumName: albumName,
              type: type,
              modified: stat.modified,
              sizeBytes: stat.size,
              isOnSdCard: isSd,
            ),
          );
        } catch (_) {}
      }
    }
  }

  List<AlbumFolder> _buildAlbumsFromMedia(List<MediaItem> media) {
    final buckets = <String, List<MediaItem>>{};
    for (final item in media) {
      buckets.putIfAbsent(item.albumPath, () => []).add(item);
    }
    for (final customPath in _customAlbums) {
      if (Directory(customPath).existsSync()) {
        buckets.putIfAbsent(customPath, () => []);
      }
    }

    final folders = buckets.entries.map((entry) {
      final items = entry.value;
      items.sort((a, b) => b.modified.compareTo(a.modified));
      final latest = items.isNotEmpty ? items.first : null;
      final isSd = _isSdCardPath(entry.key);
      final name = entry.key == _internalStorageRoot
          ? 'Internal Storage'
          : _sdCardRoots.contains(entry.key)
              ? 'SD Card'
              : _basename(entry.key);

      return AlbumFolder(
        name: name,
        path: entry.key,
        itemCount: items.length,
        thumbnailPath: latest?.path,
        thumbnailType: latest?.type,
        isOnSdCard: isSd,
      );
    }).toList();

    folders.sort((a, b) => b.itemCount.compareTo(a.itemCount));
    return folders;
  }

  List<MediaItem> get _filteredMedia {
    final selectedSet = _selectedAlbumPaths;
    if (selectedSet != null && selectedSet.isEmpty) {
      return const [];
    }

    final list = _allMedia.where((item) {
      final matchAlbum =
          selectedSet == null || selectedSet.contains(item.albumPath);
      final matchDate = _selectedDateFilter.matches(item.modified);
      return matchAlbum && matchDate;
    }).toList();

    switch (_sortOrder) {
      case SortOrder.newest:
        list.sort((a, b) => b.modified.compareTo(a.modified));
        break;
      case SortOrder.oldest:
        list.sort((a, b) => a.modified.compareTo(b.modified));
        break;
      case SortOrder.nameAsc:
        list.sort(
          (a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()),
        );
        break;
    }
    return list;
  }

  List<AlbumFolder> get _destinationAlbums {
    final visible =
        _allAlbums.where((a) => !_hiddenAlbums.contains(a.path)).toList();
    final pinned = visible.where((a) => _pinnedAlbums.contains(a.path)).toList();
    final unpinned =
        visible.where((a) => !_pinnedAlbums.contains(a.path)).toList();
    return [...pinned, ...unpinned];
  }

  List<String> get _availableMonths {
    final set = <String>{};
    for (final item in _allMedia) {
      set.add(
        '${item.modified.year}-${item.modified.month.toString().padLeft(2, '0')}',
      );
    }
    return set.toList()..sort((a, b) => b.compareTo(a));
  }

  bool get _isFilterActive =>
      _selectedAlbumPaths != null ||
      _selectedDateFilter != const DateFilter.all();

  void _clampCurrentIndex() {
    final len = _filteredMedia.length;
    if (len == 0) {
      _currentIndex = 0;
    } else if (_currentIndex >= len) {
      _currentIndex = len - 1;
    } else if (_currentIndex < 0) {
      _currentIndex = 0;
    }
  }

  void _showToast(String msg) {
    _statusTimer?.cancel();
    setState(() => _statusMessage = msg);
    _statusTimer = Timer(const Duration(seconds: 2), () {
      if (mounted) setState(() => _statusMessage = null);
    });
  }

  // ==========================================================================
  // CORE PHYSICAL FILE OPERATIONS (INTERNAL <-> SD CARD + MEDIASTORE)
  // ==========================================================================
  Future<File> _moveFilePhysically(File source, Directory targetDir) async {
    if (!await targetDir.exists()) {
      await targetDir.create(recursive: true);
    }
    final destFile = _resolveUniqueDestination(targetDir, _basename(source.path));
    final sourcePath = source.path;

    File resultFile;
    try {
      resultFile = await source.rename(destFile.path);
    } on FileSystemException {
      // Cruce entre almacenamientos distintos (Memoria Interna <-> Tarjeta SD)
      final sourceLen = await source.length();
      final copied = await source.copy(destFile.path);
      if (!await copied.exists() || await copied.length() != sourceLen) {
        if (await copied.exists()) await copied.delete();
        throw Exception('Error verificando copia entre almacenamientos');
      }
      await source.delete();
      resultFile = copied;
    }

    VideoThumbCache.renameKey(sourcePath, resultFile.path);
    unawaited(_refreshMediaStore([sourcePath, resultFile.path]));
    return resultFile;
  }

  Future<void> _refreshMediaStore(List<String> paths) async {
    for (final path in paths) {
      try {
        await MediaScanner.loadMedia(path: path);
      } catch (_) {}
    }
  }

  File _resolveUniqueDestination(Directory dir, String fileName) {
    var candidate = File('${dir.path}/$fileName');
    if (!candidate.existsSync()) return candidate;
    final dot = fileName.lastIndexOf('.');
    final base = dot > 0 ? fileName.substring(0, dot) : fileName;
    final ext = dot > 0 ? fileName.substring(dot) : '';
    var i = 1;
    while (candidate.existsSync()) {
      candidate = File('${dir.path}/${base}_$i$ext');
      i++;
    }
    return candidate;
  }

  Future<void> _handleAlbumTap(AlbumFolder target) async {
    if (_isMoving) return;

    if (_isGridViewMode && _gridSelectedPaths.isNotEmpty) {
      final selectedItems = _filteredMedia
          .where((item) => _gridSelectedPaths.contains(item.path))
          .toList();
      if (selectedItems.isEmpty) return;
      await _moveItemsBatch(selectedItems, target);
      return;
    }

    final currentList = _filteredMedia;
    if (_currentIndex >= currentList.length) return;
    final item = currentList[_currentIndex];

    if (item.albumPath == target.path) {
      if (_currentIndex < currentList.length - 1) {
        setState(() => _currentIndex++);
      }
      _showToast('Ya está en ${target.name}');
      return;
    }

    await _moveItemsBatch([item], target, advanceSingle: true);
  }

  Future<void> _moveItemsBatch(
    List<MediaItem> itemsToMove,
    AlbumFolder target, {
    bool advanceSingle = false,
  }) async {
    setState(() => _isMoving = true);
    final batchUndo = <UndoEntry>[];
    final updates = <String, MediaItem>{};
    int failures = 0;

    for (final item in itemsToMove) {
      if (item.albumPath == target.path) continue;
      try {
        final destFile = await _moveFilePhysically(
          File(item.path),
          Directory(target.path),
        );
        batchUndo.add(
          UndoEntry(
            currentFilePath: destFile.path,
            originalFilePath: item.path,
            wasDeleted: false,
            mediaType: item.type,
            modified: item.modified,
            sizeBytes: item.sizeBytes,
            durationSeconds: item.durationSeconds,
          ),
        );
        updates[item.path] = item.copyWith(
          path: destFile.path,
          name: _basename(destFile.path),
          albumPath: target.path,
          albumName: target.name,
          isOnSdCard: target.isOnSdCard,
        );
      } catch (_) {
        failures++;
      }
    }

    if (!mounted) return;
    final updatedAll =
        _allMedia.map((e) => updates[e.path] ?? e).toList();
    final updatedAlbums = _buildAlbumsFromMedia(updatedAll);

    setState(() {
      _allMedia = updatedAll;
      _allAlbums = updatedAlbums;
      if (batchUndo.isNotEmpty) {
        _undoStack.add(batchUndo);
        if (_undoStack.length > 50) _undoStack.removeAt(0);
      }
      _gridSelectedPaths.clear();
      if (advanceSingle &&
          (_selectedAlbumPaths == null ||
              _selectedAlbumPaths!.contains(target.path))) {
        _currentIndex++;
      }
      _clampCurrentIndex();
      _isMoving = false;
    });

    if (batchUndo.isNotEmpty) {
      final count = batchUndo.length;
      _showToast(
        count == 1
            ? 'Movido a ${target.name}'
            : '$count archivos movidos a ${target.name}',
      );
    } else if (failures > 0) {
      _showToast('No se pudieron mover $failures archivo(s)');
    }
  }

  Future<void> _deleteSelectionOrCurrent() async {
    if (_isMoving) return;

    final List<MediaItem> itemsToDelete;
    if (_isGridViewMode && _gridSelectedPaths.isNotEmpty) {
      itemsToDelete = _filteredMedia
          .where((item) => _gridSelectedPaths.contains(item.path))
          .toList();
    } else {
      final list = _filteredMedia;
      if (_currentIndex >= list.length) return;
      itemsToDelete = [list[_currentIndex]];
    }

    if (itemsToDelete.isEmpty) return;

    setState(() => _isMoving = true);
    final tempDir = await getTemporaryDirectory();
    final trashDir = Directory('${tempDir.path}/.SortioTrash');
    final batchUndo = <UndoEntry>[];
    final deletedPaths = <String>{};

    for (final item in itemsToDelete) {
      try {
        final trashed = await _moveFilePhysically(File(item.path), trashDir);
        deletedPaths.add(item.path);
        batchUndo.add(
          UndoEntry(
            currentFilePath: trashed.path,
            originalFilePath: item.path,
            wasDeleted: true,
            mediaType: item.type,
            modified: item.modified,
            sizeBytes: item.sizeBytes,
            durationSeconds: item.durationSeconds,
          ),
        );
      } catch (_) {}
    }

    if (!mounted) return;
    final updatedAll =
        _allMedia.where((e) => !deletedPaths.contains(e.path)).toList();
    final updatedAlbums = _buildAlbumsFromMedia(updatedAll);

    setState(() {
      _allMedia = updatedAll;
      _allAlbums = updatedAlbums;
      if (batchUndo.isNotEmpty) {
        _undoStack.add(batchUndo);
        if (_undoStack.length > 50) _undoStack.removeAt(0);
      }
      _gridSelectedPaths.clear();
      _clampCurrentIndex();
      _isMoving = false;
    });

    if (batchUndo.isNotEmpty) {
      _showToast(
        batchUndo.length == 1
            ? 'Eliminado (toca Deshacer para restaurar)'
            : '${batchUndo.length} eliminados (toca Deshacer para restaurar)',
      );
    }
  }

  Future<void> _undoLastAction() async {
    if (_isMoving || _undoStack.isEmpty) return;
    final batch = _undoStack.removeLast();

    setState(() => _isMoving = true);
    final restoredItems = <MediaItem>[];
    final pathsToReplace = <String>{};

    for (final entry in batch) {
      try {
        final originalFile = File(entry.originalFilePath);
        final originalDir = originalFile.parent;
        final restoredFile = await _moveFilePhysically(
          File(entry.currentFilePath),
          originalDir,
        );
        pathsToReplace.add(entry.currentFilePath);
        final isSd = _isSdCardPath(originalDir.path);
        final albumName = originalDir.path == _internalStorageRoot
            ? 'Internal Storage'
            : _sdCardRoots.contains(originalDir.path)
                ? 'SD Card'
                : _basename(originalDir.path);

        restoredItems.add(
          MediaItem(
            path: restoredFile.path,
            name: _basename(restoredFile.path),
            albumPath: originalDir.path,
            albumName: albumName,
            type: entry.mediaType,
            modified: entry.modified,
            sizeBytes: entry.sizeBytes,
            durationSeconds: entry.durationSeconds,
            isOnSdCard: isSd,
          ),
        );
      } catch (_) {}
    }

    if (!mounted) return;
    final baseList = [
      ..._allMedia.where((e) => !pathsToReplace.contains(e.path)),
      ...restoredItems,
    ];
    final updatedAlbums = _buildAlbumsFromMedia(baseList);

    setState(() {
      _allMedia = baseList;
      _allAlbums = updatedAlbums;
      if (restoredItems.isNotEmpty) {
        final idx = _filteredMedia
            .indexWhere((e) => e.path == restoredItems.first.path);
        _currentIndex = idx >= 0 ? idx : 0;
      }
      _clampCurrentIndex();
      _isMoving = false;
    });

    if (restoredItems.isNotEmpty) {
      _showToast(
        restoredItems.length == 1
            ? 'Restaurado a ${restoredItems.first.albumName}'
            : '${restoredItems.length} archivos restaurados',
      );
    }
  }

  Future<void> _createNewAlbum(String rawName) async {
    final sanitized =
        rawName.trim().replaceAll(RegExp(r'[/\\:*?"<>|]'), '_');
    if (sanitized.isEmpty) return;

    final dir = Directory('$_internalStorageRoot/Pictures/$sanitized');
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }

    setState(() {
      _customAlbums.add(dir.path);
      _allAlbums = _buildAlbumsFromMedia(_allMedia);
    });
    await _savePreferences();
    _showToast('Álbum "$sanitized" creado');
  }

  Future<void> _purgeTrash() async {
    final tempDir = await getTemporaryDirectory();
    final trashDir = Directory('${tempDir.path}/.SortioTrash');
    int count = 0;
    if (await trashDir.exists()) {
      for (final entity in trashDir.listSync()) {
        if (entity is File) {
          await entity.delete();
          count++;
        }
      }
    }
    _undoStack.removeWhere((batch) => batch.every((e) => e.wasDeleted));
    setState(() {});
    _showToast(
      count > 0
          ? 'Papelera vaciada ($count archivos)'
          : 'La papelera ya está vacía',
    );
  }

  // ==========================================================================
  // MODALS (FILTER MULTI-SELECT, ALBUM SETTINGS, CREATE FOLDER)
  // ==========================================================================
  void _openFilterSheet() {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (ctx) => _FilterBottomSheet(
        albums: _allAlbums,
        availableMonths: _availableMonths,
        initialSelectedAlbumPaths: _selectedAlbumPaths,
        initialDateFilter: _selectedDateFilter,
        countMatcher: (albumSet, dateFilter) {
          if (albumSet != null && albumSet.isEmpty) return 0;
          return _allMedia.where((item) {
            final matchAlbum =
                albumSet == null || albumSet.contains(item.albumPath);
            final matchDate = dateFilter.matches(item.modified);
            return matchAlbum && matchDate;
          }).length;
        },
        onApply: (albumSet, dateFilter) {
          setState(() {
            _selectedAlbumPaths = albumSet;
            _selectedDateFilter = dateFilter;
            _gridSelectedPaths.clear();
            _currentIndex = 0;
            _clampCurrentIndex();
          });
          Navigator.pop(ctx);
        },
      ),
    );
  }

  void _openAlbumSettingsSheet() {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (ctx) => StatefulBuilder(
        builder: (context, setModalState) {
          return _AlbumSettingsSheet(
            albums: _allAlbums,
            pinnedAlbums: _pinnedAlbums,
            hiddenAlbums: _hiddenAlbums,
            onTogglePin: (path) async {
              setState(() {
                if (_pinnedAlbums.contains(path)) {
                  _pinnedAlbums.remove(path);
                } else {
                  _pinnedAlbums.add(path);
                }
              });
              setModalState(() {});
              await _savePreferences();
            },
            onToggleHide: (path) async {
              setState(() {
                if (_hiddenAlbums.contains(path)) {
                  _hiddenAlbums.remove(path);
                } else {
                  _hiddenAlbums.add(path);
                  _pinnedAlbums.remove(path);
                }
              });
              setModalState(() {});
              await _savePreferences();
            },
            onResetAll: () async {
              setState(() {
                _hiddenAlbums.clear();
                _pinnedAlbums.clear();
              });
              setModalState(() {});
              await _savePreferences();
            },
            onCreateNewAlbum: () {
              Navigator.pop(ctx);
              _openCreateAlbumDialog();
            },
            onPurgeTrash: _purgeTrash,
          );
        },
      ),
    );
  }

  void _openCreateAlbumDialog() {
    final controller = TextEditingController();
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: SortioColors.sheet,
        title: const Text(
          'Nuevo álbum',
          style:
              TextStyle(color: SortioColors.white, fontWeight: FontWeight.bold),
        ),
        content: TextField(
          controller: controller,
          autofocus: true,
          style: const TextStyle(color: SortioColors.white),
          cursorColor: SortioColors.yellow,
          decoration: InputDecoration(
            hintText: 'Nombre de la carpeta (ej. Viajes)',
            hintStyle: const TextStyle(color: SortioColors.textMuted),
            filled: true,
            fillColor: SortioColors.card,
            border: OutlineInputBorder(
              borderRadius: BorderRadius.circular(12),
              borderSide: const BorderSide(color: SortioColors.border),
            ),
            focusedBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(12),
              borderSide: const BorderSide(color: SortioColors.yellow),
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text(
              'Cancelar',
              style: TextStyle(color: SortioColors.textSecondary),
            ),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: SortioColors.yellow,
              foregroundColor: SortioColors.black,
            ),
            onPressed: () {
              final text = controller.text;
              Navigator.pop(ctx);
              _createNewAlbum(text);
            },
            child: const Text('Crear',
                style: TextStyle(fontWeight: FontWeight.bold)),
          ),
        ],
      ),
    ).then((_) => controller.dispose());
  }

  // ==========================================================================
  // BUILD UI
  // ==========================================================================
  @override
  Widget build(BuildContext context) {
    if (!_hasPermission) {
      return _buildPermissionScreen();
    }

    final filtered = _filteredMedia;
    final current =
        filtered.isNotEmpty && _currentIndex < filtered.length
            ? filtered[_currentIndex]
            : null;
    final destAlbums = _destinationAlbums;

    return PopScope(
      canPop: !_isGridViewMode && _gridSelectedPaths.isEmpty,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        if (_gridSelectedPaths.isNotEmpty) {
          setState(() => _gridSelectedPaths.clear());
        } else if (_isGridViewMode) {
          setState(() => _isGridViewMode = false);
        }
      },
      child: Scaffold(
        backgroundColor: SortioColors.black,
        body: Stack(
          children: [
            SafeArea(
              bottom: false,
              child: Column(
                children: [
                  _buildTopBar(filtered.length, current),
                  if (_isGridViewMode)
                    _buildGridSubHeader()
                  else
                    _buildMetadataHeader(current),
                  Expanded(
                    child: _isGridViewMode
                        ? _GridMediaBrowser(
                            items: filtered,
                            selectedPaths: _gridSelectedPaths,
                            currentIndex: _currentIndex,
                            isFilterActive: _isFilterActive,
                            onTapItem: (idx) {
                              final item = filtered[idx];
                              if (_gridSelectedPaths.isNotEmpty) {
                                setState(() {
                                  if (_gridSelectedPaths.contains(item.path)) {
                                    _gridSelectedPaths.remove(item.path);
                                  } else {
                                    _gridSelectedPaths.add(item.path);
                                  }
                                });
                              } else {
                                setState(() {
                                  _currentIndex = idx;
                                  _isGridViewMode = false;
                                });
                              }
                            },
                            onSelectionChanged: (newSet) {
                              setState(() {
                                _gridSelectedPaths
                                  ..clear()
                                  ..addAll(newSet);
                              });
                            },
                            onClearFilter: () {
                              setState(() {
                                _selectedAlbumPaths = null;
                                _selectedDateFilter = const DateFilter.all();
                                _currentIndex = 0;
                                _clampCurrentIndex();
                              });
                            },
                          )
                        : _MediaViewerArea(
                            items: filtered,
                            currentIndex: _currentIndex,
                            isMuted: _isMuted,
                            canUndo: _undoStack.isNotEmpty,
                            isFilterActive: _isFilterActive,
                            onPageChanged: (idx) =>
                                setState(() => _currentIndex = idx),
                            onUndo: _undoLastAction,
                            onToggleMute: () =>
                                setState(() => _isMuted = !_isMuted),
                            onShare: (item) =>
                                Share.shareXFiles([XFile(item.path)]),
                            onClearFilter: () {
                              setState(() {
                                _selectedAlbumPaths = null;
                                _selectedDateFilter = const DateFilter.all();
                                _currentIndex = 0;
                                _clampCurrentIndex();
                              });
                            },
                          ),
                  ),
                  _buildMoveToAlbumPanel(destAlbums),
                ],
              ),
            ),
            if (_isLoading)
              Container(
                color: Colors.black54,
                child: const Center(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      CircularProgressIndicator(color: SortioColors.yellow),
                      SizedBox(height: 12),
                      Text(
                        'Escaneando almacenamiento interno y SD...',
                        style: TextStyle(color: SortioColors.white, fontSize: 13),
                      ),
                    ],
                  ),
                ),
              ),
            if (_statusMessage != null)
              Positioned(
                top: MediaQuery.of(context).padding.top + 78,
                left: 24,
                right: 24,
                child: Center(
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 16,
                      vertical: 8,
                    ),
                    decoration: BoxDecoration(
                      color: SortioColors.cardElevated,
                      borderRadius: BorderRadius.circular(20),
                      border: Border.all(color: SortioColors.border),
                    ),
                    child: Text(
                      _statusMessage!,
                      style: const TextStyle(
                        color: SortioColors.white,
                        fontSize: 12.5,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildPermissionScreen() {
    return Scaffold(
      backgroundColor: SortioColors.black,
      body: SafeArea(
        child: Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  width: 88,
                  height: 88,
                  decoration: BoxDecoration(
                    color: SortioColors.card,
                    shape: BoxShape.circle,
                    border: Border.all(color: SortioColors.border),
                  ),
                  child: const Icon(
                    Icons.folder_open_rounded,
                    color: SortioColors.yellow,
                    size: 40,
                  ),
                ),
                const SizedBox(height: 24),
                const Text(
                  'Sortio',
                  style: TextStyle(
                    color: SortioColors.white,
                    fontSize: 28,
                    fontWeight: FontWeight.bold,
                  ),
                ),
                const SizedBox(height: 12),
                const Text(
                  'Acceso a todos los archivos requerido',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    color: SortioColors.white,
                    fontSize: 16,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 10),
                const Text(
                  'Sortio necesita permiso MANAGE_EXTERNAL_STORAGE para leer y mover fotos y videos entre carpetas de memoria interna y tarjeta SD sin pedir confirmación por cada archivo.',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    color: SortioColors.textSecondary,
                    fontSize: 13.5,
                    height: 1.4,
                  ),
                ),
                const SizedBox(height: 28),
                SizedBox(
                  width: double.infinity,
                  height: 52,
                  child: ElevatedButton(
                    style: ElevatedButton.styleFrom(
                      backgroundColor: SortioColors.yellow,
                      foregroundColor: SortioColors.black,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(14),
                      ),
                    ),
                    onPressed: _requestStoragePermission,
                    child: const Text(
                      'Conceder acceso',
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildTopBar(int totalCount, MediaItem? current) {
    final displayPos = totalCount == 0 ? 0 : _currentIndex + 1;
    final canTrash = (_isGridViewMode && _gridSelectedPaths.isNotEmpty) ||
        (!_isGridViewMode && current != null);

    return Padding(
      padding: const EdgeInsets.fromLTRB(14, 4, 4, 0),
      child: Row(
        children: [
          Expanded(
            child: Row(
              children: [
                const Text(
                  'Sortio',
                  style: TextStyle(
                    color: SortioColors.white,
                    fontSize: 18,
                    fontWeight: FontWeight.bold,
                  ),
                ),
                const SizedBox(width: 6),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 6,
                    vertical: 2,
                  ),
                  decoration: BoxDecoration(
                    color: SortioColors.card,
                    borderRadius: BorderRadius.circular(6),
                    border: Border.all(color: SortioColors.border),
                  ),
                  child: const Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        Icons.all_inclusive,
                        color: SortioColors.yellow,
                        size: 11,
                      ),
                      SizedBox(width: 3),
                      Text(
                        'Pro',
                        style: TextStyle(
                          color: SortioColors.textSecondary,
                          fontSize: 10,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          Text(
            '$displayPos / $totalCount',
            style: const TextStyle(
              color: SortioColors.white,
              fontSize: 15,
              fontWeight: FontWeight.w600,
              fontFeatures: [FontFeature.tabularFigures()],
            ),
          ),
          Expanded(
            child: Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                IconButton(
                  onPressed: totalCount > 0 || _isGridViewMode
                      ? () {
                          setState(() {
                            _isGridViewMode = !_isGridViewMode;
                            if (!_isGridViewMode) {
                              _gridSelectedPaths.clear();
                            }
                          });
                        }
                      : null,
                  icon: Icon(
                    Icons.grid_view_rounded,
                    color: _isGridViewMode
                        ? SortioColors.yellow
                        : totalCount > 0
                            ? SortioColors.white
                            : const Color(0xFF48484A),
                    size: 21,
                  ),
                ),
                IconButton(
                  onPressed: _openFilterSheet,
                  icon: Icon(
                    _isFilterActive
                        ? Icons.filter_alt
                        : Icons.filter_alt_outlined,
                    color: _isFilterActive
                        ? SortioColors.yellow
                        : SortioColors.white,
                    size: 22,
                  ),
                ),
                IconButton(
                  onPressed: canTrash ? _deleteSelectionOrCurrent : null,
                  icon: Icon(
                    Icons.delete_outline,
                    color: canTrash
                        ? SortioColors.white
                        : const Color(0xFF48484A),
                    size: 22,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildGridSubHeader() {
    final selCount = _gridSelectedPaths.length;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          if (selCount == 0)
            const Text(
              'Tap to open  ·  Hold and drag to select',
              style: TextStyle(
                color: SortioColors.textSecondary,
                fontSize: 12.5,
              ),
            )
          else ...[
            Text(
              '$selCount selected',
              style: const TextStyle(
                color: SortioColors.yellow,
                fontSize: 13,
                fontWeight: FontWeight.w600,
              ),
            ),
            const SizedBox(width: 12),
            GestureDetector(
              onTap: () => setState(() => _gridSelectedPaths.clear()),
              child: const Text(
                'Clear',
                style: TextStyle(
                  color: SortioColors.textSecondary,
                  fontSize: 12.5,
                  decoration: TextDecoration.underline,
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildMetadataHeader(MediaItem? current) {
    if (current == null) return const SizedBox(height: 16);
    final d = current.modified;
    final formatted =
        '${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}  '
        '${d.hour.toString().padLeft(2, '0')}:${d.minute.toString().padLeft(2, '0')}';
    final sdPrefix = current.isOnSdCard ? 'SD · ' : '';

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
      child: Text(
        '$formatted  –  $sdPrefix${current.albumName}',
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: const TextStyle(
          color: Color(0xFFC7C7CC),
          fontSize: 12.5,
          fontFeatures: [FontFeature.tabularFigures()],
        ),
      ),
    );
  }

  Widget _buildMoveToAlbumPanel(List<AlbumFolder> destAlbums) {
    final rowCount = _isGridExpanded ? 3 : 2;
    final gridHeight = _isGridExpanded ? 232.0 : 156.0;

    final String panelTitle;
    if (_isGridViewMode && _gridSelectedPaths.isNotEmpty) {
      panelTitle = 'Move ${_gridSelectedPaths.length} to album';
    } else if (_isGridViewMode) {
      panelTitle = 'Select, then tap an album';
    } else {
      panelTitle = 'Move To Album';
    }

    return Container(
      color: SortioColors.surface,
      padding: EdgeInsets.only(bottom: MediaQuery.of(context).padding.bottom),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Divider(height: 1, color: SortioColors.borderSubtle),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
            child: Stack(
              alignment: Alignment.center,
              children: [
                Row(
                  children: [
                    IconButton(
                      onPressed: _openAlbumSettingsSheet,
                      icon: const Icon(
                        Icons.settings_outlined,
                        color: SortioColors.white,
                        size: 21,
                      ),
                    ),
                    IconButton(
                      onPressed: _openCreateAlbumDialog,
                      icon: const Icon(
                        Icons.create_new_folder_outlined,
                        color: SortioColors.white,
                        size: 21,
                      ),
                    ),
                    PopupMenuButton<String>(
                      color: SortioColors.cardElevated,
                      icon: const Icon(
                        Icons.cleaning_services_outlined,
                        color: SortioColors.white,
                        size: 20,
                      ),
                      onSelected: (val) async {
                        if (val == 'rescan') {
                          await _scanStorage();
                        } else {
                          final nextOrder = SortOrder.values
                              .firstWhere((e) => e.name == val);
                          setState(() {
                            _sortOrder = nextOrder;
                            _currentIndex = 0;
                            _clampCurrentIndex();
                          });
                          await _savePreferences();
                        }
                      },
                      itemBuilder: (_) => [
                        ...SortOrder.values.map(
                          (o) => PopupMenuItem(
                            value: o.name,
                            child: Text(
                              o.label,
                              style: TextStyle(
                                color: o == _sortOrder
                                    ? SortioColors.yellow
                                    : SortioColors.white,
                                fontWeight: o == _sortOrder
                                    ? FontWeight.bold
                                    : FontWeight.normal,
                              ),
                            ),
                          ),
                        ),
                        const PopupMenuDivider(),
                        const PopupMenuItem(
                          value: 'rescan',
                          child: Text(
                            'Reescanear carpetas (Interna y SD)',
                            style: TextStyle(color: SortioColors.white),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
                InkWell(
                  borderRadius: BorderRadius.circular(8),
                  onTap: () =>
                      setState(() => _isGridExpanded = !_isGridExpanded),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 8,
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          panelTitle,
                          style: TextStyle(
                            color: _gridSelectedPaths.isNotEmpty
                                ? SortioColors.yellow
                                : SortioColors.white,
                            fontSize: 13.5,
                            fontWeight: FontWeight.w500,
                          ),
                        ),
                        const SizedBox(width: 4),
                        Icon(
                          _isGridExpanded
                              ? Icons.keyboard_arrow_up
                              : Icons.keyboard_arrow_down,
                          color: SortioColors.textSecondary,
                          size: 18,
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
          if (destAlbums.isEmpty)
            const SizedBox(
              height: 120,
              child: Center(
                child: Padding(
                  padding: EdgeInsets.all(16),
                  child: Text(
                    'Todos los álbumes están ocultos. Toca el engranaje para mostrarlos.',
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      color: SortioColors.textSecondary,
                      fontSize: 13,
                    ),
                  ),
                ),
              ),
            )
          else
            SizedBox(
              height: gridHeight,
              child: GridView.builder(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 4,
                ),
                gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                  crossAxisCount: rowCount,
                  mainAxisSpacing: 7,
                  crossAxisSpacing: 7,
                  childAspectRatio: 0.72,
                ),
                itemCount: destAlbums.length,
                itemBuilder: (_, idx) {
                  final album = destAlbums[idx];
                  final isPinned = _pinnedAlbums.contains(album.path);
                  return _AlbumDestinationCard(
                    album: album,
                    isPinned: isPinned,
                    onTap: () => _handleAlbumTap(album),
                  );
                },
              ),
            ),
        ],
      ),
    );
  }

  static String _basename(String path) {
    final clean = path.endsWith('/') ? path.substring(0, path.length - 1) : path;
    final idx = clean.lastIndexOf('/');
    return idx >= 0 ? clean.substring(idx + 1) : clean;
  }

  static String _extension(String path) {
    final name = _basename(path);
    final idx = name.lastIndexOf('.');
    return idx >= 0 ? name.substring(idx + 1).toLowerCase() : '';
  }
}

// ============================================================================
// 3-COLUMN THUMBNAIL GRID VIEW (TAP TO OPEN, LONG-PRESS + DRAG TO SELECT)
// ============================================================================
class _GridMediaBrowser extends StatefulWidget {
  final List<MediaItem> items;
  final Set<String> selectedPaths;
  final int currentIndex;
  final bool isFilterActive;
  final ValueChanged<int> onTapItem;
  final ValueChanged<Set<String>> onSelectionChanged;
  final VoidCallback onClearFilter;

  const _GridMediaBrowser({
    required this.items,
    required this.selectedPaths,
    required this.currentIndex,
    required this.isFilterActive,
    required this.onTapItem,
    required this.onSelectionChanged,
    required this.onClearFilter,
  });

  @override
  State<_GridMediaBrowser> createState() => _GridMediaBrowserState();
}

class _GridMediaBrowserState extends State<_GridMediaBrowser> {
  final ScrollController _scrollController = ScrollController();
  int? _dragAnchorIdx;
  Set<String> _dragBaseSelection = {};

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  int? _hitTestIndex(Offset localPos, double gridWidth) {
    if (widget.items.isEmpty || gridWidth <= 0) return null;
    const double spacing = 2.0;
    final double cellSize = (gridWidth - spacing * 2) / 3.0;
    final double step = cellSize + spacing;
    final double offset =
        _scrollController.hasClients ? _scrollController.offset : 0.0;

    final int col = (localPos.dx / step).floor().clamp(0, 2);
    final int row = ((localPos.dy + offset) / step).floor();
    if (row < 0) return null;
    final int idx = row * 3 + col;
    if (idx < 0 || idx >= widget.items.length) return null;
    return idx;
  }

  void _updateDragRange(Offset localPos, double gridWidth, double gridHeight) {
    final anchor = _dragAnchorIdx;
    if (anchor == null) return;

    if (_scrollController.hasClients) {
      if (localPos.dy < 48 && _scrollController.offset > 0) {
        _scrollController.jumpTo(
          (_scrollController.offset - 18).clamp(
            0.0,
            _scrollController.position.maxScrollExtent,
          ),
        );
      } else if (localPos.dy > gridHeight - 48) {
        _scrollController.jumpTo(
          (_scrollController.offset + 18).clamp(
            0.0,
            _scrollController.position.maxScrollExtent,
          ),
        );
      }
    }

    final curr = _hitTestIndex(localPos, gridWidth);
    if (curr == null) return;

    final start = math.min(anchor, curr);
    final end = math.max(anchor, curr);
    final updated = Set<String>.from(_dragBaseSelection);
    for (int i = start; i <= end; i++) {
      updated.add(widget.items[i].path);
    }
    widget.onSelectionChanged(updated);
  }

  @override
  Widget build(BuildContext context) {
    if (widget.items.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(
                Icons.photo_library_outlined,
                color: SortioColors.yellow,
                size: 46,
              ),
              const SizedBox(height: 14),
              Text(
                widget.isFilterActive
                    ? 'No hay archivos que coincidan con este filtro'
                    : 'No se encontraron fotos ni videos',
                textAlign: TextAlign.center,
                style: const TextStyle(
                  color: SortioColors.white,
                  fontSize: 16,
                  fontWeight: FontWeight.w600,
                ),
              ),
              if (widget.isFilterActive) ...[
                const SizedBox(height: 16),
                ElevatedButton(
                  style: ElevatedButton.styleFrom(
                    backgroundColor: SortioColors.yellow,
                    foregroundColor: SortioColors.black,
                  ),
                  onPressed: widget.onClearFilter,
                  child: const Text(
                    'Ver todos los álbumes',
                    style: TextStyle(fontWeight: FontWeight.bold),
                  ),
                ),
              ],
            ],
          ),
        ),
      );
    }

    return LayoutBuilder(
      builder: (context, constraints) {
        final gridWidth = constraints.maxWidth;
        final gridHeight = constraints.maxHeight;

        return GestureDetector(
          onLongPressStart: (details) {
            final idx = _hitTestIndex(details.localPosition, gridWidth);
            if (idx == null) return;
            HapticFeedback.selectionClick();
            _dragAnchorIdx = idx;
            _dragBaseSelection = Set<String>.from(widget.selectedPaths);
            final updated = Set<String>.from(_dragBaseSelection)
              ..add(widget.items[idx].path);
            widget.onSelectionChanged(updated);
          },
          onLongPressMoveUpdate: (details) {
            _updateDragRange(details.localPosition, gridWidth, gridHeight);
          },
          onLongPressEnd: (_) {
            _dragAnchorIdx = null;
            _dragBaseSelection = {};
          },
          child: GridView.builder(
            controller: _scrollController,
            padding: EdgeInsets.zero,
            gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: 3,
              crossAxisSpacing: 2,
              mainAxisSpacing: 2,
              childAspectRatio: 1.0,
            ),
            itemCount: widget.items.length,
            itemBuilder: (_, idx) {
              final item = widget.items[idx];
              final isSelected = widget.selectedPaths.contains(item.path);
              final isCurrent =
                  widget.selectedPaths.isEmpty && idx == widget.currentIndex;

              return GestureDetector(
                onTap: () => widget.onTapItem(idx),
                child: _GridMediaTile(
                  item: item,
                  isSelected: isSelected,
                  isCurrent: isCurrent,
                  selectionModeActive: widget.selectedPaths.isNotEmpty,
                ),
              );
            },
          ),
        );
      },
    );
  }
}

class _GridMediaTile extends StatelessWidget {
  final MediaItem item;
  final bool isSelected;
  final bool isCurrent;
  final bool selectionModeActive;

  const _GridMediaTile({
    required this.item,
    required this.isSelected,
    required this.isCurrent,
    required this.selectionModeActive,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      color: SortioColors.card,
      child: Stack(
        fit: StackFit.expand,
        children: [
          if (item.type == MediaType.image)
            Image.file(
              File(item.path),
              cacheWidth: 280,
              fit: BoxFit.cover,
              errorBuilder: (_, __, ___) => const Icon(
                Icons.broken_image_outlined,
                color: SortioColors.textMuted,
              ),
            )
          else
            _AsyncVideoThumbnail(videoPath: item.path),

          if (isSelected)
            Container(
              decoration: BoxDecoration(
                color: const Color(0x44000000),
                border: Border.all(color: SortioColors.yellow, width: 2.5),
              ),
            )
          else if (isCurrent)
            Container(
              decoration: BoxDecoration(
                border: Border.all(color: const Color(0xAAFFD600), width: 1.5),
              ),
            ),

          if (item.type == MediaType.video)
            Positioned(
              left: 0,
              right: 0,
              bottom: 0,
              child: Container(
                padding: const EdgeInsets.fromLTRB(5, 14, 5, 4),
                decoration: const BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [Colors.transparent, Color(0xB8000000)],
                  ),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Icon(
                      Icons.play_arrow,
                      color: SortioColors.white,
                      size: 14,
                    ),
                    const SizedBox(width: 2),
                    Text(
                      _formatVideoDuration(item.durationSeconds),
                      style: const TextStyle(
                        color: SortioColors.white,
                        fontSize: 11.5,
                        fontWeight: FontWeight.w600,
                        fontFeatures: [FontFeature.tabularFigures()],
                        shadows: [
                          Shadow(color: Colors.black, blurRadius: 4),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),

          if (selectionModeActive)
            Positioned(
              top: 6,
              right: 6,
              child: Container(
                width: 22,
                height: 22,
                decoration: BoxDecoration(
                  color: isSelected
                      ? SortioColors.yellow
                      : const Color(0x66000000),
                  shape: BoxShape.circle,
                  border: Border.all(
                    color: isSelected ? SortioColors.yellow : SortioColors.white,
                    width: 1.6,
                  ),
                ),
                child: isSelected
                    ? const Icon(
                        Icons.check,
                        color: SortioColors.black,
                        size: 14,
                      )
                    : null,
              ),
            ),
        ],
      ),
    );
  }

  String _formatVideoDuration(int? totalSeconds) {
    if (totalSeconds == null || totalSeconds <= 0) return 'Video';
    final minutes = totalSeconds ~/ 60;
    final seconds = totalSeconds % 60;
    return '$minutes:${seconds.toString().padLeft(2, '0')}';
  }
}

class _AsyncVideoThumbnail extends StatefulWidget {
  final String videoPath;
  final double fallbackIconSize;

  const _AsyncVideoThumbnail({
    required this.videoPath,
    this.fallbackIconSize = 26,
  });

  @override
  State<_AsyncVideoThumbnail> createState() => _AsyncVideoThumbnailState();
}

class _AsyncVideoThumbnailState extends State<_AsyncVideoThumbnail> {
  Uint8List? _bytes;

  @override
  void initState() {
    super.initState();
    _loadThumb();
  }

  @override
  void didUpdateWidget(covariant _AsyncVideoThumbnail oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.videoPath != widget.videoPath) {
      _loadThumb();
    }
  }

  Future<void> _loadThumb() async {
    final cached = VideoThumbCache.getCached(widget.videoPath);
    if (cached != null) {
      if (mounted) setState(() => _bytes = cached);
      return;
    }
    _bytes = null;
    final loaded = await VideoThumbCache.load(widget.videoPath);
    if (mounted && loaded != null) {
      setState(() => _bytes = loaded);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_bytes != null) {
      return Image.memory(
        _bytes!,
        fit: BoxFit.cover,
        gaplessPlayback: true,
      );
    }
    return Container(
      color: SortioColors.cardElevated,
      child: Center(
        child: Icon(
          Icons.videocam_rounded,
          color: SortioColors.textMuted,
          size: widget.fallbackIconSize,
        ),
      ),
    );
  }
}

// ============================================================================
// ALBUM CARD WIDGET (BOTTOM MOVE TO ALBUM GRID)
// ============================================================================
class _AlbumDestinationCard extends StatelessWidget {
  final AlbumFolder album;
  final bool isPinned;
  final VoidCallback onTap;

  const _AlbumDestinationCard({
    required this.album,
    required this.isPinned,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return Material(
      color: SortioColors.card,
      borderRadius: BorderRadius.circular(10),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(10),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 6),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(10),
            border: Border.all(
              color:
                  isPinned ? const Color(0x66FFD600) : SortioColors.border,
            ),
          ),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  if (isPinned)
                    const Padding(
                      padding: EdgeInsets.only(right: 2),
                      child: Icon(
                        Icons.push_pin,
                        color: SortioColors.yellow,
                        size: 10,
                      ),
                    ),
                  if (album.isOnSdCard)
                    const Padding(
                      padding: EdgeInsets.only(right: 2),
                      child: Icon(
                        Icons.sd_storage_outlined,
                        color: SortioColors.textSecondary,
                        size: 10,
                      ),
                    ),
                  Flexible(
                    child: Text(
                      album.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      textAlign: TextAlign.center,
                      style: const TextStyle(
                        color: SortioColors.white,
                        fontSize: 11.5,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ),
                ],
              ),
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  Text(
                    '${album.itemCount}',
                    style: const TextStyle(
                      color: SortioColors.white,
                      fontSize: 11.5,
                      fontFeatures: [FontFeature.tabularFigures()],
                    ),
                  ),
                  Container(
                    width: 34,
                    height: 34,
                    decoration: BoxDecoration(
                      color: SortioColors.cardElevated,
                      borderRadius: BorderRadius.circular(6),
                    ),
                    clipBehavior: Clip.antiAlias,
                    child: album.thumbnailPath == null
                        ? const Icon(
                            Icons.folder_outlined,
                            color: SortioColors.textMuted,
                            size: 18,
                          )
                        : album.thumbnailType == MediaType.video
                            ? _AsyncVideoThumbnail(
                                videoPath: album.thumbnailPath!,
                                fallbackIconSize: 16,
                              )
                            : Image.file(
                                File(album.thumbnailPath!),
                                cacheWidth: 120,
                                fit: BoxFit.cover,
                                errorBuilder: (_, __, ___) => const Icon(
                                  Icons.folder_outlined,
                                  color: SortioColors.textMuted,
                                  size: 18,
                                ),
                              ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

// ============================================================================
// MEDIA VIEWER + VIDEO PLAYER + UNDO/MUTE/TIMELINE
// ============================================================================
class _MediaViewerArea extends StatefulWidget {
  final List<MediaItem> items;
  final int currentIndex;
  final bool isMuted;
  final bool canUndo;
  final bool isFilterActive;
  final ValueChanged<int> onPageChanged;
  final VoidCallback onUndo;
  final VoidCallback onToggleMute;
  final ValueChanged<MediaItem> onShare;
  final VoidCallback onClearFilter;

  const _MediaViewerArea({
    required this.items,
    required this.currentIndex,
    required this.isMuted,
    required this.canUndo,
    required this.isFilterActive,
    required this.onPageChanged,
    required this.onUndo,
    required this.onToggleMute,
    required this.onShare,
    required this.onClearFilter,
  });

  @override
  State<_MediaViewerArea> createState() => _MediaViewerAreaState();
}

class _MediaViewerAreaState extends State<_MediaViewerArea> {
  late final PageController _pageController;
  VideoPlayerController? _videoController;
  String? _loadedVideoPath;
  bool _isScrubbing = false;
  double _scrubMs = 0;

  MediaItem? get _currentItem =>
      widget.items.isNotEmpty && widget.currentIndex < widget.items.length
          ? widget.items[widget.currentIndex]
          : null;

  @override
  void initState() {
    super.initState();
    final initial = widget.items.isEmpty
        ? 0
        : widget.currentIndex.clamp(0, widget.items.length - 1);
    _pageController = PageController(initialPage: initial);
    _syncVideoController();
  }

  @override
  void didUpdateWidget(covariant _MediaViewerArea oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_pageController.hasClients && widget.items.isNotEmpty) {
      final target = widget.currentIndex.clamp(0, widget.items.length - 1);
      final currentPage = _pageController.page?.round();
      if (currentPage != target) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && _pageController.hasClients && widget.items.isNotEmpty) {
            final clamped =
                widget.currentIndex.clamp(0, widget.items.length - 1);
            _pageController.jumpToPage(clamped);
          }
        });
      }
    }

    if (_currentItem?.path != _loadedVideoPath) {
      _syncVideoController();
    } else if (oldWidget.isMuted != widget.isMuted) {
      _videoController?.setVolume(widget.isMuted ? 0.0 : 1.0);
    }
  }

  @override
  void dispose() {
    _pageController.dispose();
    _disposeVideo();
    super.dispose();
  }

  void _disposeVideo() {
    _videoController?.removeListener(_onVideoTick);
    _videoController?.dispose();
    _videoController = null;
    _loadedVideoPath = null;
  }

  void _onVideoTick() {
    if (mounted && !_isScrubbing) {
      setState(() {});
    }
  }

  Future<void> _syncVideoController() async {
    final item = _currentItem;
    if (item == null || item.type != MediaType.video) {
      _disposeVideo();
      if (mounted) setState(() {});
      return;
    }

    _disposeVideo();
    _loadedVideoPath = item.path;
    final controller = VideoPlayerController.file(File(item.path));
    _videoController = controller;
    controller.addListener(_onVideoTick);

    try {
      await controller.initialize();
      if (!mounted || _loadedVideoPath != item.path) {
        await controller.dispose();
        return;
      }
      await controller.setLooping(true);
      await controller.setVolume(widget.isMuted ? 0.0 : 1.0);
      await controller.play();
      setState(() {});
    } catch (_) {
      if (mounted) setState(() {});
    }
  }

  @override
  Widget build(BuildContext context) {
    final current = _currentItem;
    final isVideo = current?.type == MediaType.video;
    final vc = _videoController;
    final isReady = isVideo && vc != null && vc.value.isInitialized;
    final durationMs =
        isReady ? vc.value.duration.inMilliseconds.toDouble() : 0.0;
    final positionMs = isReady
        ? (_isScrubbing ? _scrubMs : vc.value.position.inMilliseconds.toDouble())
        : 0.0;

    return Column(
      children: [
        Expanded(
          child: Stack(
            children: [
              if (widget.items.isEmpty)
                Center(
                  child: Padding(
                    padding: const EdgeInsets.all(32),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const Icon(
                          Icons.photo_library_outlined,
                          color: SortioColors.yellow,
                          size: 46,
                        ),
                        const SizedBox(height: 14),
                        Text(
                          widget.isFilterActive
                              ? '¡Todo ordenado en este filtro!'
                              : 'No se encontraron fotos ni videos',
                          textAlign: TextAlign.center,
                          style: const TextStyle(
                            color: SortioColors.white,
                            fontSize: 17,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        if (widget.isFilterActive) ...[
                          const SizedBox(height: 16),
                          ElevatedButton(
                            style: ElevatedButton.styleFrom(
                              backgroundColor: SortioColors.yellow,
                              foregroundColor: SortioColors.black,
                            ),
                            onPressed: widget.onClearFilter,
                            child: const Text(
                              'Ver todos los álbumes',
                              style: TextStyle(fontWeight: FontWeight.bold),
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                )
              else
                PageView.builder(
                  controller: _pageController,
                  itemCount: widget.items.length,
                  onPageChanged: widget.onPageChanged,
                  itemBuilder: (_, idx) {
                    final item = widget.items[idx];
                    if (item.type == MediaType.video &&
                        idx == widget.currentIndex) {
                      return GestureDetector(
                        onTap: () {
                          if (!isReady) return;
                          if (vc.value.isPlaying) {
                            vc.pause();
                          } else {
                            vc.play();
                          }
                          setState(() {});
                        },
                        child: Center(
                          child: isReady
                              ? Stack(
                                  alignment: Alignment.center,
                                  children: [
                                    AspectRatio(
                                      aspectRatio: vc.value.aspectRatio > 0
                                          ? vc.value.aspectRatio
                                          : 1.0,
                                      child: VideoPlayer(vc),
                                    ),
                                    if (!vc.value.isPlaying)
                                      Container(
                                        width: 58,
                                        height: 58,
                                        decoration: const BoxDecoration(
                                          color: Color(0x99000000),
                                          shape: BoxShape.circle,
                                        ),
                                        child: const Icon(
                                          Icons.play_arrow,
                                          color: SortioColors.white,
                                          size: 34,
                                        ),
                                      ),
                                  ],
                                )
                              : const CircularProgressIndicator(
                                  color: SortioColors.yellow,
                                ),
                        ),
                      );
                    }

                    if (item.type == MediaType.video) {
                      return _AsyncVideoThumbnail(
                        videoPath: item.path,
                        fallbackIconSize: 54,
                      );
                    }

                    return InteractiveViewer(
                      minScale: 1.0,
                      maxScale: 4.0,
                      child: Center(
                        child: Image.file(
                          File(item.path),
                          fit: BoxFit.contain,
                          errorBuilder: (_, __, ___) => const Icon(
                            Icons.broken_image_outlined,
                            color: SortioColors.textMuted,
                            size: 48,
                          ),
                        ),
                      ),
                    );
                  },
                ),
              if (current != null)
                Positioned(
                  left: 14,
                  bottom: 10,
                  child: GestureDetector(
                    onTap: () => widget.onShare(current),
                    child: Container(
                      width: 42,
                      height: 42,
                      decoration: BoxDecoration(
                        color: const Color(0x99121214),
                        shape: BoxShape.circle,
                        border: Border.all(color: const Color(0x44FFFFFF)),
                      ),
                      child: const Icon(
                        Icons.share_outlined,
                        color: SortioColors.white,
                        size: 20,
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              GestureDetector(
                onTap: widget.canUndo ? widget.onUndo : null,
                child: Container(
                  width: 48,
                  height: 48,
                  decoration: BoxDecoration(
                    color: widget.canUndo
                        ? SortioColors.card
                        : const Color(0xFF101012),
                    shape: BoxShape.circle,
                    border: Border.all(
                      color: widget.canUndo
                          ? SortioColors.border
                          : const Color(0xFF1E1E22),
                    ),
                  ),
                  child: Icon(
                    Icons.undo,
                    color: widget.canUndo
                        ? SortioColors.white
                        : SortioColors.textMuted,
                    size: 22,
                  ),
                ),
              ),
              if (isVideo)
                GestureDetector(
                  onTap: widget.onToggleMute,
                  child: Container(
                    width: 48,
                    height: 48,
                    decoration: BoxDecoration(
                      color: SortioColors.card,
                      shape: BoxShape.circle,
                      border: Border.all(color: SortioColors.border),
                    ),
                    child: Icon(
                      widget.isMuted ? Icons.volume_off : Icons.volume_up,
                      color: SortioColors.white,
                      size: 22,
                    ),
                  ),
                )
              else
                const SizedBox(width: 48, height: 48),
            ],
          ),
        ),
        if (isVideo)
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 0, 14, 8),
            child: Column(
              children: [
                SliderTheme(
                  data: SliderTheme.of(context).copyWith(
                    trackHeight: 3,
                    thumbShape: const RoundSliderThumbShape(
                      enabledThumbRadius: 5,
                    ),
                    overlayShape: const RoundSliderOverlayShape(
                      overlayRadius: 12,
                    ),
                    activeTrackColor: SortioColors.white,
                    inactiveTrackColor: const Color(0xFF3A3A3C),
                    thumbColor: SortioColors.white,
                  ),
                  child: Slider(
                    value: durationMs > 0
                        ? positionMs.clamp(0.0, durationMs)
                        : 0.0,
                    min: 0.0,
                    max: durationMs > 0 ? durationMs : 1.0,
                    onChanged: (val) {
                      setState(() {
                        _isScrubbing = true;
                        _scrubMs = val;
                      });
                    },
                    onChangeEnd: (val) async {
                      await vc?.seekTo(Duration(milliseconds: val.toInt()));
                      setState(() => _isScrubbing = false);
                    },
                  ),
                ),
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Text(
                      _formatMs(positionMs.toInt()),
                      style: const TextStyle(
                        color: SortioColors.textSecondary,
                        fontSize: 12,
                        fontFeatures: [FontFeature.tabularFigures()],
                      ),
                    ),
                    Text(
                      _formatMs(durationMs.toInt()),
                      style: const TextStyle(
                        color: SortioColors.textSecondary,
                        fontSize: 12,
                        fontFeatures: [FontFeature.tabularFigures()],
                      ),
                    ),
                  ],
                ),
              ],
            ),
          )
        else
          const SizedBox(height: 6),
      ],
    );
  }

  String _formatMs(int ms) {
    final secs = (ms ~/ 1000).clamp(0, 359999);
    final m = (secs ~/ 60).toString().padLeft(2, '0');
    final s = (secs % 60).toString().padLeft(2, '0');
    return '$m:$s';
  }
}

// ============================================================================
// FILTER MODAL BOTTOM SHEET (MULTI-SELECT ALBUMS + DATE)
// ============================================================================
class _FilterBottomSheet extends StatefulWidget {
  final List<AlbumFolder> albums;
  final List<String> availableMonths;
  final Set<String>? initialSelectedAlbumPaths;
  final DateFilter initialDateFilter;
  final int Function(Set<String>? albumPaths, DateFilter dateFilter) countMatcher;
  final void Function(Set<String>? albumPaths, DateFilter dateFilter) onApply;

  const _FilterBottomSheet({
    required this.albums,
    required this.availableMonths,
    required this.initialSelectedAlbumPaths,
    required this.initialDateFilter,
    required this.countMatcher,
    required this.onApply,
  });

  @override
  State<_FilterBottomSheet> createState() => _FilterBottomSheetState();
}

class _FilterBottomSheetState extends State<_FilterBottomSheet> {
  bool _isAlbumsTab = true;
  late Set<String> _draftAlbumPaths;
  late DateFilter _draftDateFilter;

  @override
  void initState() {
    super.initState();
    if (widget.initialSelectedAlbumPaths == null) {
      _draftAlbumPaths = widget.albums.map((a) => a.path).toSet();
    } else {
      _draftAlbumPaths = Set<String>.from(widget.initialSelectedAlbumPaths!);
    }
    _draftDateFilter = widget.initialDateFilter;
  }

  bool get _allAlbumsSelected =>
      widget.albums.isNotEmpty &&
      _draftAlbumPaths.length == widget.albums.length;

  Set<String>? get _normalizedSelection =>
      _allAlbumsSelected ? null : _draftAlbumPaths;

  String get _albumsChipValue {
    if (_draftAlbumPaths.isEmpty) return 'None';
    if (_allAlbumsSelected) return 'All';
    if (_draftAlbumPaths.length == 1) {
      final path = _draftAlbumPaths.first;
      final match = widget.albums.cast<AlbumFolder?>().firstWhere(
            (a) => a!.path == path,
            orElse: () => null,
          );
      return match?.name ?? '1 selected';
    }
    return '${_draftAlbumPaths.length} selected';
  }

  @override
  Widget build(BuildContext context) {
    final matchingCount =
        widget.countMatcher(_normalizedSelection, _draftDateFilter);
    final dateOptions = <DateFilter>[
      const DateFilter.all(),
      const DateFilter.today(),
      const DateFilter.last7Days(),
      const DateFilter.last30Days(),
      ...widget.availableMonths.map(DateFilter.month),
    ];

    final bool hasMatches = _draftAlbumPaths.isNotEmpty && matchingCount > 0;

    return Container(
      padding: EdgeInsets.fromLTRB(
        16,
        10,
        16,
        16 + MediaQuery.of(context).padding.bottom,
      ),
      decoration: const BoxDecoration(
        color: SortioColors.sheet,
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Center(
            child: Container(
              width: 38,
              height: 4,
              decoration: BoxDecoration(
                color: const Color(0xFF3A3A3C),
                borderRadius: BorderRadius.circular(2),
              ),
            ),
          ),
          const SizedBox(height: 12),
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              const Row(
                children: [
                  Icon(Icons.filter_alt, color: SortioColors.yellow, size: 22),
                  SizedBox(width: 8),
                  Text(
                    'Filter',
                    style: TextStyle(
                      color: SortioColors.white,
                      fontSize: 20,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ],
              ),
              GestureDetector(
                onTap: () {
                  setState(() {
                    _draftAlbumPaths.clear();
                    _draftDateFilter = const DateFilter.all();
                  });
                },
                child: const Padding(
                  padding: EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                  child: Text(
                    'Clear',
                    style: TextStyle(
                      color: SortioColors.yellow,
                      fontSize: 15,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          const Text(
            'Sort only the albums and dates you pick.',
            style: TextStyle(color: SortioColors.textSecondary, fontSize: 13),
          ),
          const SizedBox(height: 14),
          Row(
            children: [
              Expanded(
                child: _SelectorTabCard(
                  icon: Icons.photo_library_outlined,
                  label: 'Albums',
                  value: _albumsChipValue,
                  selected: _isAlbumsTab,
                  highlightValue: !_allAlbumsSelected,
                  onTap: () => setState(() => _isAlbumsTab = true),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: _SelectorTabCard(
                  icon: Icons.calendar_today_outlined,
                  label: 'Date',
                  value: _draftDateFilter.label,
                  selected: !_isAlbumsTab,
                  highlightValue: _draftDateFilter != const DateFilter.all(),
                  onTap: () => setState(() => _isAlbumsTab = false),
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          ConstrainedBox(
            constraints: BoxConstraints(
              minHeight: 220,
              maxHeight: MediaQuery.of(context).size.height * 0.44,
            ),
            child: ListView.separated(
              shrinkWrap: true,
              itemCount:
                  _isAlbumsTab ? widget.albums.length + 1 : dateOptions.length,
              separatorBuilder: (_, __) => const SizedBox(height: 8),
              itemBuilder: (_, idx) {
                if (_isAlbumsTab) {
                  if (idx == 0) {
                    return _FilterOptionTile(
                      title: 'All albums',
                      count: widget.countMatcher(null, _draftDateFilter),
                      selected: _allAlbumsSelected,
                      onTap: () {
                        setState(() {
                          if (_allAlbumsSelected) {
                            _draftAlbumPaths.clear();
                          } else {
                            _draftAlbumPaths =
                                widget.albums.map((a) => a.path).toSet();
                          }
                        });
                      },
                    );
                  }
                  final album = widget.albums[idx - 1];
                  final isChecked = _draftAlbumPaths.contains(album.path);
                  return _FilterOptionTile(
                    title: album.isOnSdCard ? '${album.name} (SD)' : album.name,
                    count: widget.countMatcher({album.path}, _draftDateFilter),
                    selected: isChecked,
                    onTap: () {
                      setState(() {
                        if (isChecked) {
                          _draftAlbumPaths.remove(album.path);
                        } else {
                          _draftAlbumPaths.add(album.path);
                        }
                      });
                    },
                  );
                } else {
                  final dateOpt = dateOptions[idx];
                  return _FilterOptionTile(
                    title: dateOpt.label,
                    count:
                        widget.countMatcher(_normalizedSelection, dateOpt),
                    selected: _draftDateFilter == dateOpt,
                    onTap: () => setState(() => _draftDateFilter = dateOpt),
                  );
                }
              },
            ),
          ),
          const SizedBox(height: 14),
          SizedBox(
            width: double.infinity,
            height: 52,
            child: ElevatedButton(
              style: ElevatedButton.styleFrom(
                backgroundColor:
                    hasMatches ? SortioColors.yellow : const Color(0xFF262629),
                foregroundColor:
                    hasMatches ? SortioColors.black : SortioColors.textMuted,
                disabledBackgroundColor: const Color(0xFF262629),
                disabledForegroundColor: SortioColors.textMuted,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(14),
                ),
              ),
              onPressed: hasMatches
                  ? () => widget.onApply(_normalizedSelection, _draftDateFilter)
                  : null,
              child: Text(
                !hasMatches
                    ? 'No unsorted media match'
                    : (matchingCount == 1
                        ? 'Show 1 item'
                        : 'Show $matchingCount items'),
                style: const TextStyle(
                  fontSize: 15.5,
                  fontWeight: FontWeight.bold,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _SelectorTabCard extends StatelessWidget {
  final IconData icon;
  final String label;
  final String value;
  final bool selected;
  final bool highlightValue;
  final VoidCallback onTap;

  const _SelectorTabCard({
    required this.icon,
    required this.label,
    required this.value,
    required this.selected,
    required this.highlightValue,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        height: 48,
        padding: const EdgeInsets.symmetric(horizontal: 12),
        decoration: BoxDecoration(
          color: selected ? SortioColors.cardElevated : SortioColors.card,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(
            color: selected ? const Color(0xFF5A5A60) : SortioColors.border,
          ),
        ),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Row(
              children: [
                Icon(icon, color: SortioColors.white, size: 18),
                const SizedBox(width: 8),
                Text(
                  label,
                  style: const TextStyle(
                    color: SortioColors.white,
                    fontSize: 14,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ],
            ),
            const SizedBox(width: 6),
            Flexible(
              child: Text(
                value,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: highlightValue
                      ? SortioColors.yellow
                      : SortioColors.textSecondary,
                  fontSize: 13.5,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _FilterOptionTile extends StatelessWidget {
  final String title;
  final int count;
  final bool selected;
  final VoidCallback onTap;

  const _FilterOptionTile({
    required this.title,
    required this.count,
    required this.selected,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
        decoration: BoxDecoration(
          color: selected ? const Color(0xFF1F1D14) : SortioColors.card,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(
            color: selected ? const Color(0x66FFD600) : Colors.transparent,
          ),
        ),
        child: Row(
          children: [
            Container(
              width: 22,
              height: 22,
              decoration: BoxDecoration(
                color: selected ? SortioColors.yellow : Colors.transparent,
                shape: BoxShape.circle,
                border: Border.all(
                  color: selected ? SortioColors.yellow : SortioColors.textMuted,
                  width: 1.6,
                ),
              ),
              child: selected
                  ? const Icon(Icons.check, color: SortioColors.black, size: 14)
                  : null,
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Text(
                title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: SortioColors.white,
                  fontSize: 15,
                  fontWeight: selected ? FontWeight.w600 : FontWeight.normal,
                ),
              ),
            ),
            const SizedBox(width: 12),
            Text(
              '$count',
              style: TextStyle(
                color: selected
                    ? SortioColors.yellow
                    : SortioColors.textSecondary,
                fontSize: 14,
                fontWeight: selected ? FontWeight.w600 : FontWeight.normal,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// ============================================================================
// EXTRA FEATURE: MANAGE PINNED / HIDDEN ALBUMS & TRASH
// ============================================================================
class _AlbumSettingsSheet extends StatefulWidget {
  final List<AlbumFolder> albums;
  final Set<String> pinnedAlbums;
  final Set<String> hiddenAlbums;
  final Future<void> Function(String path) onTogglePin;
  final Future<void> Function(String path) onToggleHide;
  final Future<void> Function() onResetAll;
  final VoidCallback onCreateNewAlbum;
  final Future<void> Function() onPurgeTrash;

  const _AlbumSettingsSheet({
    required this.albums,
    required this.pinnedAlbums,
    required this.hiddenAlbums,
    required this.onTogglePin,
    required this.onToggleHide,
    required this.onResetAll,
    required this.onCreateNewAlbum,
    required this.onPurgeTrash,
  });

  @override
  State<_AlbumSettingsSheet> createState() => _AlbumSettingsSheetState();
}

class _AlbumSettingsSheetState extends State<_AlbumSettingsSheet> {
  String _query = '';

  @override
  Widget build(BuildContext context) {
    final filtered = widget.albums
        .where((a) => a.name.toLowerCase().contains(_query.trim().toLowerCase()))
        .toList()
      ..sort((a, b) {
        final pinCmp = (widget.pinnedAlbums.contains(b.path) ? 1 : 0)
            .compareTo(widget.pinnedAlbums.contains(a.path) ? 1 : 0);
        if (pinCmp != 0) return pinCmp;
        final hideCmp = (widget.hiddenAlbums.contains(a.path) ? 1 : 0)
            .compareTo(widget.hiddenAlbums.contains(b.path) ? 1 : 0);
        if (hideCmp != 0) return hideCmp;
        return b.itemCount.compareTo(a.itemCount);
      });

    return Container(
      padding: EdgeInsets.fromLTRB(
        16,
        10,
        16,
        16 + MediaQuery.of(context).padding.bottom,
      ),
      decoration: const BoxDecoration(
        color: SortioColors.sheet,
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 38,
            height: 4,
            decoration: BoxDecoration(
              color: const Color(0xFF3A3A3C),
              borderRadius: BorderRadius.circular(2),
            ),
          ),
          const SizedBox(height: 12),
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              const Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Gestionar álbumes',
                      style: TextStyle(
                        color: SortioColors.white,
                        fontSize: 20,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                    Text(
                      'Fija favoritos al inicio u oculta carpetas de destino.',
                      style: TextStyle(
                        color: SortioColors.textSecondary,
                        fontSize: 12.5,
                      ),
                    ),
                  ],
                ),
              ),
              TextButton(
                onPressed: widget.onResetAll,
                child: const Text(
                  'Mostrar todos',
                  style: TextStyle(color: SortioColors.yellow),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              Expanded(
                child: OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(
                    backgroundColor: SortioColors.card,
                    side: const BorderSide(color: SortioColors.border),
                    foregroundColor: SortioColors.white,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(12),
                    ),
                  ),
                  onPressed: widget.onCreateNewAlbum,
                  icon: const Icon(Icons.add, color: SortioColors.yellow, size: 18),
                  label: const Text('Nuevo álbum'),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(
                    backgroundColor: SortioColors.card,
                    side: const BorderSide(color: SortioColors.border),
                    foregroundColor: SortioColors.white,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(12),
                    ),
                  ),
                  onPressed: widget.onPurgeTrash,
                  icon: const Icon(
                    Icons.delete_sweep_outlined,
                    color: SortioColors.danger,
                    size: 18,
                  ),
                  label: const Text('Vaciar papelera'),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          TextField(
            style: const TextStyle(color: SortioColors.white),
            cursorColor: SortioColors.yellow,
            onChanged: (v) => setState(() => _query = v),
            decoration: InputDecoration(
              hintText: 'Buscar carpeta...',
              hintStyle: const TextStyle(color: SortioColors.textMuted),
              prefixIcon: const Icon(
                Icons.search,
                color: SortioColors.textSecondary,
              ),
              filled: true,
              fillColor: SortioColors.card,
              contentPadding: const EdgeInsets.symmetric(vertical: 10),
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(12),
                borderSide: const BorderSide(color: SortioColors.border),
              ),
              focusedBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(12),
                borderSide: const BorderSide(color: SortioColors.yellow),
              ),
            ),
          ),
          const SizedBox(height: 10),
          ConstrainedBox(
            constraints: BoxConstraints(
              minHeight: 200,
              maxHeight: MediaQuery.of(context).size.height * 0.42,
            ),
            child: ListView.separated(
              shrinkWrap: true,
              itemCount: filtered.length,
              separatorBuilder: (_, __) => const SizedBox(height: 8),
              itemBuilder: (_, idx) {
                final album = filtered[idx];
                final isPinned = widget.pinnedAlbums.contains(album.path);
                final isHidden = widget.hiddenAlbums.contains(album.path);

                return Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 8,
                  ),
                  decoration: BoxDecoration(
                    color: isHidden
                        ? const Color(0xFF141416)
                        : SortioColors.card,
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(
                      color: isPinned
                          ? const Color(0x66FFD600)
                          : Colors.transparent,
                    ),
                  ),
                  child: Row(
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              album.isOnSdCard
                                  ? '${album.name} (SD)'
                                  : album.name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                color: isHidden
                                    ? SortioColors.textMuted
                                    : SortioColors.white,
                                fontSize: 15,
                                fontWeight: FontWeight.w500,
                              ),
                            ),
                            Text(
                              '${album.itemCount} items',
                              style: const TextStyle(
                                color: SortioColors.textSecondary,
                                fontSize: 12,
                              ),
                            ),
                          ],
                        ),
                      ),
                      IconButton(
                        onPressed: isHidden
                            ? null
                            : () => widget.onTogglePin(album.path),
                        icon: Icon(
                          isPinned
                              ? Icons.push_pin
                              : Icons.push_pin_outlined,
                          color: isHidden
                              ? const Color(0xFF3A3A3C)
                              : isPinned
                                  ? SortioColors.yellow
                                  : SortioColors.textSecondary,
                        ),
                      ),
                      IconButton(
                        onPressed: () => widget.onToggleHide(album.path),
                        icon: Icon(
                          isHidden
                              ? Icons.visibility_off_outlined
                              : Icons.visibility_outlined,
                          color: isHidden
                              ? SortioColors.textMuted
                              : SortioColors.white,
                        ),
                      ),
                    ],
                  ),
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}
