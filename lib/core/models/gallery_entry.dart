import 'package:freezed_annotation/freezed_annotation.dart';

import '../utils/platform_paths.dart';

part 'gallery_entry.freezed.dart';
part 'gallery_entry.g.dart';

@freezed
abstract class GalleryEntry with _$GalleryEntry {
  const factory GalleryEntry({
    required String id,
    required String characterId,
    required String imagePath,
    String? label,
    @Default(0) int createdAt,
  }) = _GalleryEntry;

  factory GalleryEntry.fromJson(Map<String, dynamic> json) =>
      _$GalleryEntryFromJson(json);
}

/// Give the destination its own editable gallery entries, retaining the same
/// media paths. The entry owner is the card whose gallery may be changed.
List<GalleryEntry> linkGallery(
  List<GalleryEntry> entries,
  String characterId,
) => [for (final entry in entries) entry.copyWith(characterId: characterId)];

/// A managed image's portable path also identifies its shared cloud binary.
/// Never turn an arbitrary path from a remote payload into a write destination.
String? managedGalleryPath(String path, String entryId) {
  final parts = relativeGlazeFilePath(path).split('/');
  if (parts.length != 3 || parts.first != 'gallery') return null;
  final owner = parts[1];
  final file = parts.last;
  final dot = file.lastIndexOf('.');
  if (!RegExp(r'^[\w-]+$').hasMatch(owner) ||
      !RegExp(r'^[\w.-]+$').hasMatch(file) ||
      dot <= 0 ||
      file.substring(0, dot) != entryId ||
      !RegExp(r'^[a-zA-Z0-9]+$').hasMatch(file.substring(dot + 1))) {
    return null;
  }
  return parts.join('/');
}

/// Legacy/self-owned gallery paths are device-local and may have been rebased
/// or extension-probed. Only a link to a different owner is authored identity.
String? sharedGalleryAsset(Object? path, Object? entryId, Object? cardId) {
  if (path is! String || entryId is! String || cardId is! String) return null;
  final managed = managedGalleryPath(path, entryId);
  return managed == null || managed.startsWith('gallery/$cardId/')
      ? null
      : managed;
}
