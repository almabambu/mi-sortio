import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:permission_handler/permission_handler.dart';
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
        final ym =
            '${date.year}-${date.month.toString().padLeft(2, '0')}';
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

  const MediaItem({
    required this.path,
    required this.name,
    required this.albumPath,
    required this.albumName,
    required this.type,
    required this.modified,
    required this.sizeBytes,
  });

  MediaItem copyWith({
    String? path,
    String? name,
    String? albumPath,
    String? albumName,
  }) {
    return MediaItem(
      path: path ?? this.path,
      name: name ?? this.name,
      albumPath: albumPath ?? this.albumPath,
      albumName: albumName ?? this.albumName,
      type: type,
      modified: modified,
      sizeBytes: sizeBytes,
    );
  }
}

class AlbumFolder {
  final String name;
  final String path;
  final int itemCount;
  final String? thumbnailImagePath;
  final bool hasOnlyVideos;

  const AlbumFolder({
    required this.name,
    required this.path,
    required this.itemCount,
    required this.thumbnailImagePath,
    required this.hasOnlyVideos,
  });
}

class UndoRecord {
  final String currentFilePath;
  final String originalFilePath;
  final bool wasDeleted;
  final MediaType mediaType;
  final DateTime modified;
  final int sizeBytes;

  const UndoRecord({
    required this.currentFilePath,
    required this.originalFilePath,
    required this.wasDeleted,
    required this.mediaType,
    required this.modified,
    required this.sizeBytes,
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
  static const String _rootStoragePath = '/storage/emulated/0';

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

  List<MediaItem> _allMedia = [];
  List<AlbumFolder> _allAlbums = [];
  final List<UndoRecord> _undoStack = [];

  Set<String> _hiddenAlbums = {};
  Set<String> _pinnedAlbums = {};
  Set<String> _customAlbums = {};
  SortOrder _sortOrder = SortOrder.newest;

  String? _selectedAlbumPath;
  DateFilter _selectedDateFilter = const DateFilter.all();
  int _currentIndex = 0;

  String? _statusMessage;
  Timer? _statusTimer;
  late final PageController _pageController;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _pageController = PageController(initialPage: 0);
    _initApp();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _statusTimer?.cancel();
    _pageController.dispose();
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

  Future<void> _scanStorage() async {
    setState(() => _isLoading = true);
    try {
      final root = Directory(_rootStoragePath);
      final foundMedia = <MediaItem>[];

      if (await root.exists()) {
        await _walkDirectory(root, 0, foundMedia);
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
    } catch (e) {
      if (!mounted) return;
      setState(() => _isLoading = false);
      _showToast('Error al escanear almacenamiento: $e');
    }
  }

  Future<void> _walkDirectory(
    Directory dir,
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

    // Saltar carpetas con .nomedia
    if (depth > 0 &&
        entities.any((e) => _basename(e.path) == '.nomedia')) {
      return;
    }

    for (final entity in entities) {
      if (entity is Directory) {
        await _walkDirectory(entity, depth + 1, out);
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
          final albumName = parentPath == _rootStoragePath
              ? 'Internal Storage'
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
            ),
          );
        } catch (_) {
          // Ignorar archivos bloqueados
        }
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
      final latestImage = items.cast<MediaItem?>().firstWhere(
            (i) => i!.type == MediaType.image,
            orElse: () => null,
          );
      return AlbumFolder(
        name: entry.key == _rootStoragePath
            ? 'Internal Storage'
            : _basename(entry.key),
        path: entry.key,
        itemCount: items.length,
        thumbnailImagePath: latestImage?.path,
        hasOnlyVideos: items.isNotEmpty && latestImage == null,
      );
    }).toList();

    folders.sort((a, b) => b.itemCount.compareTo(a.itemCount));
    return folders;
  }

