/// The path a permission request belongs to: project → channel → task.
///
/// A scope is a three-level PREFIX, not a bag of labels. A rule written at
/// one level covers requests at that level and every level below it; it
/// never covers a sibling. In particular a channel or task rule never
/// crosses a project boundary — a project name is part of the prefix.
///
/// Missing parents are normalized away: `PermissionScope(channel: 'x')`
/// is [PermissionScope.global], because a channel without a project would
/// otherwise be a hidden wildcard across every project in the world.
final class PermissionScope {
  const PermissionScope._({this.project, this.channel, this.task});

  /// The root scope: matches requests from any project, channel or task.
  static const PermissionScope global = PermissionScope._();

  /// A scope named by persistence/transport parts. Blank parts are
  /// treated as absent; a child part whose parent is absent is dropped.
  factory PermissionScope({String? project, String? channel, String? task}) {
    final p = _part(project);
    final c = p == null ? null : _part(channel);
    final t = c == null ? null : _part(task);
    if (p == null && c == null && t == null) return global;
    return PermissionScope._(project: p, channel: c, task: t);
  }

  factory PermissionScope.project(String project) =>
      PermissionScope(project: project);

  factory PermissionScope.channel(String project, String channel) =>
      PermissionScope(project: project, channel: channel);

  factory PermissionScope.task(String project, String channel, String task) =>
      PermissionScope(project: project, channel: channel, task: task);

  static String? _part(String? value) =>
      (value == null || value.trim().isEmpty) ? null : value;

  final String? project;
  final String? channel;
  final String? task;

  /// 0 for [global], 1 for project, 2 for channel, 3 for task. Used as
  /// the specificity key in rule precedence.
  int get depth => task != null
      ? 3
      : channel != null
      ? 2
      : project != null
      ? 1
      : 0;

  /// Whether a rule written at this scope covers a request at [other].
  /// Prefix-only: equality at every level this scope names, no wildcards
  /// at deeper levels and no crossing between projects.
  bool covers(PermissionScope other) {
    if (project == null) return true;
    if (project != other.project) return false;
    if (channel == null) return true;
    if (channel != other.channel) return false;
    if (task == null) return true;
    return task == other.task;
  }

  @override
  bool operator ==(Object other) =>
      other is PermissionScope &&
      other.project == project &&
      other.channel == channel &&
      other.task == task;

  @override
  int get hashCode => Object.hash(project, channel, task);

  @override
  String toString() => switch (depth) {
    0 => 'PermissionScope(global)',
    1 => 'PermissionScope(project: $project)',
    2 => 'PermissionScope(project: $project, channel: $channel)',
    _ => 'PermissionScope(project: $project, channel: $channel, task: $task)',
  };
}
