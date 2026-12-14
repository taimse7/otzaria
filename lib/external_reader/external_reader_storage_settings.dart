import 'dart:io';

import 'package:flutter/material.dart';
import 'package:otzaria/external_reader/external_page_reader.dart';
import 'package:otzaria/settings/services/safer_mode_guard.dart';
import 'package:otzaria/settings/widgets/settings_card.dart';
import 'package:otzaria/theme/theme_exports.dart';
import 'package:otzaria/utils/file/file_picker_dialog_options.dart';
import 'package:otzaria/widgets/controls/action_buttons.dart';

typedef StoragePicker = Future<String?> Function(
  BuildContext context, {
  required bool isDriveRoot,
});

/// Native settings for explicitly registered host readers only. Not a JS API.
class ExternalReaderStorageSettings extends StatelessWidget {
  const ExternalReaderStorageSettings({
    super.key,
    required this.pluginId,
    this.registryForTesting,
    this.pickerForTesting,
    this.authorizeForTesting,
  });

  final String pluginId;
  @visibleForTesting
  final ExternalPageReaderRegistry? registryForTesting;
  @visibleForTesting
  final StoragePicker? pickerForTesting;
  @visibleForTesting
  final Future<bool> Function(BuildContext)? authorizeForTesting;

  @override
  Widget build(BuildContext context) {
    if (!Platform.isWindows && !Platform.isMacOS && registryForTesting == null) {
      return const SizedBox.shrink();
    }
    final registry = registryForTesting ?? ExternalPageReaderRegistry.instance;
    return ListenableBuilder(
      listenable: registry,
      builder: (context, _) => Column(
        children: [
          for (final provider in registry.storageProviders(pluginId))
            if (registry.storageReader(pluginId, provider) case final reader?)
              Padding(
                key: ValueKey((provider, reader)),
                padding: const EdgeInsets.only(top: AppTokens.spaceMD),
                child: _StorageCard(
                  reader: reader,
                  provider: provider,
                  pluginId: pluginId,
                  registry: registry,
                  picker: pickerForTesting ?? _pick,
                  authorize: authorizeForTesting ?? verifySaferModePassword,
                ),
              ),
        ],
      ),
    );
  }

  static Future<String?> _pick(
    BuildContext context, {
    required bool isDriveRoot,
  }) => withFilePickerOwner(
    context,
    (picker) => picker.getDirectoryPath(
      dialogTitle: isDriveRoot ? 'בחר כונן ספרים' : 'בחר תיקיית ספרים',
      windowsOptions: modalWindowsOptions(context),
      linuxOptions: kModalLinuxOptions,
    ),
    rememberDirectoryOnSuccess: false,
  );
}

class _StorageCard extends StatefulWidget {
  const _StorageCard({
    required this.reader,
    required this.provider,
    required this.pluginId,
    required this.registry,
    required this.picker,
    required this.authorize,
  });

  final ExternalStoragePageReader reader;
  final String provider;
  final String pluginId;
  final ExternalPageReaderRegistry registry;
  final StoragePicker picker;
  final Future<bool> Function(BuildContext) authorize;

  @override
  State<_StorageCard> createState() => _StorageCardState();
}

class _StorageCardState extends State<_StorageCard> {
  ExternalStorageState? _state;
  bool _busy = true;
  bool _failed = false;
  bool _refreshPending = false;

  bool get _current => mounted && identical(
    widget.registry.storageReader(widget.pluginId, widget.provider),
    widget.reader,
  );

  @override
  void initState() {
    super.initState();
    widget.registry.addListener(_changed);
    _refresh();
  }

  @override
  void dispose() {
    widget.registry.removeListener(_changed);
    super.dispose();
  }

  void _changed() {
    if (!_current) return;
    if (_busy) {
      _refreshPending = true;
      return;
    }
    _refresh();
  }

  Future<void> _refresh() => _run(widget.reader.storageState);

