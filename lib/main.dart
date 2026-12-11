import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:pdfrx/pdfrx.dart';
import 'package:shared_preferences/shared_preferences.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  pdfrxFlutterInitialize();
  runApp(const NovelReaderApp());
}

class NovelReaderApp extends StatelessWidget {
  const NovelReaderApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Đọc Tiểu Thuyết Offline',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        useMaterial3: true,
        colorSchemeSeed: const Color(0xFF5D4037),
        brightness: Brightness.light,
      ),
      darkTheme: ThemeData(
        useMaterial3: true,
        colorSchemeSeed: const Color(0xFFD7CCC8),
        brightness: Brightness.dark,
      ),
      home: const LibraryScreen(),
    );
  }
}

class NovelBook {
  NovelBook({
    required this.id,
    required this.title,
    required this.filePath,
    required this.lastPage,
    required this.totalPages,
    required this.updatedAtMillis,
  });

  final String id;
  final String title;
  final String filePath;
  int lastPage;
  int totalPages;
  int updatedAtMillis;

  Map<String, dynamic> toJson() => {
        'id': id,
        'title': title,
        'filePath': filePath,
        'lastPage': lastPage,
        'totalPages': totalPages,
        'updatedAtMillis': updatedAtMillis,
      };

  factory NovelBook.fromJson(Map<String, dynamic> json) => NovelBook(
        id: json['id'] as String,
        title: json['title'] as String,
        filePath: json['filePath'] as String,
        lastPage: (json['lastPage'] as int?) ?? 1,
        totalPages: (json['totalPages'] as int?) ?? 0,
        updatedAtMillis: (json['updatedAtMillis'] as int?) ?? 0,
      );
}

class LibraryRepository {
  LibraryRepository._();
  static final LibraryRepository instance = LibraryRepository._();

  final SharedPreferencesAsync _prefs = SharedPreferencesAsync();
  Future<void> _writeQueue = Future<void>.value();

  Future<T> _enqueue<T>(Future<T> Function() action) {
    final completer = Completer<T>();
    _writeQueue = _writeQueue.then((_) async {
      try {
        completer.complete(await action());
      } catch (e, st) {
        completer.completeError(e, st);
      }
    });
    return completer.future;
  }

  Future<Directory> _novelsDir() async {
    final docDir = await getApplicationDocumentsDirectory();
    final dir = Directory(p.join(docDir.path, 'novels'));
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    return dir;
  }

  Future<File> _indexFile() async {
    final docDir = await getApplicationDocumentsDirectory();
    return File(p.join(docDir.path, 'library_index.json'));
  }

  Future<List<NovelBook>> _readBooksInternal() async {
    final indexFile = await _indexFile();
    if (!await indexFile.exists()) {
      return [];
    }
    try {
      final raw = await indexFile.readAsString();
      final decoded = jsonDecode(raw) as List<dynamic>;
      final books = <NovelBook>[];
      for (final item in decoded) {
        final book = NovelBook.fromJson(item as Map<String, dynamic>);
        if (await File(book.filePath).exists()) {
          final backupPage = await _prefs.getInt('page_${book.id}');
          if (backupPage != null && backupPage >= 1) {
            book.lastPage = backupPage;
          }
          books.add(book);
        }
      }
      books.sort((a, b) => b.updatedAtMillis.compareTo(a.updatedAtMillis));
      return books;
    } catch (_) {
      return [];
    }
  }

  Future<List<NovelBook>> loadBooks() => _enqueue(_readBooksInternal);

  Future<void> _saveBooksInternal(List<NovelBook> books) async {
    final indexFile = await _indexFile();
    final encoded = jsonEncode(books.map((b) => b.toJson()).toList());
    await indexFile.writeAsString(encoded, flush: true);
  }

  Future<List<NovelBook>> importPdfBooks() async {
    final List<PlatformFile> files = await FilePicker.pickFiles(
      type: FileType.custom,
      allowedExtensions: ['pdf'],
    );
    if (files.isEmpty) {
      return [];
    }

    final novelsDir = await _novelsDir();
    final imported = <NovelBook>[];

    for (final picked in files) {
      final safeBaseName = p
          .basenameWithoutExtension(picked.name)
          .replaceAll(RegExp(r'[\\/:*?"<>|.]'), '_')
          .trim();
      final id = DateTime.now().microsecondsSinceEpoch.toString();
      final targetPath = p.join(
        novelsDir.path,
        '${id}_${safeBaseName.isEmpty ? "novel" : safeBaseName}.pdf',
      );

      if (picked.path != null && await File(picked.path!).exists()) {
        await File(picked.path!).copy(targetPath);
      } else if (picked.bytes != null) {
        await File(targetPath).writeAsBytes(picked.bytes!, flush: true);
      } else {
        continue;
      }

      imported.add(
        NovelBook(
          id: id,
          title: safeBaseName.isEmpty ? 'Tiểu thuyết PDF' : safeBaseName,
          filePath: targetPath,
          lastPage: 1,
          totalPages: 0,
          updatedAtMillis: DateTime.now().millisecondsSinceEpoch,
        ),
      );
    }

    if (imported.isEmpty) {
      return [];
    }

    return _enqueue(() async {
      final books = await _readBooksInternal();
      for (final book in imported.reversed) {
        books.insert(0, book);
        await _prefs.setInt('page_${book.id}', 1);
      }
      await _saveBooksInternal(books);
      return imported;
    });
  }
  Future<void> updateProgress({
    required String bookId,
    required int page,
    int? totalPages,
  }) {
    return _enqueue(() async {
      await _prefs.setInt('page_$bookId', page);
      final books = await _readBooksInternal();
      final idx = books.indexWhere((b) => b.id == bookId);
      if (idx != -1) {
        books[idx].lastPage = page;
        if (totalPages != null && totalPages > 0) {
          books[idx].totalPages = totalPages;
        }
        books[idx].updatedAtMillis = DateTime.now().millisecondsSinceEpoch;
        await _saveBooksInternal(books);
      }
    });
  }

