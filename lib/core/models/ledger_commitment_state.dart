/// Narrative status, independent of the fact row's storage lifecycle.
/// A retracted row does not establish a cancelled commitment.
enum LedgerCommitmentState {
  open,
  fulfilled,
  cancelled,
  superseded,
  broken,
  historical;

  /// Read only the explicit format. Legacy prose, a bare predicate, and row
  /// lifecycle cannot establish the identity or status of a commitment.
  static ({String id, LedgerCommitmentState? state})? readExplicit({
    required String scopeKey,
    required String predicate,
  }) {
    final match = _scopePattern.firstMatch(scopeKey);
    if (match == null || match.end != scopeKey.length) return null;
    return (id: match.group(1)!, state: values.asNameMap()[predicate]);
  }

  static final _scopePattern = RegExp(
    r'^commitment:([a-z0-9][a-z0-9_-]{0,79})$',
  );
}
