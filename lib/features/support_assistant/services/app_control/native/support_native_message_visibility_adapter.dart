import '../../../../../core/db/repositories/chat_repo.dart';
import '../../../models/support_app_action.dart';
import '../support_app_repair_runtime.dart';
import 'support_native_domain_sources.dart';

typedef _RetainedVisibility = ({
  String parent,
  ChatNativeVisibilityReceipt receipt,
  bool Function() current,
});

final class SupportNativeMessageVisibilityAdapter
    implements SupportAppActionAdapter {
  SupportNativeMessageVisibilityAdapter(this.sources);

  static const setAction = 'astoria_message_visibility_set';
  static const receiptsAction = 'astoria_message_visibility_receipts';
  static const undoAction = 'astoria_message_visibility_undo';
  final SupportNativeDomainSources sources;
  final _receipts = <String, _RetainedVisibility>{};
  bool _disposed = false;

  void dispose() {
    _disposed = true;
    _receipts.clear();
  }

  @override
  List<SupportAppActionDefinition> get definitions => [
    SupportAppActionDefinition(
      name: setAction,
      description:
          'Hide or show exactly one message in an already-loaded idle '
          'roleplay session. Only messages with no Collector, reconciliation '
          'or canon effects are supported. Requires native confirmation.',
      risk: SupportAppActionRisk.configuration,
      fields: {
        'sessionId': const SupportAppActionField.text(128),
        'messageId': const SupportAppActionField.text(128),
        'hidden': const SupportAppActionField.boolean(),
      },
      requiredFields: {'sessionId', 'messageId', 'hidden'},
    ),
    SupportAppActionDefinition(
      name: receiptsAction,
      description:
          'List retained conditional message visibility Undo handles '
          'from this Assistant conversation. No message bodies.',
      risk: SupportAppActionRisk.metadata,
      fields: {'offset': const SupportAppActionField.integer(0, 63)},
    ),
    SupportAppActionDefinition(
      name: undoAction,
      description:
          'Restore exactly the original message visibility using a '
          'retained handle, after fresh native confirmation and conflict checks.',
      risk: SupportAppActionRisk.configuration,
      fields: {
        'receipt': const SupportAppActionField.text(
          64,
          pattern: r'^visibility-[a-f0-9]{32}$',
        ),
      },
      requiredFields: {'receipt'},
    ),
  ];

  bool get _current =>
      !_disposed &&
      sources.isOriginalOwnerCurrent() &&
      sources.owners.isCurrent &&
      !sources.mutations.isDisposed;

  String? targetSession(
    String action,
    Map<String, Object?> arguments,
    SupportAppActionContext context,
  ) => switch (action) {
    setAction => arguments['sessionId'] as String?,
    undoAction => _retained(
      arguments['receipt'],
      context.sessionId,
    )?.receipt.sessionId,
    _ => null,
  };

  _RetainedVisibility? _retained(Object? handle, String parent) {
    final stored = _receipts[handle];
    return stored != null && stored.parent == parent && stored.current()
        ? stored
        : null;
  }

  @override
  Future<SupportAppPreparedAction?> prepare(
    String action,
    Map<String, Object?> arguments,
    SupportAppActionContext context,
  ) async {
    if (!_current || !context.current || context.domainRoot == null) {
      return null;
    }
    if (action == receiptsAction) return _list(arguments, context);
    final session = targetSession(action, arguments, context);
    if (session == null || session == context.sessionId) return null;
    final undo = action == undoAction;
    final saved = undo
        ? _retained(arguments['receipt'], context.sessionId)
        : null;
    if (undo && saved == null) return null;
    final message =
        saved?.receipt.messageId ?? arguments['messageId']! as String;
    final owner = sources.owners.existing(session);
    final port = owner?.visibility;
    final checkpoint = sources.mutations.sessionCheckpoint(session);
    final revision = sources.owners.revision;
    if (owner == null || port == null || checkpoint == null) return null;
    bool ownerCurrent() =>
        _current &&
        sources.owners.revision == revision &&
        identical(sources.owners.existing(session), owner);
    bool readCurrent() =>
        context.current &&
        ownerCurrent() &&
        !sources.mutations.isSessionPending(session) &&
        identical(sources.mutations.sessionCheckpoint(session), checkpoint) &&
        (saved?.current() ?? true);
    if (!readCurrent()) return null;
    final observed = await owner.queue.run(
      () => port.observe(session, message, readCurrent),
    );
    if (!readCurrent() ||
        observed == null ||
        observed.characterId != owner.characterId ||
        (saved != null && !saved.receipt.matches(observed))) {
      return null;
    }
    final hidden = saved?.receipt.beforeHidden ?? arguments['hidden']! as bool;
    if (observed.hidden == hidden) return null;
    final target = undo ? arguments['receipt']! as String : message;
    return SupportAppPreparedAction(
      target: target,
      observation: observed,
      observationIsCurrent: readCurrent,
      preview: {
        'sessionId': session,
        'messageId': message,
        'beforeHidden': observed.hidden,
        'afterHidden': hidden,
        'affectedRecords': 1,
        'preservesCollectorAndCanon': true,
        'bodyAccess': 'notGranted',
      },
      execute: (admitted) async {
        final operation = undo
            ? SupportAppDomainOperation.messageVisibilityUndo
            : SupportAppDomainOperation.messageVisibility;
        final publication = context.domainPublication(session);
        final event = sources.mutations.sessionCheckpoint(session);
        bool retainedCurrent() =>
            ownerCurrent() &&
            publication != null &&
            owner.queue.isCurrentPublication(publication) &&
            identical(sources.mutations.sessionCheckpoint(session), event);
        bool effectCurrent() =>
            admitted() &&
            retainedCurrent() &&
            context.domainEffectForSession(session) &&
            context.domainEffectForOperation(operation) &&
            context.domainEffectMatches(target, observed);
        if (publication == null || !effectCurrent()) {
          return SupportAppActionOutcome(SupportAppActionCode.stale);
        }
        try {
          final committed = await port.commit(
            observed: observed,
            hidden: hidden,
            current: effectCurrent,
            publication: publication,
            undo: saved?.receipt,
          );
          if (committed == null) {
            return SupportAppActionOutcome(SupportAppActionCode.conflict);
          }
          String? handle;
          if (undo) {
            _receipts.remove(target);
          } else if (retainedCurrent()) {
            handle = supportRepairOpaqueId('visibility');
            while (_receipts.length >= 64) {
              _receipts.remove(_receipts.keys.first);
            }
            _receipts[handle] = (
              parent: context.sessionId,
              receipt: committed.receipt,
              current: retainedCurrent,
            );
          }
          return SupportAppActionOutcome(
            SupportAppActionCode.completed,
            effect: SupportAppActionEffect.persisted,
            data: {
              'outcome': undo ? 'undone' : 'applied',
              'affectedRecords': 1,
              'hidden': hidden,
              'refreshPending': !committed.published,
              'receipt': ?handle,
            },
          );
        } on ChatNativeVisibilityStorageException {
          return SupportAppActionOutcome(
            SupportAppActionCode.storageUncertain,
            effect: SupportAppActionEffect.uncertain,
          );
        }
      },
    );
  }

  SupportAppPreparedAction _list(
    Map<String, Object?> arguments,
    SupportAppActionContext context,
  ) => SupportAppPreparedAction(
    target: 'native-retained-visibility-handles',
    observation: Object(),
    observationIsCurrent: () => _current && context.current,
    execute: (current) async {
      if (!current() || !_current) {
        return SupportAppActionOutcome(SupportAppActionCode.stale);
      }
      final offset = arguments['offset'] as int? ?? 0;
      final valid = _receipts.entries
          .where((e) => _retained(e.key, context.sessionId) != null)
          .toList();
      return SupportAppActionOutcome(
        SupportAppActionCode.completed,
        data: {
          'records': [
            for (final e in valid.skip(offset).take(16))
              {
                'receipt': e.key,
                'sessionId': e.value.receipt.sessionId,
                'messageId': e.value.receipt.messageId,
                'conditional': true,
              },
          ],
          'count': valid.length,
          'nextOffset': offset + 16 < valid.length ? offset + 16 : null,
        },
      );
    },
  );
}
