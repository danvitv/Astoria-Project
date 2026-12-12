import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:glaze_flutter/core/db/app_db.dart';
import 'package:glaze_flutter/core/db/repositories/character_repo.dart';
import 'package:glaze_flutter/core/models/character.dart';
import 'package:glaze_flutter/core/models/gallery_entry.dart';
import 'package:glaze_flutter/core/services/gallery_service.dart';
import 'package:glaze_flutter/core/services/image_storage_service.dart';

void main() {
  test('unlinking a variant leaves its source image readable', () async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final dir = await Directory.systemTemp.createTemp('gallery_links_');
    addTearDown(() => dir.delete(recursive: true));
    final repo = CharacterRepo(db);
    final service = GalleryService(repo, ImageStorageService(dir.path));
    await repo.put(const Character(id: 'source', name: 'Source'));
    await repo.put(const Character(id: 'variant', name: 'Rewrite'));
    final entry = await service.addImageBytes('source', [1, 2, 3], 'png');
    final file = File(entry.imagePath);
    final link = entry.copyWith(
      imagePath: 'gallery/source/${entry.id}.png',
      characterId: 'variant',
    );
    await repo.updateGallery('variant', [link]);

    await service.deleteImage('variant', entry.id);
    expect(await service.getGallery('variant'), isEmpty);
    expect(await service.getGallery('source'), [entry]);
    expect(await file.readAsBytes(), [1, 2, 3]);

    await repo.updateGallery('variant', [link]);
    await repo.delete('source');
    await service.cleanUnlinkedFiles([entry]);
    expect(await file.readAsBytes(), [1, 2, 3]);
    expect(await service.getGallery('variant'), [link]);

    await service.deleteImage('variant', entry.id);
    expect(await service.getGallery('variant'), isEmpty);
    expect(await file.exists(), isFalse);
  });

  test('only portable managed paths can identify a shared binary', () {
    expect(
      managedGalleryPath('gallery/source/photo.png', 'photo'),
      'gallery/source/photo.png',
    );
    expect(managedGalleryPath('gallery/../photo.png', 'photo'), isNull);
    expect(managedGalleryPath('gallery/source/other.png', 'photo'), isNull);
  });

  test(
    'gallery path CAS preserves removals, edits, additions and order',
    () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final repo = CharacterRepo(db);
      const card = Character(id: 'card', name: 'Card');
      GalleryEntry make(String id) => GalleryEntry(
        id: id,
        characterId: card.id,
        imagePath: 'gallery/card/$id.png',
      );
      final retained = make('same');
      final removed = make('removed');
      final edited = make('edited');
      final latest = [
        edited.copyWith(label: 'Edited'),
        make('added'),
        retained,
      ];
      await repo.put(card.copyWith(gallery: [retained, removed, edited]));
      await repo.updateGallery(card.id, latest);
      await repo.updateMatchingGalleryPaths(card.id, {
        for (final stale in [retained, removed, edited])
          stale: 'gallery/card/${stale.id}.webp',
      });
      expect((await repo.getById(card.id))!.gallery, [
        latest[0],
        latest[1],
        retained.copyWith(imagePath: 'gallery/card/same.webp'),
      ]);
    },
  );
}
