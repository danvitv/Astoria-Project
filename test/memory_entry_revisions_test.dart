import 'dart:convert';

import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:glaze_flutter/core/db/app_db.dart';
import 'package:glaze_flutter/core/db/repositories/memory_book_repo.dart';
import 'package:glaze_flutter/core/db/repositories/memory_event_registry_repo.dart';
import 'package:glaze_flutter/core/models/chat_message.dart';
import 'package:glaze_flutter/core/models/memory_book.dart';
import 'package:glaze_flutter/core/models/memory_entry_revisions.dart';
import 'package:glaze_flutter/core/models/memory_source_manifest.dart';
import 'package:glaze_flutter/core/state/db_provider.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final legacy = MemoryEntry(
    id: 'memory_1',
    title: 'Camp',
    content: 'Mara waits in camp.',
    keys: ['Mara'],
  );

  test(
    'legacy JSON gets a synthetic active revision without changing text',
    () {
      final decoded = MemoryEntry.fromJson(
        jsonDecode(jsonEncode(legacy.toJson())) as Map<String, dynamic>,
      );
      expect(decoded.activeRevisionId, 'memory_1:r1');
      expect(decoded.revisions, hasLength(1));
      expect(decoded.revisions.single.reason, 'imported_legacy');
      expect(
        MemoryEntryRevisions.matchesText(decoded, decoded.revisions.single),
        isTrue,
      );
    },
  );

  test(
    'editing appends a revision and restoring old text appends another one',
    () {
      final initial = MemoryEntryRevisions.initialize(legacy);
      final edited = MemoryEntryRevisions.prepare(
        initial.copyWith(content: 'Mara left the camp.'),
        initial,
        author: 'user',
        reason: 'manual_edit',
        reviewer: 'user',
      );
      final restored = MemoryEntryRevisions.prepare(
        MemoryEntryRevisions.restoreText(edited, initial.revisions.single),
        edited,
        author: 'user',
        reason: 'restore_revision',
        reviewer: 'user',
      );

      expect(edited.revisions, hasLength(2));
      expect(edited.activeRevisionId, edited.revisions.last.id);
      expect(edited.revisions.first.content, 'Mara waits in camp.');
      expect(restored.revisions, hasLength(3));
      expect(restored.content, 'Mara waits in camp.');
      expect(restored.revisions[1].content, 'Mara left the camp.');
      expect(restored.revisions.last.reason, 'restore_revision');
    },
  );

  group('read-time generated proof recovery', () {
    final source = const ChatMessage(id: 'm1', role: 'user', content: 'Camp.');
    final reply = const ChatMessage(
      id: 'm2',
      role: 'assistant',
      content: 'Dawn.',
      swipeId: 2,
      agentSwipeId: 1,
    );
    final manifest = MemorySourceManifest.capture(
      'parent',
      [source, reply],
      ['m1', 'm2'],
    );
    final proof = manifest.bindGeneratedText(
      title: legacy.title,
      content: legacy.content,
      ledgerRange: 'day 1',
      keys: legacy.keys,
    );
    final entry = MemoryEntryRevisions.initialize(
      legacy.copyWith(
        id: 'memory_1@fork',
        ledgerRange: 'day 1',
        keyParagraphs: const {
          'Mara': [0],
        },
        messageIds: const ['m1', 'm2'],
        sourceManifest: proof,
      ),
      reason: 'approved_generation',
    );
    final revision = entry.revisions.single;
    final missing = entry.copyWith(sourceManifest: manifest);

    Map<String, dynamic> encode(MemoryEntry value) =>
        jsonDecode(jsonEncode(value.toJson())) as Map<String, dynamic>;

    test('recovers exactly the missing proof without mutating input', () {
      final json = encode(missing);
      expect(MemoryEntry.fromJson(json), entry);
      expect(json, encode(missing));
    });

    for (final (label, value) in [
      ('absent manifest', missing.copyWith(sourceManifest: null)),
      (
        'invalidated live manifest',
        missing.copyWith(sourceManifest: manifest.invalidate()),
      ),
      (
        'changed swipe',
        missing.copyWith(
          sourceManifest: manifest.removeVariation('m2', 0, null),
        ),
      ),
      (
        'changed agent swipe',
        missing.copyWith(sourceManifest: manifest.removeVariation('m2', 2, 0)),
      ),
      (
        'changed origin',
        missing.copyWith(
          sourceManifest: MemorySourceManifest(
            originSessionId: 'other',
            messages: manifest.messages,
          ),
        ),
      ),
      ('changed message order', missing.copyWith(messageIds: ['m2', 'm1'])),
      ('changed paragraph mapping', missing.copyWith(keyParagraphs: {})),
      ('changed text', missing.copyWith(content: 'Edited.')),
      ('no active revision', missing.copyWith(activeRevisionId: null)),
      ('ambiguous revision', missing.copyWith(revisions: [revision, revision])),
      (
        'non-active approval',
        missing.copyWith(
          activeRevisionId: 'manual:r2',
          revisions: [
            revision,
            revision.copyWith(
              id: 'manual:r2',
              version: 2,
              reason: 'manual_edit',
            ),
          ],
        ),
      ),
      (
        'non-generation revision',
        missing.copyWith(revisions: [revision.copyWith(reason: 'manual_edit')]),
      ),
      (
        'missing revision proof',
        missing.copyWith(
          revisions: [revision.copyWith(sourceManifest: manifest)],
        ),
      ),
      (
        'invalidated revision proof',
        missing.copyWith(
          revisions: [revision.copyWith(sourceManifest: proof.invalidate())],
        ),
      ),
      (
        'stale proof with equal text',
        missing.copyWith(
          content: 'Edited.',
          revisions: [revision.copyWith(content: 'Edited.')],
        ),
      ),
    ]) {
      test('leaves $label unchanged', () {
        expect(MemoryEntry.fromJson(encode(value)), value);
      });
    }

    test('does not replace a present malformed or incorrect hash', () {
      for (final value in [null, 42, 'incorrect']) {
        final json = encode(missing);
        final top = json['sourceManifest'] as Map<String, dynamic>;
        top['generatedTextHash'] = value;
        expect(
          MemoryEntry.fromJson(json).sourceManifest,
          MemorySourceManifest.fromJson(top),
        );
      }
    });
  });

  group('durable editor operation', () {
    late AppDatabase db;
    late ProviderContainer container;
    late MemoryBookRepo repo;
    const source = ChatMessage(
      id: 'm1',
      role: 'user',
      content: 'The camp is north.',
      time: 'day 12',
    );

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      db = AppDatabase.forTesting(NativeDatabase.memory());
      container = ProviderContainer(
        overrides: [appDbProvider.overrideWithValue(db)],
      );
      repo = container.read(memoryBookRepoProvider);
      await container
          .read(chatRepoProvider)
          .put(
            const ChatSession(
              id: 'session',
              characterId: 'character',
              sessionIndex: 1,
              messages: [source],
            ),
          );
      await repo.put(
        MemoryBook(id: 'book', sessionId: 'session', entries: [legacy]),
      );
    });

    tearDown(() async {
      container.dispose();
      await db.close();
    });

    test('revision is durable and stale editor cannot overwrite it', () async {
      final first = (await repo.getBySessionId('session'))!.entries.single;
      final revised = await repo.reviseEntry(
        sessionId: 'session',
        expected: first,
        proposed: first.copyWith(content: 'Mara leaves at dawn.'),
      );
      expect(revised, isNotNull);
      expect(revised!.revisions, hasLength(2));
      expect(revised.revisions.last.author, 'user');
      expect(revised.revisions.last.reviewer, 'user');
      expect(revised.revisions.last.reviewedAt, isNotNull);
      expect(revised.revisions.first.content, legacy.content);

      await expectLater(
        repo.reviseEntry(
          sessionId: 'session',
          expected: first,
          proposed: first.copyWith(content: 'Stale editor wins.'),
        ),
        throwsStateError,
      );
      final stored = (await repo.getBySessionId('session'))!.entries.single;
      expect(stored.content, 'Mara leaves at dawn.');
      expect(stored.revisions, hasLength(2));
    });

    test(
      'deletion invalidates accepted event provenance in the same write',
      () async {
        final manifest = MemorySourceManifest.capture(
          'session',
          [source],
          const ['m1'],
        );
        final current = MemoryEntry(
          id: 'source-memory',
          title: 'Camp',
          content: 'Mara waits in camp.',
          messageIds: const ['m1'],
          sourceManifest: manifest,
          activeRevisionId: 'source-memory:r1',
          revisions: [
            MemoryEntryRevision(
              id: 'source-memory:r1',
              version: 1,
              title: 'Camp',
              content: 'Mara waits in camp.',
              messageIds: const ['m1'],
              sourceManifest: manifest,
              createdAt: 1,
            ),
          ],
        );
        await repo.put(
          MemoryBook(id: 'book', sessionId: 'session', entries: [current]),
        );
        final acceptedEntry = (await repo.getBySessionId(
          'session',
        ))!.entries.single;
        final sourceInput = MemoryEventSourceInput(
          id: 'source-1',
          memoryEntryId: acceptedEntry.id,
          revisionId: acceptedEntry.activeRevisionId!,
          fingerprint: MemoryEventRegistryRepo.sourceFingerprint(
            acceptedEntry.revisions.last,
            sourceSwipeId: acceptedEntry.sourceSwipeId,
            sourceAgentSwipeId: acceptedEntry.sourceAgentSwipeId,
          ),
          messageIds: acceptedEntry.messageIds,
          sourceSwipeId: acceptedEntry.sourceSwipeId,
          sourceAgentSwipeId: acceptedEntry.sourceAgentSwipeId,
        );
        final registry = MemoryEventRegistryRepo(db);
        expect(
          await registry.accept(
            event: MemoryEventInput(
              id: 'event-1',
              sessionId: 'session',
              branchId: 'session',
              kind: 'promise',
              description: 'Mara waits in camp.',
              state: 'open',
              sources: [sourceInput],
            ),
            isCurrent: () => true,
          ),
          isTrue,
        );
        final secondSource = MemoryEventSourceInput(
          id: 'source-2',
          memoryEntryId: sourceInput.memoryEntryId,
          revisionId: sourceInput.revisionId,
          fingerprint: sourceInput.fingerprint,
          messageIds: sourceInput.messageIds,
          sourceSwipeId: sourceInput.sourceSwipeId,
          sourceAgentSwipeId: sourceInput.sourceAgentSwipeId,
        );
        expect(
          await registry.accept(
            event: MemoryEventInput(
              id: 'event-2',
              sessionId: 'session',
              branchId: 'session',
              kind: 'result',
              description: 'Mara left the camp.',
              state: 'completed',
              sources: [secondSource],
            ),
            links: const [
              MemoryEventLinkInput(
                id: 'link-1',
                fromEventId: 'event-2',
                toEventId: 'event-1',
                relation: 'fulfills',
              ),
            ],
            isCurrent: () => true,
          ),
          isTrue,
        );

        await repo.deleteEntry(sessionId: 'session', entryId: acceptedEntry.id);

        final invalidations = await registry.getInvalidations(
          sessionId: 'session',
          branchId: 'session',
        );
        expect(
          invalidations
              .where((row) => row.targetType == 'event')
              .map((row) => row.targetId),
          containsAll(['event-1', 'event-2']),
        );
        expect(
          invalidations
              .where((row) => row.targetType == 'link')
              .map((row) => row.targetId),
          contains('link-1'),
        );
        expect(
          (await registry.getActiveEvents(
            sessionId: 'session',
            branchId: 'session',
          )),
          isEmpty,
        );
      },
    );

    test('unchanged full-book saves retain revision history', () async {
      final first = (await repo.getBySessionId('session'))!;
      expect(first.entries.single.revisions, hasLength(1));
      await repo.put(first);
      final stored = (await repo.getBySessionId('session'))!;
      expect(stored.entries.single.revisions, hasLength(1));
      expect(stored.entries.single.activeRevisionId, 'memory_1:r1');
    });

    test('rewriting an existing snapshot is rejected atomically', () async {
      final book = (await repo.getBySessionId('session'))!;
      final entry = book.entries.single;
      final forged = entry.copyWith(
        revisions: [entry.revisions.single.copyWith(content: 'Rewritten past')],
      );
      await expectLater(
        repo.put(book.copyWith(entries: [forged])),
        throwsStateError,
      );
      expect((await repo.getBySessionId('session'))!.entries.single, entry);
      expect(MemoryEntryRevisions.isUsable(forged), isFalse);
    });

    test(
      'restoring identical text still records the reviewed action',
      () async {
        final entry = (await repo.getBySessionId('session'))!.entries.single;
        final restored = await repo.restoreEntryRevision(
          sessionId: 'session',
          expected: entry,
          revisionId: entry.activeRevisionId!,
        );
        expect(restored!.revisions, hasLength(2));
        expect(restored.content, entry.content);
        expect(restored.revisions.first, entry.revisions.single);
      },
    );

    test(
      'branch copies retain snapshots and append independent history',
      () async {
        final book = (await repo.getBySessionId('session'))!;
        final qualified = MemoryEntryRevisions.initialize(
          legacy.copyWith(
            id: 'generated',
            messageIds: const ['m1'],
            sourceManifest:
                MemorySourceManifest.capture(
                  'session',
                  [source],
                  ['m1'],
                ).bindGeneratedText(
                  title: legacy.title,
                  content: legacy.content,
                  ledgerRange: '',
                  keys: legacy.keys,
                ),
          ),
          reason: 'approved_generation',
        );
        await repo.put(book.copyWith(entries: [qualified]));
        await container
            .read(chatRepoProvider)
            .put(
              const ChatSession(
                id: 'branch',
                characterId: 'character',
                sessionIndex: 2,
                messages: [source],
              ),
            );
        await repo.copyForSessionBranch(
          fromSessionId: 'session',
          toSessionId: 'branch',
          messageIds: {'m1'},
        );
        final original = (await repo.getBySessionId('session'))!.entries.single;
        final branch = (await repo.getBySessionId('branch'))!.entries.single;
        expect(branch.revisions, original.revisions);
        final edited = await repo.reviseEntry(
          sessionId: 'branch',
          expected: branch,
          proposed: branch.copyWith(content: 'Only in branch'),
        );
        expect(edited!.revisions, hasLength(2));
        expect(
          (await repo.getBySessionId('session'))!.entries.single,
          original,
        );
      },
    );

    test(
      'restoring a revision appends instead of moving the active pointer back',
      () async {
        final first = (await repo.getBySessionId('session'))!.entries.single;
        final edited = await repo.reviseEntry(
          sessionId: 'session',
          expected: first,
          proposed: first.copyWith(content: 'Mara leaves at dawn.'),
        );
        final restored = await repo.restoreEntryRevision(
          sessionId: 'session',
          expected: edited!,
          revisionId: edited.revisions.first.id,
        );
        expect(restored!.revisions, hasLength(3));
        expect(restored.content, legacy.content);
        expect(restored.activeRevisionId, restored.revisions.last.id);
        expect(restored.revisions[1].content, 'Mara leaves at dawn.');
        expect(restored.revisions.last.reason, 'restore_revision');
      },
    );

    test(
      'legacy-shaped update appends instead of bypassing the history',
      () async {
        final first = (await repo.getBySessionId('session'))!.entries.single;
        final updated = first.copyWith(content: 'Changed through updateEntry.');
        expect(
          await repo.updateEntry(
            sessionId: 'session',
            entryId: first.id,
            updated: MemoryEntry(
              id: updated.id,
              title: updated.title,
              content: updated.content,
              keys: updated.keys,
            ),
          ),
          isTrue,
        );
        final stored = (await repo.getBySessionId('session'))!.entries.single;
        expect(stored.revisions, hasLength(2));
        expect(stored.content, updated.content);
      },
    );
  });
}