  Future<void> deleteBook(NovelBook book) {
    return _enqueue(() async {
      final file = File(book.filePath);
      if (await file.exists()) {
        await file.delete();
      }
      await _prefs.remove('page_${book.id}');
      final books = await _readBooksInternal();
      books.removeWhere((b) => b.id == book.id);
      await _saveBooksInternal(books);
    });
  }
}

class LibraryScreen extends StatefulWidget {
  const LibraryScreen({super.key});

  @override
  State<LibraryScreen> createState() => _LibraryScreenState();
}

class _LibraryScreenState extends State<LibraryScreen> {
  List<NovelBook> _books = [];
  bool _loading = true;
  bool _importing = false;

  @override
  void initState() {
    super.initState();
    _refreshLibrary();
  }

  Future<void> _refreshLibrary() async {
    final books = await LibraryRepository.instance.loadBooks();
    if (!mounted) return;
    setState(() {
      _books = books;
      _loading = false;
    });
  }

  Future<void> _handleImport() async {
    setState(() => _importing = true);
    try {
      final imported = await LibraryRepository.instance.importPdfBooks();
      if (!mounted) return;
      await _refreshLibrary();
      if (imported.length == 1 && mounted) {
        await _openBook(imported.first);
      }
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Không thể tải tệp PDF: $e')),
      );
    } finally {
      if (mounted) setState(() => _importing = false);
    }
  }

  Future<void> _openBook(NovelBook book) async {
    await Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => ReaderScreen(book: book),
      ),
    );
    await _refreshLibrary();
  }

  Future<void> _confirmDelete(NovelBook book) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Xóa truyện khỏi máy?'),
        content: Text('Xóa "${book.title}" khỏi thư viện ngoại tuyến?'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Hủy'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Xóa'),
          ),
        ],
      ),
    );
    if (ok == true) {
      await LibraryRepository.instance.deleteBook(book);
      await _refreshLibrary();
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Tủ Sách Tiểu Thuyết'),
        actions: [
          IconButton(
            tooltip: 'Tải truyện PDF lên',
            onPressed: _importing ? null : _handleImport,
            icon: const Icon(Icons.upload_file),
          ),
        ],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : _books.isEmpty
              ? Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const Icon(Icons.menu_book_outlined, size: 72),
                        const SizedBox(height: 16),
                        const Text(
                          'Chưa có tiểu thuyết nào.\nNhấn nút bên dưới để tải file PDF từ điện thoại.',
                          textAlign: TextAlign.center,
                        ),
                        const SizedBox(height: 20),
                        FilledButton.icon(
                          onPressed: _importing ? null : _handleImport,
                          icon: const Icon(Icons.add),
                          label: const Text('Tải file truyện (.pdf)'),
                        ),
                      ],
                    ),
                  ),
                )
              : ListView.separated(
                  padding: const EdgeInsets.all(12),
                  itemCount: _books.length,
                  separatorBuilder: (_, __) => const SizedBox(height: 8),
                  itemBuilder: (context, index) {
                    final book = _books[index];
                    final progressText = book.totalPages > 0
                        ? 'Đang đọc trang ${book.lastPage} / ${book.totalPages}'
                        : 'Đã lưu tại trang ${book.lastPage}';
                    return Card(
                      child: ListTile(
                        leading: const CircleAvatar(
                          child: Icon(Icons.picture_as_pdf),
                        ),
                        title: Text(
                          book.title,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                        subtitle: Text(progressText),
                        trailing: IconButton(
                          icon: const Icon(Icons.delete_outline),
                          onPressed: () => _confirmDelete(book),
                        ),
                        onTap: () => _openBook(book),
                      ),
                    );
                  },
                ),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: _importing ? null : _handleImport,
        icon: _importing
            ? const SizedBox(
                width: 18,
                height: 18,
                child: CircularProgressIndicator(strokeWidth: 2),
              )
            : const Icon(Icons.add),
        label: Text(_importing ? 'Đang nạp...' : 'Thêm PDF'),
      ),
    );
  }
}

