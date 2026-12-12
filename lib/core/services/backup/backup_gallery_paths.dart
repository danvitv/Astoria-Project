import 'dart:convert';

import 'package:path/path.dart' as p;

import '../../models/gallery_entry.dart';

/// Keep the row's order, labels and ownership, rebasing only managed paths.
void makeBackupGalleryPathsPortable(
  Map<String, dynamic> row, {
  String? baseDir,
}) {
  final json = row['gallery_json'];
  if (json is! String || json.isEmpty) return;
  try {
    final entries = jsonDecode(json);
    if (entries is! List) return;
    var changed = false;
    for (final entry in entries.whereType<Map<String, dynamic>>()) {
      final path = entry['imagePath'];
      final id = entry['id'];
      if (path is! String || id is! String) continue;
      final relative = baseDir != null && p.isWithin(baseDir, path)
          ? p.relative(path, from: baseDir)
          : path;
      final managed = managedGalleryPath(relative, id);
      if (managed != null && managed != path) {
        entry['imagePath'] = managed;
        changed = true;
      }
    }
    if (changed) row['gallery_json'] = jsonEncode(entries);
  } on FormatException {
    // Do not discard the card if historical metadata is malformed.
  }
}