  List<MediaItem> get _filteredMedia {
    final list = _allMedia.where((item) {
      final matchAlbum =
          _selectedAlbumPath == null || item.albumPath == _selectedAlbumPath;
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
    final list = set.toList()..sort((a, b) => b.compareTo(a));
    return list;
  }

  bool get _isFilterActive =>
      _selectedAlbumPath != null ||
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
    if (_pageController.hasClients && len > 0) {
      _pageController.jumpToPage(_currentIndex);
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
  // CORE PHYSICAL FILE ACTIONS (MOVE, DELETE, UNDO, CREATE FOLDER)
  // ==========================================================================
  Future<File> _moveFilePhysically(File source, Directory targetDir) async {
    if (!await targetDir.exists()) {
      await targetDir.create(recursive: true);
    }
    final destFile = _resolveUniqueDestination(targetDir, _basename(source.path));
    try {
      return await source.rename(destFile.path);
    } on FileSystemException {
      final copied = await source.copy(destFile.path);
      if (await copied.length() == await source.length()) {
        await source.delete();
        return copied;
      } else {
        if (await copied.exists()) await copied.delete();
        throw Exception('Error verificando copia de archivo');
      }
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

  Future<void> _moveCurrentToAlbum(AlbumFolder target) async {
    if (_isMoving) return;
    final currentList = _filteredMedia;
    if (_currentIndex >= currentList.length) return;
    final item = currentList[_currentIndex];

    if (item.albumPath == target.path) {
      if (_currentIndex < currentList.length - 1) {
        setState(() => _currentIndex++);
        _pageController.jumpToPage(_currentIndex);
      }
      _showToast('Ya está en ${target.name}');
      return;
    }

    setState(() => _isMoving = true);
    try {
      final destFile = await _moveFilePhysically(
        File(item.path),
        Directory(target.path),
      );

      final record = UndoRecord(
        currentFilePath: destFile.path,
        originalFilePath: item.path,
        wasDeleted: false,
        mediaType: item.type,
        modified: item.modified,
        sizeBytes: item.sizeBytes,
      );

      final updatedItem = item.copyWith(
        path: destFile.path,
        name: _basename(destFile.path),
        albumPath: target.path,
        albumName: target.name,
      );

      final updatedAll = _allMedia
          .map((e) => e.path == item.path ? updatedItem : e)
          .toList();
      final updatedAlbums = _buildAlbumsFromMedia(updatedAll);

      setState(() {
        _allMedia = updatedAll;
        _allAlbums = updatedAlbums;
        _undoStack.add(record);
        if (_undoStack.length > 50) _undoStack.removeAt(0);
        if (_selectedAlbumPath == null) {
          _currentIndex++;
        }
        _clampCurrentIndex();
        _isMoving = false;
      });
      _showToast('Movido a ${target.name}');
    } catch (e) {
      setState(() => _isMoving = false);
      _showToast('No se pudo mover: $e');
    }
  }

  Future<void> _deleteCurrentMedia() async {
    if (_isMoving) return;
    final currentList = _filteredMedia;
    if (_currentIndex >= currentList.length) return;
    final item = currentList[_currentIndex];

    setState(() => _isMoving = true);
    try {
      final tempDir = await getTemporaryDirectory();
      final trashDir = Directory('${tempDir.path}/.SortioTrash');
      final trashedFile = await _moveFilePhysically(File(item.path), trashDir);

      final record = UndoRecord(
        currentFilePath: trashedFile.path,
        originalFilePath: item.path,
        wasDeleted: true,
        mediaType: item.type,
        modified: item.modified,
        sizeBytes: item.sizeBytes,
      );

      final updatedAll =
          _allMedia.where((e) => e.path != item.path).toList();
      final updatedAlbums = _buildAlbumsFromMedia(updatedAll);

      setState(() {
        _allMedia = updatedAll;
        _allAlbums = updatedAlbums;
        _undoStack.add(record);
        if (_undoStack.length > 50) _undoStack.removeAt(0);
        _clampCurrentIndex();
        _isMoving = false;
      });
      _showToast('Eliminado (toca Deshacer para restaurar)');
    } catch (e) {
      setState(() => _isMoving = false);
      _showToast('No se pudo eliminar: $e');
    }
  }

  Future<void> _undoLastAction() async {
    if (_isMoving || _undoStack.isEmpty) return;
    final record = _undoStack.removeLast();

    setState(() => _isMoving = true);
    try {
      final originalFile = File(record.originalFilePath);
      final originalDir = originalFile.parent;
      final restoredFile = await _moveFilePhysically(
        File(record.currentFilePath),
        originalDir,
      );

      final restoredItem = MediaItem(
        path: restoredFile.path,
        name: _basename(restoredFile.path),
        albumPath: originalDir.path,
        albumName: originalDir.path == _rootStoragePath
            ? 'Internal Storage'
            : _basename(originalDir.path),
        type: record.mediaType,
        modified: record.modified,
        sizeBytes: record.sizeBytes,
      );

      final baseList = record.wasDeleted
          ? [..._allMedia, restoredItem]
          : [
              ..._allMedia.where((e) => e.path != record.currentFilePath),
              restoredItem,
            ];
      final updatedAlbums = _buildAlbumsFromMedia(baseList);

      setState(() {
        _allMedia = baseList;
        _allAlbums = updatedAlbums;
        final idx =
            _filteredMedia.indexWhere((e) => e.path == restoredItem.path);
        _currentIndex = idx >= 0 ? idx : 0;
        _clampCurrentIndex();
        _isMoving = false;
      });
      _showToast('Restaurado a ${restoredItem.albumName}');
    } catch (e) {
      setState(() => _isMoving = false);
      _showToast('Error al deshacer: $e');
    }
  }

  Future<void> _createNewAlbum(String rawName) async {
    final sanitized =
        rawName.trim().replaceAll(RegExp(r'[/\\:*?"<>|]'), '_');
    if (sanitized.isEmpty) return;

    final dir = Directory('$_rootStoragePath/Pictures/$sanitized');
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
    _undoStack.removeWhere((r) => r.wasDeleted);
    setState(() {});
    _showToast(
      count > 0
          ? 'Papelera vaciada ($count archivos)'
          : 'La papelera ya está vacía',
    );
  }

  // ==========================================================================
  // MODALS (FILTER, ALBUM SETTINGS, GRID OVERVIEW, CREATE FOLDER)
  // ==========================================================================
  void _openFilterSheet() {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (ctx) => _FilterBottomSheet(
        albums: _allAlbums,
        availableMonths: _availableMonths,
        initialAlbumPath: _selectedAlbumPath,
        initialDateFilter: _selectedDateFilter,
        countMatcher: (albumPath, dateFilter) {
          return _allMedia.where((item) {
            final matchAlbum = albumPath == null || item.albumPath == albumPath;
            final matchDate = dateFilter.matches(item.modified);
            return matchAlbum && matchDate;
          }).length;
        },
        onApply: (albumPath, dateFilter) {
          setState(() {
            _selectedAlbumPath = albumPath;
            _selectedDateFilter = dateFilter;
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

  void _openGridOverviewSheet() {
    final items = _filteredMedia;
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (ctx) => Container(
        height: MediaQuery.of(context).size.height * 0.72,
        decoration: const BoxDecoration(
          color: SortioColors.sheet,
          borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
        ),
        child: Column(
          children: [
            const SizedBox(height: 10),
            Container(
              width: 38,
              height: 4,
              decoration: BoxDecoration(
                color: const Color(0xFF3A3A3C),
                borderRadius: BorderRadius.circular(2),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 14, 16, 10),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text(
                    _selectedAlbumPath == null
                        ? 'All albums'
                        : _basename(_selectedAlbumPath!),
                    style: const TextStyle(
                      color: SortioColors.white,
                      fontSize: 18,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                  Text(
                    '${items.length} items',
                    style: const TextStyle(
                      color: SortioColors.textSecondary,
                      fontSize: 13,
                    ),
                  ),
                ],
              ),
            ),
            Expanded(
              child: GridView.builder(
                padding: const EdgeInsets.fromLTRB(12, 0, 12, 20),
                gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                  crossAxisCount: 4,
                  crossAxisSpacing: 4,
                  mainAxisSpacing: 4,
                ),
                itemCount: items.length,
                itemBuilder: (_, idx) {
                  final item = items[idx];
                  final isCurrent = idx == _currentIndex;
                  return GestureDetector(
                    onTap: () {
                      setState(() => _currentIndex = idx);
                      _pageController.jumpToPage(idx);
                      Navigator.pop(ctx);
                    },
                    child: Container(
                      decoration: BoxDecoration(
                        color: SortioColors.cardElevated,
                        borderRadius: BorderRadius.circular(6),
                        border: isCurrent
                            ? Border.all(color: SortioColors.yellow, width: 2)
                            : null,
                      ),
                      clipBehavior: Clip.antiAlias,
                      child: Stack(
                        fit: StackFit.expand,
                        children: [
                          if (item.type == MediaType.image)
                            Image.file(
                              File(item.path),
                              cacheWidth: 180,
                              fit: BoxFit.cover,
                              errorBuilder: (_, __, ___) => const Icon(
                                Icons.broken_image_outlined,
                                color: SortioColors.textMuted,
                              ),
                            )
                          else
                            const Center(
                              child: Icon(
                                Icons.play_circle_fill,
                                color: SortioColors.white,
                                size: 30,
                              ),
                            ),
                        ],
                      ),
                    ),
                  );
                },
              ),
            ),
          ],
        ),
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
          style: TextStyle(color: SortioColors.white, fontWeight: FontWeight.bold),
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
            child: const Text('Crear', style: TextStyle(fontWeight: FontWeight.bold)),
          ),
        ],
      ),
    ).then((_) => controller.dispose());
  }

  // ==========================================================================
  // BUILD UI
  // ============================================================================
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

    return Scaffold(
      backgroundColor: SortioColors.black,
      body: Stack(
        children: [
          SafeArea(
            bottom: false,
            child: Column(
              children: [
                _buildTopBar(filtered.length, current),
                _buildMetadataHeader(current),
                Expanded(
                  child: _MediaViewerArea(
                    items: filtered,
                    currentIndex: _currentIndex,
                    pageController: _pageController,
                    isMuted: _isMuted,
                    canUndo: _undoStack.isNotEmpty,
                    isFilterActive: _isFilterActive,
                    onPageChanged: (idx) => setState(() => _currentIndex = idx),
                    onUndo: _undoLastAction,
                    onToggleMute: () => setState(() => _isMuted = !_isMuted),
                    onShare: (item) => Share.shareXFiles([XFile(item.path)]),
                    onClearFilter: () {
                      setState(() {
                        _selectedAlbumPath = null;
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
                      'Escaneando carpetas...',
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
                  'Sortio necesita permiso MANAGE_EXTERNAL_STORAGE para leer y mover fotos y videos entre carpetas reales al instante sin pedir confirmación por cada archivo.',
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
                  onPressed: totalCount > 0 ? _openGridOverviewSheet : null,
                  icon: Icon(
                    Icons.grid_view_rounded,
                    color: totalCount > 0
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
                  onPressed: current != null ? _deleteCurrentMedia : null,
                  icon: Icon(
                    Icons.delete_outline,
                    color: current != null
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

  Widget _buildMetadataHeader(MediaItem? current) {
    if (current == null) return const SizedBox(height: 16);
    final d = current.modified;
    final formatted =
        '${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}  '
        '${d.hour.toString().padLeft(2, '0')}:${d.minute.toString().padLeft(2, '0')}';

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
      child: Text(
        '$formatted  –  ${current.albumName}',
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
                            'Reescanear carpetas',
                            style: TextStyle(color: SortioColors.white),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
                InkWell(
                  borderRadius: BorderRadius.circular(8),
                  onTap: () => setState(() => _isGridExpanded = !_isGridExpanded),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 8,
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const Text(
                          'Move To Album',
                          style: TextStyle(
                            color: SortioColors.white,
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
                    onTap: () => _moveCurrentToAlbum(album),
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
// ALBUM CARD WIDGET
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
              color: isPinned
                  ? const Color(0x66FFD600)
                  : SortioColors.border,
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
                    child: album.thumbnailImagePath != null
                        ? Image.file(
                            File(album.thumbnailImagePath!),
                            cacheWidth: 120,
                            fit: BoxFit.cover,
                            errorBuilder: (_, __, ___) => const Icon(
                              Icons.folder_outlined,
                              color: SortioColors.textMuted,
                              size: 18,
                            ),
                          )
                        : Icon(
                            album.hasOnlyVideos
                                ? Icons.videocam_rounded
                                : Icons.folder_outlined,
                            color: SortioColors.textMuted,
                            size: 18,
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
  final PageController pageController;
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
    required this.pageController,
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
    _syncVideoController();
  }

  @override
  void didUpdateWidget(covariant _MediaViewerArea oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_currentItem?.path != _loadedVideoPath) {
      _syncVideoController();
    } else if (oldWidget.isMuted != widget.isMuted) {
      _videoController?.setVolume(widget.isMuted ? 0.0 : 1.0);
    }
  }

  @override
  void dispose() {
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
    final durationMs = isReady ? vc.value.duration.inMilliseconds.toDouble() : 0.0;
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
                  controller: widget.pageController,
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
                      return const Center(
                        child: Icon(
                          Icons.play_circle_outline,
                          color: SortioColors.white,
                          size: 64,
                        ),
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
// FILTER MODAL BOTTOM SHEET (SCREENSHOT 2)
// ============================================================================
class _FilterBottomSheet extends StatefulWidget {
  final List<AlbumFolder> albums;
  final List<String> availableMonths;
  final String? initialAlbumPath;
  final DateFilter initialDateFilter;
  final int Function(String? albumPath, DateFilter dateFilter) countMatcher;
  final void Function(String? albumPath, DateFilter dateFilter) onApply;

  const _FilterBottomSheet({
    required this.albums,
    required this.availableMonths,
    required this.initialAlbumPath,
    required this.initialDateFilter,
    required this.countMatcher,
    required this.onApply,
  });

  @override
  State<_FilterBottomSheet> createState() => _FilterBottomSheetState();
}

class _FilterBottomSheetState extends State<_FilterBottomSheet> {
  bool _isAlbumsTab = true;
  late String? _draftAlbumPath;
  late DateFilter _draftDateFilter;

  @override
  void initState() {
    super.initState();
    _draftAlbumPath = widget.initialAlbumPath;
    _draftDateFilter = widget.initialDateFilter;
  }

  String get _draftAlbumName {
    if (_draftAlbumPath == null) return 'All';
    final match = widget.albums.cast<AlbumFolder?>().firstWhere(
          (a) => a!.path == _draftAlbumPath,
          orElse: () => null,
        );
    return match?.name ?? 'All';
  }

  @override
  Widget build(BuildContext context) {
    final matchingCount = widget.countMatcher(_draftAlbumPath, _draftDateFilter);
    final dateOptions = <DateFilter>[
      const DateFilter.all(),
      const DateFilter.today(),
      const DateFilter.last7Days(),
      const DateFilter.last30Days(),
      ...widget.availableMonths.map(DateFilter.month),
    ];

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
                    _draftAlbumPath = null;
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
                  value: _draftAlbumName,
                  selected: _isAlbumsTab,
                  highlightValue: _draftAlbumPath != null || _isAlbumsTab,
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
                      selected: _draftAlbumPath == null,
                      onTap: () => setState(() => _draftAlbumPath = null),
                    );
                  }
                  final album = widget.albums[idx - 1];
                  return _FilterOptionTile(
                    title: album.name,
                    count: widget.countMatcher(album.path, _draftDateFilter),
                    selected: _draftAlbumPath == album.path,
                    onTap: () => setState(() => _draftAlbumPath = album.path),
                  );
                } else {
                  final dateOpt = dateOptions[idx];
                  return _FilterOptionTile(
                    title: dateOpt.label,
                    count: widget.countMatcher(_draftAlbumPath, dateOpt),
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
                backgroundColor: SortioColors.yellow,
                foregroundColor: SortioColors.black,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(14),
                ),
              ),
              onPressed: () => widget.onApply(_draftAlbumPath, _draftDateFilter),
              child: Text(
                matchingCount == 1
                    ? 'Show 1 item'
                    : 'Show $matchingCount items',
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
          color: selected ? const Color(0xFF262629) : SortioColors.card,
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
              style: const TextStyle(
                color: SortioColors.textSecondary,
                fontSize: 14,
                fontFeatures: [FontFeature.tabularFigures()],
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
                              album.name,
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
