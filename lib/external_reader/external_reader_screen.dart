import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:otzaria/external_reader/external_page_reader.dart';
import 'package:otzaria/tabs/models/external_reader_tab.dart';

/// First native direct-reader surface. Single-page navigation with pan/zoom.
/// The host adapter resolves and renders the original source, not a PDF file.
class ExternalReaderScreen extends StatefulWidget {
  const ExternalReaderScreen({super.key, required this.tab, this.registry});

  final ExternalReaderTab tab;
  final ExternalPageReaderRegistry? registry;

  @override
  State<ExternalReaderScreen> createState() => _ExternalReaderScreenState();
}

class _ExternalReaderScreenState extends State<ExternalReaderScreen> {
  ExternalPageSession? _session;
  ui.Image? _image;
  int? _pageCount;
  bool _busy = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    unawaited(_start());
  }

  Future<void> _start() async {
    final registry = widget.registry ?? ExternalPageReaderRegistry.instance;
    final session = registry.createSession(
      widget.tab.readerId,
      widget.tab.request,
    );
    if (session == null) {
      setState(() {
        _busy = false;
        _error = 'קורא הספר אינו זמין';
      });
      return;
    }
    _session = session;
    try {
      final count = await session.pageCount();
      if (!mounted) return;
      _pageCount = count;
      await _showPage(widget.tab.pageNumber.clamp(1, count).toInt());
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = 'לא ניתן לפתוח את הספר';
      });
    }
  }

  Future<void> _showPage(int page) async {
    final session = _session;
    if (session == null || !mounted) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final image = await session.renderPage(page);
      if (!mounted) {
        image.dispose();
        return;
      }
      final previous = _image;
      setState(() {
        _image = image;
        widget.tab.pageNumber = page;
        _busy = false;
      });
      previous?.dispose();
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = 'לא ניתן להציג את העמוד';
      });
    }
  }

  @override
  void dispose() {
    _image?.dispose();
    final session = _session;
    if (session != null) {
      unawaited(session.close().catchError((Object error) {
        debugPrint('External reader close failed: ${error.runtimeType}');
      }));
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final page = widget.tab.pageNumber;
    final count = _pageCount;
    return Column(
      children: [
        Material(
          color: Theme.of(context).colorScheme.surfaceContainer,
          child: Wrap(
            alignment: WrapAlignment.center,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              IconButton(
                tooltip: 'העמוד הקודם',
                onPressed: !_busy && count != null && page > 1
                    ? () => _showPage(page - 1)
                    : null,
                icon: const Icon(Icons.navigate_before),
              ),
              Text(count == null ? widget.tab.title : '$page / $count'),
              IconButton(
                tooltip: 'העמוד הבא',
                onPressed: !_busy && count != null && page < count
                    ? () => _showPage(page + 1)
                    : null,
                icon: const Icon(Icons.navigate_next),
              ),
            ],
          ),
        ),
        Expanded(
          child: _busy
              ? const Center(child: CircularProgressIndicator())
              : _error != null
              ? Center(child: Text(_error!))
              : InteractiveViewer(
                  key: ValueKey(page),
                  minScale: 1,
                  maxScale: 4,
                  child: SizedBox.expand(
                    child: RawImage(image: _image, fit: BoxFit.contain),
                  ),
                ),
        ),
      ],
    );
  }
}
