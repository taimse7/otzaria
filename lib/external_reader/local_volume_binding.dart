import 'dart:io';

import 'package:path/path.dart' as p;

/// Identity of a mounted local filesystem, supplied by a trusted OS adapter.
/// This is not a permission token or proof of ownership. Never substitute a
/// drive letter, label, mount path or transient device number for identity.
typedef LocalVolumeMount = ({String identity, String root});

abstract interface class LocalVolumeIdentitySource {
  Future<LocalVolumeMount?> identify(String canonicalDirectory);

  /// Bounded lookup of mounted roots for an exact durable identity.
  /// Return no candidates when the OS cannot establish identity.
  Future<List<LocalVolumeMount>> mountsFor(String identity);
}

/// Persist with the approved storage selection in host-only storage, not in
/// tab/history metadata. Relative paths allow the same volume to remount at
/// another location without silently switching to another volume.
final class LocalVolumeBinding {
  const LocalVolumeBinding._({
    required this.identity,
    required this.relativeSelection,
    required this.relativeBooks,
    required this.isDriveRoot,
  });

  final String identity;
  final String relativeSelection;
  final String relativeBooks;
  final bool isDriveRoot;

  static const maxMountCandidates = 32;

  static bool _validIdentity(String value) =>
      value.isNotEmpty && value.length <= 256 && !value.contains('\u0000');

  static bool _validRelative(String value) =>
      value.isNotEmpty &&
      value.length <= 32768 &&
      !value.contains('\u0000') &&
      p.rootPrefix(value).isEmpty &&
      !p.isAbsolute(value) &&
      (!Platform.isWindows || !value.contains(':')) &&
      !p.split(value).contains('..') &&
      p.normalize(value) == value;

  static bool _withinOrEqual(String root, String path) =>
      p.equals(root, path) || p.isWithin(root, path);

  static Future<String?> _canonical(String path) async {
    if (!p.isAbsolute(path) || p.isRootRelative(path) ||
        path.contains('\u0000')) {
      return null;
    }
    try {
      final resolved = await Directory(path).resolveSymbolicLinks();
      return await Directory(resolved).exists() ? p.normalize(resolved) : null;
    } on FileSystemException {
      return null;
    }
  }

  static Future<LocalVolumeBinding?> capture({
    required LocalVolumeIdentitySource source,
    required String selection,
    required String books,
    required bool isDriveRoot,
  }) async {
    final selected = await _canonical(selection);
    final directory = await _canonical(books);
    if (selected == null || directory == null ||
        !_withinOrEqual(selected, directory)) {
      return null;
    }
    final mount = await source.identify(selected);
    final bookMount = await source.identify(directory);
    if (mount == null || bookMount == null ||
        !_validIdentity(mount.identity) ||
        bookMount.identity != mount.identity) {
      return null;
    }
    final root = await _canonical(mount.root);
    final bookRoot = await _canonical(bookMount.root);
    if (root == null || bookRoot == null || !p.equals(root, bookRoot) ||
        !_withinOrEqual(root, selected) ||
        !_withinOrEqual(root, directory)) {
      return null;
    }
    final relativeSelection = p.relative(selected, from: root);
    final relativeBooks = p.relative(directory, from: root);
    if (!_validRelative(relativeSelection) ||
        !_validRelative(relativeBooks)) {
      return null;
    }
    if (!_validLayout(relativeSelection, relativeBooks, isDriveRoot)) {
      return null;
    }
    // Recheck both identities and canonical paths before persistence.
    if (!await _matches(source, selected, root, mount.identity) ||
        !await _matches(source, directory, root, mount.identity)) {
      return null;
    }
    return LocalVolumeBinding._(
      identity: mount.identity,
      relativeSelection: relativeSelection,
      relativeBooks: relativeBooks,
      isDriveRoot: isDriveRoot,
    );
  }

  static bool _validLayout(String selection, String books, bool rootMode) {
    if (!rootMode) {
      return p.equals(selection, books);
    }
    return p.equals(p.join(selection, 'books'), books) ||
        p.equals(p.join(selection, 'Books'), books);
  }

  Map<String, Object> toJson() => {
    'version': 1,
    'identity': identity,
    'relativeSelection': relativeSelection,
    'relativeBooks': relativeBooks,
    'isDriveRoot': isDriveRoot,
  };

  static LocalVolumeBinding? fromJson(Object? json) {
    if (json case {
      'version': 1,
      'identity': final String identity,
      'relativeSelection': final String selection,
      'relativeBooks': final String books,
      'isDriveRoot': final bool rootMode,
    }) {
      if (_validIdentity(identity) && _validRelative(selection) &&
          _validRelative(books) && _validLayout(selection, books, rootMode)) {
        return LocalVolumeBinding._(
          identity: identity,
          relativeSelection: selection,
          relativeBooks: books,
          isDriveRoot: rootMode,
        );
      }
    }
    return null;
  }

  static Future<bool> _matches(
    LocalVolumeIdentitySource source,
    String directory,
    String root,
    String identity,
  ) async {
    final canonical = await _canonical(directory);
    if (canonical == null || !p.equals(canonical, directory)) {
      return false;
    }
    final actual = await source.identify(canonical);
    if (actual == null || actual.identity != identity) {
      return false;
    }
    final actualRoot = await _canonical(actual.root);
    return actualRoot != null && p.equals(actualRoot, root);
  }

  /// Recheck the active books directory without enumerating mount candidates.
  /// The host must independently verify read authorization and the actual
  /// opened file. A matching identity is not a filesystem permission.
  Future<bool> matchesBooks(
    LocalVolumeIdentitySource source,
    String directory,
  ) async {
    final canonical = await _canonical(directory);
    if (canonical == null || !p.equals(canonical, directory)) {
      return false;
    }
    final mount = await source.identify(canonical);
    if (mount == null || mount.identity != identity) {
      return false;
    }
    final root = await _canonical(mount.root);
    if (root == null || !_withinOrEqual(root, canonical) ||
        !p.equals(p.normalize(p.join(root, relativeBooks)), canonical)) {
      return false;
    }
    return _matches(source, canonical, root, identity);
  }

  /// Resolve only an unambiguous, currently mounted match. Does not inspect
  /// book files, scan directory contents, or create a new permission.
  Future<({String selection, String books})?> resolve(
    LocalVolumeIdentitySource source,
  ) async {
    final mounts = await source.mountsFor(identity);
    if (mounts.isEmpty || mounts.length > maxMountCandidates) {
      return null;
    }
    // Establish a unique matching root before consulting its folders.
    // A missing books folder must not disambiguate duplicate identities.
    String? matchingRoot;
    for (final mount in mounts) {
      if (mount.identity != identity) {
        continue;
      }
      final root = await _canonical(mount.root);
      if (root == null || !await _matches(source, root, root, identity)) {
        continue;
      }
      if (matchingRoot != null && !p.equals(matchingRoot, root)) {
        return null;
      }
      matchingRoot = root;
    }
    final root = matchingRoot;
    if (root == null) {
      return null;
    }
    final selection = p.normalize(p.join(root, relativeSelection));
    final books = p.normalize(p.join(root, relativeBooks));
    if (!_withinOrEqual(root, selection) || !_withinOrEqual(root, books) ||
        !await _matches(source, selection, root, identity) ||
        !await _matches(source, books, root, identity)) {
      return null;
    }
    return (selection: selection, books: books);
  }
}
