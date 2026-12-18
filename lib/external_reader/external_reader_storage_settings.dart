import 'dart:async';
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
    this.provider,
    this.registry,
    this.pickerForTesting,
    this.authorizeForTesting,
  });

  final String pluginId;

  /// Restrict a recovery dialog to the reader/provider of the failed tab.
  final String? provider;
  final ExternalPageReaderRegistry? registry;
  @visibleForTesting
  final StoragePicker? pickerForTesting;
  @visibleForTesting
  final Future<bool> Function(BuildContext)? authorizeForTesting;

  @override
  Widget build(BuildContext context) {
    if (!Platform.isWindows && !Platform.isMacOS && this.registry == null) {
      return const SizedBox.shrink();
    }
    final registry = this.registry ?? ExternalPageReaderRegistry.instance;
    return ListenableBuilder(
      listenable: registry,
      builder: (context, _) => Column(
        children: [
          if (provider case final scopedProvider?)
            if (registry.storageReader(pluginId, scopedProvider) == null)
              const Text('קורא הספר אינו זמין'),
          for (final provider in registry.storageProviders(pluginId))
            if (this.provider == null || this.provider == provider)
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
  Timer? _releaseTimer;
  bool _slowRelease = false;

  bool get _current => mounted && identical(
    widget.registry.storageReader(widget.pluginId, widget.provider),
    widget.reader,
  );

  ExternalReaderAdmission get _admission =>
      widget.registry.admission(widget.pluginId, widget.provider);

  bool get _canAct => !_busy && _current &&
      _admission != ExternalReaderAdmission.draining;

  @override
  void initState() {
    super.initState();
    widget.registry.addListener(_changed);
    _refresh();
  }

  @override
  void dispose() {
    _releaseTimer?.cancel();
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
    } catch (error) {
      // Host close failures may be StateError as well as platform exceptions.
      debugPrint('External storage operation failed: ${error.runtimeType}');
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
          // Keep a failure visible until an explicit retry or a new notification.
          if (!_failed) await _refresh();
        }
      }
    }
  }

  Object? get _revision =>
      widget.registry.storageRevision(widget.pluginId, widget.provider);

  Future<void> _choose({required bool isDriveRoot}) async {
    if (!_canAct) return;
    final revision = _revision;
    final route = ModalRoute.of(context);
    await _run(() async {
      if (!await widget.authorize(context) || !mounted || !_current ||
          route?.isCurrent == false || !identical(revision, _revision)) {
        return null;
      }
      final path = await widget.picker(context, isDriveRoot: isDriveRoot);
      if (!_current || path == null || route?.isCurrent == false ||
          !identical(revision, _revision)) {
        return null;
      }
      return widget.reader.selectStorage(path, isDriveRoot: isDriveRoot);
    });
  }

  Future<void> _clear() async {
    if (!_canAct) return;
    final revision = _revision;
    final route = ModalRoute.of(context);
    await _run(() async {
      if (!await widget.authorize(context) || !_current ||
          route?.isCurrent == false || !identical(revision, _revision)) {
        return null;
      }
      return widget.reader.clearStorage();
    });
  }

  Future<void> _release(ExternalDetachableStorageReader reader) async {
    if (!_canAct) return;
    // The timer only changes the message. Only the host can confirm release.
    _releaseTimer = Timer(const Duration(seconds: 5), () {
      if (_current) setState(() => _slowRelease = true);
    });
    await _run(() async {
      try {
        return await reader.releaseStorage();
      } finally {
        _releaseTimer?.cancel();
        _releaseTimer = null;
        _slowRelease = false;
      }
    });
  }

  Future<void> _change(Future<ExternalStorageState> Function() action) async {
    if (_canAct) await _run(action);
  }

  @override
  Widget build(BuildContext context) {
    final releasing = _releaseTimer != null;
    final status = switch (_admission) {
      _ when releasing && _slowRelease =>
        'שחרור הכונן עדיין נמשך. יש להמתין לסיום הפעולות לפני הוצאת הכונן.',
      _ when releasing => 'משחרר את הכונן…',
      ExternalReaderAdmission.available when _busy => 'בודק כונן...',
      ExternalReaderAdmission.draining => 'ממתין לסיום שחרור משאבי הספרים',
      ExternalReaderAdmission.closeFailed => 'לא ניתן לשחרר את משאבי הספרים בבטחה',
      _ => switch (_state?.status) {
        ExternalStorageStatus.ready => 'הכונן זוהה בהצלחה',
        ExternalStorageStatus.unavailable => 'תיקיית הספרים אינה זמינה',
        ExternalStorageStatus.unconfigured => 'לא נבחר כונן',
        ExternalStorageStatus.released => 'הכונן שוחרר על ידי אוצריא',
        null => _failed ? 'לא ניתן לבצע את פעולת הכונן' : 'בודק כונן...',
      },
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
                  if (!_busy && _admission == ExternalReaderAdmission.available &&
                      _state?.status == ExternalStorageStatus.ready) ...[
                    const Icon(Icons.check_circle_outline),
                    const SizedBox(width: AppTokens.spaceSM),
                  ],
                  Expanded(child: Text(status)),
                ],
              ),
              if (_state?.label case final label?)
                Text(label, textDirection: TextDirection.ltr),
              if (!_busy && _admission == ExternalReaderAdmission.available &&
                  _state?.status == ExternalStorageStatus.released)
                const Text('כעת אפשר לבקש הוצאה בטוחה במערכת ההפעלה.'),
              if (_busy) const LinearProgressIndicator(),
              const SizedBox(height: AppTokens.spaceSM),
              Wrap(
                spacing: AppTokens.spaceSM,
                runSpacing: AppTokens.spaceSM,
                children: [
                  ActionButton.recommended(
                    text: 'בחר כונן',
                    onPressed: _canAct ? () => _choose(isDriveRoot: true) : null,
                  ),
                  ActionButton.neutral(
                    text: 'בחר תיקייה',
                    onPressed: _canAct ? () => _choose(isDriveRoot: false) : null,
                  ),
                  ActionButton.neutral(
                    text: 'בדוק שוב',
                    onPressed: _canAct ? _refresh : null,
                  ),
                  if (widget.reader case final ExternalDetachableStorageReader detachable) ...[
                    if (_state?.status != ExternalStorageStatus.unconfigured &&
                        _state?.status != ExternalStorageStatus.released)
                      ActionButton.neutral(
                        text: 'שחרר כונן',
                        onPressed: _canAct ? () => _release(detachable) : null,
                      ),
                    if (_state?.status != ExternalStorageStatus.ready &&
                        _state?.status != ExternalStorageStatus.unconfigured)
                      ActionButton.neutral(
                        text: 'חבר כונן שמור',
                        onPressed: _canAct ? () => _change(detachable.resumeStorage) : null,
                      ),
                  ],
                  ActionButton.neutral(
                    text: 'הסר בחירה',
                    onPressed: _canAct && _state?.status != ExternalStorageStatus.unconfigured
                        ? _clear : null,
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
