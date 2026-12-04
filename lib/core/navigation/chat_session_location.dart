/// The numeric query keeps older links/clients usable; current clients use
/// the exact session ID because two synced chats can share a display index.
String chatSessionLocation(
  String characterId,
  String sessionId,
  int sessionIndex,
) => Uri(
  pathSegments: ['', 'chat', characterId],
  queryParameters: {'session': '$sessionIndex', 'sessionId': sessionId},
).toString();
