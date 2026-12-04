import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:glaze_flutter/core/db/app_db.dart';
import 'package:glaze_flutter/core/db/native_history/history_index_worker.dart';
import 'package:glaze_flutter/core/db/repositories/character_repo.dart';
import 'package:glaze_flutter/core/db/repositories/chat_repo.dart';
import 'package:glaze_flutter/core/db/repositories/persona_repo.dart';
import 'package:glaze_flutter/core/models/character.dart';
import 'package:glaze_flutter/core/models/chat_message.dart';
import 'package:glaze_flutter/core/state/chat_source_mutation_provider.dart';
import 'package:glaze_flutter/core/state/db_provider.dart';
import 'package:glaze_flutter/features/chat/chat_provider.dart';
import 'package:glaze_flutter/features/chat/chat_session_service.dart';

import 'new_session_timing.dart';

const _enabled = bool.fromEnvironment('CHAT_NEW_SESSION_PERF');
const _pairs = 8;
const _target = 'target';
const _greeting = 'Synthetic greeting';

void main() {
  test(
    'New Session on disposable Windows databases',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'astoria_new_session_',
      );
      try {
        final scenarios = [
          (name: 'small', archives: 0, sameCharacter: true),
          (name: 'large-target', archives: 32, sameCharacter: true),
          (name: 'large-unrelated', archives: 32, sameCharacter: false),
        ];
        for (final scenario in scenarios) {
          final fixture = File('${directory.path}/${scenario.name}.db');
          final info = await _seed(
            fixture,
            scenario.archives,
            scenario.sameCharacter,
          );
          final first = <Map<String, int>>[];
          final next = <Map<String, int>>[];
          for (var pair = 0; pair < _pairs; pair++) {
            final file = await fixture.copy('${directory.path}/sample.db');
            await _measurePair(file, first, next);
            await file.delete();
          }
          // ignore: avoid_print
          print(
            'NEW_SESSION ${jsonEncode({'scenario': scenario.name, 'os': Platform.operatingSystemVersion, 'dart': Platform.version.split(' ').first, 'mainDbBytes': await fixture.length(), ...info, 'targetOpeningMessages': 10, 'archivedMessages': scenario.archives * 1000, 'firstUs': first, 'nextUs': next})}',
          );
        }
      } finally {
        await directory.delete(recursive: true);
      }
    },
    skip: !_enabled || !Platform.isWindows,
    timeout: const Timeout(Duration(minutes: 5)),
  );
}

Future<Map<String, Object?>> _seed(
  File file,
  int archives,
  bool sameCharacter,
) async {
  final db = AppDatabase.fixedNativeFile(file);
  try {
    final characters = CharacterRepo(db);
    final chats = ChatRepo(db);
    // Prime the normal compatibility schema check during setup. Otherwise
    // first use of personas can ALTER TABLE on a pristine fixture, unlike an
    // established database that has already used this repository.
    await PersonaRepo(db).getAll();
    await characters.put(
      const Character(id: _target, name: 'Target', firstMes: _greeting),
    );
    await characters.put(const Character(id: 'archive', name: 'Archive'));
    Future<void> put(String owner, int index, int count) =>
        db.transaction(() async {
          final content = List.filled(
            128,
            'Synthetic archive message text. ',
          ).join();
          final inserted = await chats.insertIfAbsent(
            ChatSession(
              id: '${owner}_$index',
              characterId: owner,
              sessionIndex: index,
              messages: List.generate(
                count,
                (i) => ChatMessage(
                  id: 'm$i',
                  role: i.isEven ? 'assistant' : 'user',
                  content: '$i $content',
                  timestamp: 1700000000000 + i,
                ),
              ),
            ),
          );
          expect(inserted, isTrue);
        });
    await put(_target, 0, 10);
    for (var i = 1; i <= archives; i++) {
      await put(sameCharacter ? _target : 'archive', i, 1000);
    }
    final check = await db.customSelect('PRAGMA quick_check').getSingle();
    expect(check.data.values.single, 'ok');
    return {
      'sqlite': (await db.customSelect('SELECT sqlite_version()').getSingle())
          .data
          .values
          .single,
      'journal': (await db.customSelect('PRAGMA journal_mode').getSingle())
          .data
          .values
          .single,
      'schema': db.schemaVersion,
    };
  } finally {
    await db.close();
  }
}

Future<void> _measurePair(
  File file,
  List<Map<String, int>> first,
  List<Map<String, int>> next,
) async {
  final timer = NewSessionTiming();
  // Match the Windows background worker and single connection. The test-only
  // executor adds observers, and does not have the production native fence.
  final db = AppDatabase.forTesting(
    NativeDatabase.createInBackground(
      file,
      readPool: 0,
      setup: NativeHistoryIndexWorker.install,
    ).interceptWith(timer),
  );
  final container = ProviderContainer(
    overrides: [
      appDbProvider.overrideWithValue(db),
      chatRepoProvider.overrideWith((ref) {
        final mutations = ref.watch(chatSourceMutationRegistryProvider);
        return TimedChatRepo(
          db,
          timer,
          onMutationStarted: (sessionId) =>
              mutations.beginMutation(sessionId: sessionId),
        );
      }),
    ],
  );
  final provider = chatProvider(_target);
  final ids = <String>[];
  try {
    for (final samples in [first, next]) {
      timer.start();
      // Same await + notifier entry point as the screen's forceNewSession path.
      final old = (await container.read(provider.future)).session!;
      timer.initialReady = timer.now;
      await container.read(provider.notifier).createNewSession();
      final published = container.read(provider);
      samples.add(timer.finish());
      expect(published.isLoading, isFalse);
      final session = published.requireValue.session!;
      expect(session.id, isNot(old.id));
      expect(session.messages.single.content, _greeting);
      ids.add(session.id);
    }
  } finally {
    container.dispose();
    ChatSessionService.clearCache();
    await db.close();
  }
  final reopened = AppDatabase.fixedNativeFile(file);
  try {
    final repo = ChatRepo(reopened);
    final character = (await CharacterRepo(reopened).getById(_target))!;
    expect('${_target}_${character.currentSessionIndex}', ids.last);
    for (final id in ids) {
      expect((await repo.getById(id))?.messages.single.content, _greeting);
    }
  } finally {
    await reopened.close();
  }
}