  Future<void> _run(Future<ExternalStorageState?> Function() action) async {
    if (!_current) return;
    setState(() {
      _busy = true;
      _failed = false;
    });
    try {
      final result = await action();
      if (!_current || result == null) return;
      setState(() => _state = result);
    } on Exception {
      if (!_current) return;
      setState(() {
        _state = null;
        _failed = true;
      });
    } finally {
      if (_current) {
        setState(() => _busy = false);
        if (_refreshPending) {
          _refreshPending = false;
          await _refresh();
        }
      }
    }
  }

  Object? get _revision =>
      widget.registry.storageRevision(widget.pluginId, widget.provider);

  Future<void> _choose({required bool isDriveRoot}) async {
    if (_busy || !_current) return;
    final revision = _revision;
    await _run(() async {
      if (!await widget.authorize(context) || !mounted || !_current ||
          !identical(revision, _revision)) {
        return null;
      }
      final path = await widget.picker(context, isDriveRoot: isDriveRoot);
      if (!_current || path == null || !identical(revision, _revision)) {
        return null;
      }
      return widget.reader.selectStorage(path, isDriveRoot: isDriveRoot);
    });
  }

  Future<void> _clear() async {
    if (_busy || !_current) return;
    final revision = _revision;
    await _run(() async {
      if (!await widget.authorize(context) || !_current ||
          !identical(revision, _revision)) {
        return null;
      }
      return widget.reader.clearStorage();
    });
  }

  @override
  Widget build(BuildContext context) {
    final status = switch (_state?.status) {
      ExternalStorageStatus.ready => 'הכונן זוהה בהצלחה',
      ExternalStorageStatus.unavailable => 'תיקיית הספרים אינה זמינה',
      ExternalStorageStatus.unconfigured => 'לא נבחר כונן',
      ExternalStorageStatus.released => 'הכונן שוחרר על ידי אוצריא',
      null => _failed ? 'לא ניתן לבדוק את הכונן' : 'בודק כונן...',
    };
    return SettingsCard(
      title: 'אחסון ספרים מקומי (${widget.provider})',
      subtitle: 'בחירת כונן פנימי או חיצוני לקריאה בלבד',
      children: [
        Padding(
          padding: const EdgeInsets.all(AppTokens.spaceMD),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  if (_state?.status == ExternalStorageStatus.ready) ...[
                    const Icon(Icons.check_circle_outline),
                    const SizedBox(width: AppTokens.spaceSM),
                  ],
                  Expanded(child: Text(status)),
                ],
              ),
              if (_state?.label case final label?)
                Text(label, textDirection: TextDirection.ltr),
              if (_state?.status == ExternalStorageStatus.released)
                const Text('כעת אפשר לבקש הוצאה בטוחה במערכת ההפעלה.'),
              if (_busy) const LinearProgressIndicator(),
              const SizedBox(height: AppTokens.spaceSM),
              Wrap(
                spacing: AppTokens.spaceSM,
                runSpacing: AppTokens.spaceSM,
                children: [
                  ActionButton.recommended(
                    text: 'בחר כונן',
                    onPressed: _busy ? null : () => _choose(isDriveRoot: true),
                  ),
                  ActionButton.neutral(
                    text: 'בחר תיקייה',
                    onPressed: _busy ? null : () => _choose(isDriveRoot: false),
                  ),
                  ActionButton.neutral(
                    text: 'בדוק שוב',
                    onPressed: _busy ? null : _refresh,
                  ),
                  if (widget.reader case final ExternalDetachableStorageReader detachable) ...[
                    if (_state?.status != ExternalStorageStatus.unconfigured &&
                        _state?.status != ExternalStorageStatus.released)
                      ActionButton.neutral(
                        text: 'שחרר כונן',
                        onPressed: _busy ? null : () => _run(detachable.releaseStorage),
                      ),
                    if (_state?.status != ExternalStorageStatus.ready &&
                        _state?.status != ExternalStorageStatus.unconfigured)
                      ActionButton.neutral(
                        text: 'חבר כונן שמור',
                        onPressed: _busy ? null : () => _run(detachable.resumeStorage),
                      ),
                  ],
                  ActionButton.neutral(
                    text: 'הסר בחירה',
                    onPressed: _busy || _state?.status == ExternalStorageStatus.unconfigured
                        ? null : _clear,
                  ),
                ],
              ),
            ],
          ),
        ),
      ],
    );
  }
}
