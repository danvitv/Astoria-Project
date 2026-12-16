import 'dart:convert';

import 'package:crypto/crypto.dart';

import 'chat_message.dart';

enum MemorySourceValidity { verified, unverified, invalid }

/// Evidence captured when a summary is generated, never inferred on import.
/// Session branches retain message identities, so originSessionId is descriptive.
class MemorySourceManifest {
  final int version;
  final String originSessionId;
  final List<MemorySourceStamp> messages;
  final bool invalidated;
  final String? _generatedTextHash;

  MemorySourceManifest({
    int version = 1,
    required String originSessionId,
    required List<MemorySourceStamp> messages,
    bool invalidated = false,
  }) : this._(
         null,
         version: version,
         originSessionId: originSessionId,
         messages: messages,
         invalidated: invalidated,
       );

  MemorySourceManifest._(
    this._generatedTextHash, {
    required this.version,
    required this.originSessionId,
    required List<MemorySourceStamp> messages,
    required this.invalidated,
  }) : messages = List.unmodifiable(messages);

  /// Called at the generation boundary only, after proving the actual request
  /// contained only fixed instructions and the messages in this manifest.
  MemorySourceManifest bindGeneratedText({
    required String title,
    required String content,
    required String ledgerRange,
    required List<String> keys,
  }) => MemorySourceManifest._(
    _textHash(title, content, ledgerRange, keys),
    version: version,
    originSessionId: originSessionId,
    messages: messages,
    invalidated: invalidated,
  );

  bool verifiesGeneratedText({
    required String title,
    required String content,
    required String ledgerRange,
    required List<String> keys,
  }) =>
      !invalidated &&
      _generatedTextHash != null &&
      _generatedTextHash == _textHash(title, content, ledgerRange, keys);

  String _textHash(
    String title,
    String content,
    String ledgerRange,
    List<String> keys,
  ) => sha256
      .convert(
        utf8.encode(
          jsonEncode([
            'bounded-memory-draft/v2',
            originSessionId,
            messages.map((message) => message.toJson()).toList(),
            title,
            content,
            ledgerRange,
            keys,
          ]),
        ),
      )
      .toString();

  factory MemorySourceManifest.capture(
    String sessionId,
    List<ChatMessage> messages,
    List<String> expectedIds,
  ) {
    if (expectedIds.isEmpty ||
        expectedIds.toSet().length != expectedIds.length ||
        messages.length != expectedIds.length ||
        messages.any((m) => !eligible(m)) ||
        messages.asMap().entries.any((e) => e.value.id != expectedIds[e.key])) {
      throw StateError(
        'Memory sources are missing, reordered, or unavailable.',
      );
    }
    return MemorySourceManifest(
      originSessionId: sessionId,
      messages: List.unmodifiable(messages.map(MemorySourceStamp.capture)),
    );
  }

  static bool eligible(ChatMessage message) =>
      !message.isHidden &&
      !message.isTyping &&
      !message.isError &&
      message.content.trim().isNotEmpty &&
      (message.role == 'user' || message.role == 'assistant');

  MemorySourceValidity validate(
    List<String> expectedIds,
    List<ChatMessage> history,
  ) {
    if (invalidated ||
        version != 1 ||
        messages.isEmpty ||
        messages.length != expectedIds.length ||
        expectedIds.toSet().length != expectedIds.length) {
      return MemorySourceValidity.invalid;
    }
    final indexes = <String, int>{};
    for (var i = 0; i < history.length; i++) {
      final id = history[i].id;
      indexes.update(id, (_) => -1, ifAbsent: () => i);
    }
    var previous = -1;
    for (var i = 0; i < messages.length; i++) {
      final stamp = messages[i];
      final index = indexes[stamp.messageId];
      if (stamp.messageId != expectedIds[i] ||
          index == null ||
          index <= previous ||
          !stamp.matches(history[index])) {
        return MemorySourceValidity.invalid;
      }
      previous = index;
    }
    return MemorySourceValidity.verified;
  }

  MemorySourceManifest invalidate() => MemorySourceManifest(
    version: version,
    originSessionId: originSessionId,
    messages: messages,
    invalidated: true,
  );