class ReaderScreen extends StatefulWidget {
  const ReaderScreen({super.key, required this.book});

  final NovelBook book;

  @override
  State<ReaderScreen> createState() => _ReaderScreenState();
}

class _ReaderScreenState extends State<ReaderScreen> {
  final PdfViewerController _controller = PdfViewerController();
  late final AppLifecycleListener _lifecycleListener;

  late int _currentPage;
  int _totalPages = 0;
  bool _isDarkMode = false;
  bool _isPagedMode = false;
  bool _showControls = true;
  Timer? _debounceSave;

  @override
  void initState() {
    super.initState();
    _currentPage = widget.book.lastPage < 1 ? 1 : widget.book.lastPage;
    _totalPages = widget.book.totalPages;

    _lifecycleListener = AppLifecycleListener(
      onInactive: _flushProgressSync,
      onPause: _flushProgressSync,
      onHide: _flushProgressSync,
      onDetach: _flushProgressSync,
    );
  }

  void _scheduleSave(int page) {
    _debounceSave?.cancel();
    _debounceSave = Timer(const Duration(milliseconds: 350), () {
      LibraryRepository.instance.updateProgress(
        bookId: widget.book.id,
        page: page,
        totalPages: _totalPages,
      );
    });
  }

  void _flushProgressSync() {
    _debounceSave?.cancel();
    unawaited(
      LibraryRepository.instance.updateProgress(
        bookId: widget.book.id,
        page: _currentPage,
        totalPages: _totalPages,
      ),
    );
  }

  Future<void> _jumpToPageDialog() async {
    if (!_controller.isReady || _totalPages <= 0) return;
    double selected = _currentPage.toDouble().clamp(1, _totalPages.toDouble());
    await showDialog<void>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setModalState) => AlertDialog(
          title: const Text('Chuyển đến trang'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text('Trang ${selected.round()} / $_totalPages'),
              Slider(
                min: 1,
                max: _totalPages.toDouble(),
                divisions: _totalPages > 1 ? _totalPages - 1 : 1,
                value: selected,
                onChanged: (v) => setModalState(() => selected = v),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('Đóng'),
            ),
            FilledButton(
              onPressed: () {
                final target = selected.round();
                _controller.goToPage(pageNumber: target);
                Navigator.pop(ctx);
              },
              child: const Text('Đi tới'),
            ),
          ],
        ),
      ),
    );
  }

  @override
  void dispose() {
    _flushProgressSync();
    _lifecycleListener.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: _showControls
          ? AppBar(
              title: Text(
                widget.book.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              actions: [
                IconButton(
                  tooltip: _isPagedMode ? 'Chế độ cuộn dọc' : 'Chế độ lật trang',
                  icon: Icon(
                    _isPagedMode ? Icons.view_day : Icons.auto_stories,
                  ),
                  onPressed: () {
                    setState(() => _isPagedMode = !_isPagedMode);
                  },
                ),
                IconButton(
                  tooltip: 'Chế độ đọc ban đêm',
                  icon: Icon(_isDarkMode ? Icons.light_mode : Icons.dark_mode),
                  onPressed: () {
                    setState(() => _isDarkMode = !_isDarkMode);
                  },
                ),
              ],
            )
          : null,
      body: GestureDetector(
        onTap: () => setState(() => _showControls = !_showControls),
        child: PdfViewer.file(
          widget.book.filePath,
          controller: _controller,
          initialPageNumber: _currentPage,
          params: PdfViewerParams(
            darkMode: _isDarkMode ? const PdfDarkModeSettings() : null,
            backgroundColor:
                _isDarkMode ? Colors.black : const Color(0xFFF6F1E7),
            paging: _isPagedMode ? const PdfPaging() : null,
            onPageChanged: (pageNumber) {
              if (pageNumber == null) return;
              if (mounted) {
                setState(() => _currentPage = pageNumber);
              } else {
                _currentPage = pageNumber;
              }
              _scheduleSave(pageNumber);
            },
            onViewerReady: (document, controller) async {
              final count = controller.pageCount;
              if (mounted) {
                setState(() => _totalPages = count);
              } else {
                _totalPages = count;
              }
              await LibraryRepository.instance.updateProgress(
                bookId: widget.book.id,
                page: _currentPage,
                totalPages: count,
              );
            },
          ),
        ),
      ),
      bottomNavigationBar: _showControls
          ? BottomAppBar(
              height: 56,
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text(
                    _totalPages > 0
                        ? 'Trang $_currentPage / $_totalPages'
                        : 'Trang $_currentPage',
                    style: Theme.of(context).textTheme.bodyMedium,
                  ),
                  TextButton.icon(
                    onPressed: _jumpToPageDialog,
                    icon: const Icon(Icons.find_in_page, size: 18),
                    label: const Text('Chọn trang'),
                  ),
                ],
              ),
            )
          : null,
    );
  }
}
