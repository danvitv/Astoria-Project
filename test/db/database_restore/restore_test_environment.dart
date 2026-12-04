import 'dart:io';

// Resolve the runner's scratch directory before making test-owned children.
// Native restore correctly rejects junctions when pinning ancestors.
final restoreTestScratchPath = Directory.systemTemp.resolveSymbolicLinksSync();

Directory get restoreTestScratchRoot => Directory(restoreTestScratchPath);

// Keep exact expectations independent of the compiled database under test.
const restoreTestSchemaVersion = 149;
const restoreTestTableCount = 77;
