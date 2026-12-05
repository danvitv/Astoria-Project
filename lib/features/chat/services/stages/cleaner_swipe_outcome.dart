/// What to persist after a cleaner run that was not aborted.
enum CleanerSwipeOutcome {
  cleaned,
  partial,
  useOriginal,
  noSwipeAction;

  static CleanerSwipeOutcome resolve({
    required bool wasCleaned,
    required String status,
    required String streamedText,
    required bool hasPreparedSwipe,
  }) {
    if (wasCleaned) return cleaned;
    if (status == 'ok') return useOriginal;
    if (streamedText.trim().isNotEmpty) return partial;
    if (status == 'skipped' || hasPreparedSwipe) return useOriginal;
    return noSwipeAction;
  }
}
