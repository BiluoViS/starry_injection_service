// Workspace path normalization and binding lookup.
//
// This is the one place a workspace path is turned into a key, and the one
// place a path is matched against a binding. It lives in the planner rather
// than in a host adapter because every host would otherwise need its own copy:
// DSH knows a workspace id, Codex is keyed by the directory itself and hands
// over nothing but `cwd`. Two implementations of "which binding applies" would
// disagree, and the disagreement would surface as the wrong character card
// rather than as an error.
//
// Matching is by path *segment*, never by string prefix. `startsWith` would let
// `D:\Proj` claim `D:\Projects`, injecting one project's persona into another
// project's session -- a silent, plausible-looking wrong answer.

import 'package:path/path.dart' as p;

/// A workspace path reduced to a stable comparison key.
///
/// Holds the segments rather than a joined string because matching is a
/// segment-list prefix test; re-splitting a joined key on every comparison
/// would reintroduce the separator handling this type exists to settle.
class NormalizedWorkspacePath {
  const NormalizedWorkspacePath._({
    required this.key,
    required this.segments,
    required this.isWindows,
  });

  /// The canonical form stored in `workspace_bindings.normalized_path`.
  final String key;

  /// Root first, e.g. `['d:\\', 'starry-1.07', '_hook_probe']`.
  final List<String> segments;

  /// True when the path was interpreted with Windows semantics, which is what
  /// makes the key case-insensitive.
  final bool isWindows;

  @override
  bool operator ==(Object other) =>
      other is NormalizedWorkspacePath && other.key == key;

  @override
  int get hashCode => key.hashCode;

  @override
  String toString() => 'NormalizedWorkspacePath($key)';
}

/// Raised when a path cannot be reduced to a key.
///
/// Reported rather than coerced: a relative path has no single meaning without
/// a working directory, and guessing one would bind a workspace the user never
/// named.
class WorkspacePathNotNormalizable implements Exception {
  const WorkspacePathNotNormalizable({required this.path, required this.reason});

  final String path;
  final String reason;

  @override
  String toString() => 'WorkspacePathNotNormalizable($path): $reason';
}

/// Normalizes a workspace path into a comparison key.
///
/// The steps, in order: reject non-absolute input, resolve `.` and `..`,
/// unify separators, split into segments, drop a trailing separator (except at
/// a root), and -- on Windows only -- fold case.
///
/// Case folding is Windows-only on purpose. POSIX filesystems distinguish
/// `/home/Proj` from `/home/proj`, so folding there would merge two genuinely
/// different directories into one binding.
NormalizedWorkspacePath normalizeWorkspacePath(
  String path, {
  bool? windows,
}) {
  final raw = path.trim();
  if (raw.isEmpty) {
    throw const WorkspacePathNotNormalizable(
      path: '',
      reason: 'path is empty',
    );
  }

  final isWindows = windows ?? _looksWindows(raw);
  final context = p.Context(
    style: isWindows ? p.Style.windows : p.Style.posix,
  );

  if (!context.isAbsolute(raw)) {
    // `C:relative` reaches here too: it names a drive but is still relative to
    // that drive's current directory, so it cannot be a key.
    throw WorkspacePathNotNormalizable(
      path: path,
      reason: 'path must be absolute',
    );
  }

  final normalized = context.normalize(raw);
  final segments = context.split(normalized);
  if (segments.isEmpty) {
    throw WorkspacePathNotNormalizable(
      path: path,
      reason: 'path has no segments after normalization',
    );
  }

  // Checked against the *raw* split, not the normalized one. `normalize`
  // silently swallows a `..` that would climb past the root -- it turns
  // `D:\..\..\x` into `D:\x` -- so a post-normalization check can never see it.
  // Such a path does not name a real location, and quietly reinterpreting it as
  // a drive-root path would bind a directory the user never wrote.
  if (_climbsPastRoot(context, raw)) {
    throw WorkspacePathNotNormalizable(
      path: path,
      reason: 'path escapes its root',
    );
  }

  final folded = isWindows
      ? segments
            .map((segment) => segment.toLowerCase())
            .toList(growable: false)
      : List<String>.unmodifiable(segments);

  return NormalizedWorkspacePath._(
    key: context.joinAll(folded),
    segments: List<String>.unmodifiable(folded),
    isWindows: isWindows,
  );
}

/// Best-effort variant for stored rows, which can be malformed.
NormalizedWorkspacePath? tryNormalizeWorkspacePath(
  String path, {
  bool? windows,
}) {
  try {
    return normalizeWorkspacePath(path, windows: windows);
  } on WorkspacePathNotNormalizable {
    return null;
  }
}

/// True when [candidate] is [ancestor] or lives beneath it.
///
/// Compares segment lists, so `D:\Proj` does not contain `D:\Projects` even
/// though one string is a prefix of the other.
bool workspacePathContains(
  NormalizedWorkspacePath ancestor,
  NormalizedWorkspacePath candidate,
) {
  if (ancestor.segments.length > candidate.segments.length) return false;
  for (var index = 0; index < ancestor.segments.length; index++) {
    if (ancestor.segments[index] != candidate.segments[index]) return false;
  }
  return true;
}

/// One stored binding, reduced to what matching needs.
class WorkspaceBindingCandidate<T> {
  const WorkspaceBindingCandidate({required this.path, required this.value});

  final NormalizedWorkspacePath path;

  /// Whatever the caller wants back on a hit -- a profile id, a row, an entity.
  final T value;
}

/// The binding that applies to [path], or null when none does.
///
/// Picks the **longest** matching path so a nested binding wins over the
/// enclosing one: a user who binds `D:\Proj\subsite` specifically means the
/// subsite, not whatever `D:\Proj` carries.
WorkspaceBindingCandidate<T>? resolveWorkspaceBinding<T>(
  NormalizedWorkspacePath path,
  Iterable<WorkspaceBindingCandidate<T>> candidates,
) {
  WorkspaceBindingCandidate<T>? best;
  for (final candidate in candidates) {
    if (!workspacePathContains(candidate.path, path)) continue;
    if (best == null || candidate.path.segments.length > best.path.segments.length) {
      best = candidate;
    }
  }
  return best;
}

/// Whether a path string looks like Windows.
///
/// Only consulted when the caller does not say. Guessing is acceptable here
/// because both markers -- a drive letter and a UNC prefix -- are illegal as
/// the start of an absolute POSIX path, which always begins with `/`.
bool _looksWindows(String path) {
  if (path.startsWith(r'\\')) return true;
  if (path.startsWith('//')) return false;
  if (path.length >= 2 && path[1] == ':') {
    final letter = path.codeUnitAt(0);
    final isLetter =
        (letter >= 0x41 && letter <= 0x5A) || (letter >= 0x61 && letter <= 0x7A);
    if (isLetter) return true;
  }
  return false;
}

/// Whether resolving `..` against [raw] would step above its root.
///
/// Walks the raw segments keeping a depth counter, because that is the only way
/// to observe the climb: `Context.normalize` clamps at the root and reports
/// nothing.
bool _climbsPastRoot(p.Context context, String raw) {
  final segments = context.split(raw);
  if (segments.isEmpty) return false;
  var depth = 0;
  // The first segment is the root itself, which is not a step.
  for (final segment in segments.skip(1)) {
    if (segment == '.' || segment.isEmpty) continue;
    if (segment == '..') {
      if (depth == 0) return true;
      depth--;
      continue;
    }
    depth++;
  }
  return false;
}