  /// Swipe indices are positional. Removing an earlier variation renumbers
  /// retained evidence; deleting the evidence itself permanently invalidates it.
  MemorySourceManifest removeVariation(
    String messageId,
    int swipeId,
    int? agentSwipeId,
  ) {
    var removed = invalidated;
    var renumbered = false;
    final shifted = messages
        .map((stamp) {
          if (stamp.messageId != messageId) return stamp;
          if (stamp.swipeId == swipeId &&
              (agentSwipeId == null || stamp.agentSwipeId == agentSwipeId)) {
            removed = true;
            return stamp;
          }
          final nextSwipe = agentSwipeId == null && stamp.swipeId > swipeId
              ? stamp.swipeId - 1
              : stamp.swipeId;
          final nextAgentSwipe =
              agentSwipeId != null &&
                  stamp.swipeId == swipeId &&
                  stamp.agentSwipeId > agentSwipeId
              ? stamp.agentSwipeId - 1
              : stamp.agentSwipeId;
          if (nextSwipe == stamp.swipeId &&
              nextAgentSwipe == stamp.agentSwipeId) {
            return stamp;
          }
          renumbered = true;
          return MemorySourceStamp(
            messageId: stamp.messageId,
            contentHash: stamp.contentHash,
            swipeId: nextSwipe,
            agentSwipeId: nextAgentSwipe,
          );
        })
        .toList(growable: false);
    if (!renumbered && removed == invalidated) return this;
    return MemorySourceManifest(
      version: version,
      originSessionId: originSessionId,
      messages: shifted,
      invalidated: removed,
    );
  }

  factory MemorySourceManifest.fromJson(Map<String, dynamic> json) {
    try {
      final rawMessages = json['messages'];
      if (rawMessages is! List) {
        throw const FormatException('Invalid source stamps');
      }
      return MemorySourceManifest._(
        json['generatedTextHash'] is String
            ? json['generatedTextHash'] as String
            : null,
        version: (json['version'] as num?)?.toInt() ?? 0,
        originSessionId: json['originSessionId'] as String? ?? '',
        messages: rawMessages
            .map(
              (e) => MemorySourceStamp.fromJson(
                Map<String, dynamic>.from(e as Map),
              ),
            )
            .toList(growable: false),
        invalidated: json['invalidated'] == true,
      );
    } catch (_) {
      return MemorySourceManifest(
        version: 0,
        originSessionId: json['originSessionId'] is String
            ? json['originSessionId'] as String
            : '',
        messages: const [],
        invalidated: true,
      );
    }
  }

  /// Registry source identity is the original v1 message evidence. An older
  /// client can round-trip this even when it discards newer text proof.
  Map<String, dynamic> toSourceIdentityJson() => {
    'version': version,
    'originSessionId': originSessionId,
    'messages': messages.map((m) => m.toJson()).toList(),
    'invalidated': invalidated,
  };

  bool sameSourceIdentity(MemorySourceManifest other) =>
      jsonEncode(toSourceIdentityJson()) ==
      jsonEncode(other.toSourceIdentityJson());

  Map<String, dynamic> toJson() => {
    ...toSourceIdentityJson(),
    if (_generatedTextHash != null) 'generatedTextHash': _generatedTextHash,
  };

  @override
  bool operator ==(Object other) =>
      other is MemorySourceManifest &&
      jsonEncode(toJson()) == jsonEncode(other.toJson());

  @override
  int get hashCode => jsonEncode(toJson()).hashCode;
}

class MemorySourceStamp {
  final String messageId;
  final int swipeId;
  final int agentSwipeId;
  final String contentHash;

  const MemorySourceStamp({
    required this.messageId,
    required this.swipeId,
    required this.agentSwipeId,
    required this.contentHash,
  });

  factory MemorySourceStamp.capture(ChatMessage message) => MemorySourceStamp(
    messageId: message.id,
    swipeId: message.swipeId,
    agentSwipeId: message.agentSwipeId,
    contentHash: fingerprint(message),
  );

  static String fingerprint(ChatMessage message) => sha256
      .convert(
        utf8.encode(
          jsonEncode({
            'role': message.role,
            'content': message.content,
            'time': message.time,
            'personaId': message.personaId,
            'personaName': message.personaName,
            'isHidden': message.isHidden,
            'imageHidden': message.imageHidden,
          }),
        ),
      )
      .toString();

  bool matches(ChatMessage message) =>
      MemorySourceManifest.eligible(message) &&
      message.id == messageId &&
      message.swipeId == swipeId &&
      message.agentSwipeId == agentSwipeId &&
      fingerprint(message) == contentHash;

  factory MemorySourceStamp.fromJson(Map<String, dynamic> json) =>
      MemorySourceStamp(
        messageId: json['messageId'] as String? ?? '',
        swipeId: (json['swipeId'] as num?)?.toInt() ?? -1,
        agentSwipeId: (json['agentSwipeId'] as num?)?.toInt() ?? -1,
        contentHash: json['contentHash'] as String? ?? '',
      );

  Map<String, dynamic> toJson() => {
    'messageId': messageId,
    'swipeId': swipeId,
    'agentSwipeId': agentSwipeId,
    'contentHash': contentHash,
  };
}
