import 'permission_decision.dart';
import 'permission_kind.dart';
import 'permission_policy.dart';
import 'permission_request.dart';
import 'permission_scope.dart';

/// What a scoped rule does when it matches.
///
/// [deny] is a VETO, not a soft deny: it is a durable record that a human
/// refused this class of request and it beats every allow rule, no matter
/// how specific the allow is. That is what makes revocation reliable —
/// removing a grant can uncover a broader grant, but a veto cannot.
enum PermissionRuleEffect { allow, deny }

/// One durable rule: "for [kinds] at [scope], answer [effect]".
///
/// Rules are identity-bearing ([id]) so a human can name the exact rule
/// they granted and revoke it later. [scope] is inherited by descendants
/// via [PermissionScope.covers]; [kinds] is closed (an empty set matches
/// nothing — there is no implicit "all kinds" wildcard).
final class ScopedPermissionRule {
  const ScopedPermissionRule({
    required this.id,
    required this.scope,
    required this.kinds,
    required this.effect,
    this.allowScope = PermissionGrantScope.session,
    this.reason,
  });

  /// Stable, unique key. A store replaces the rule with this id.
  final String id;
  final PermissionScope scope;
  final Set<PermissionKind> kinds;
  final PermissionRuleEffect effect;

  /// How far an ALLOW from this rule carries. Ignored for a veto.
  final PermissionGrantScope allowScope;

  /// Audit line for a veto (rendered verbatim in [PermissionDeny]).
  final String? reason;

  bool get isVeto => effect == PermissionRuleEffect.deny;

  /// Whether this rule covers [request]. Pure and total.
  bool matches(PermissionRequest request) =>
      scope.covers(request.scope) && kinds.contains(request.kind);

  @override
  bool operator ==(Object other) =>
      other is ScopedPermissionRule &&
      other.id == id &&
      other.scope == scope &&
      other.effect == effect &&
      other.allowScope == allowScope &&
      other.reason == reason &&
      _sameKinds(other.kinds, kinds);

  @override
  int get hashCode {
    final names = kinds.map((kind) => kind.wireName).toList()..sort();
    return Object.hash(
      id,
      scope,
      effect,
      allowScope,
      reason,
      Object.hashAll(names),
    );
  }

  @override
  String toString() =>
      'ScopedPermissionRule($id, ${effect.name}, $scope, ${kinds.length} kinds)';

  static bool _sameKinds(Set<PermissionKind> a, Set<PermissionKind> b) =>
      a.length == b.length && a.containsAll(b);
}

/// A frozen rule set — the pure decider.
///
/// Precedence, in order:
///
/// 1. Any matching VETO denies. Deny dominates allow at every depth.
/// 2. Otherwise the most specific matching ALLOW wins.
/// 3. Nothing matched → ESCALATE. `ask` stays the safe default; this
///    set never invents an allow for an uncovered request.
///
/// Among equally specific rules the lexicographically smallest [id]
/// wins, so the answer does not depend on list order or persistence
/// order. Pass an unmodifiable list when constructing one directly.
final class ScopedPermissionRuleSet implements PermissionPolicy {
  const ScopedPermissionRuleSet([this.rules = const []]);

  final List<ScopedPermissionRule> rules;

  @override
  PermissionDecision decide(PermissionRequest request) {
    final matching = rules.where((rule) => rule.matches(request));
    final veto = _mostSpecific(matching.where((rule) => rule.isVeto));
    if (veto != null) {
      return PermissionDeny(veto.reason ?? 'vetoed by rule ${veto.id}');
    }
    final allow = _mostSpecific(matching.where((rule) => !rule.isVeto));
    if (allow != null) return PermissionAllow(allow.allowScope);
    return const PermissionEscalate(
      to: 'user',
      reason: 'no scoped rule matches',
    );
  }

  /// Deepest scope first; ties broken by id. Never returns null on an
  /// empty iterable, never depends on iteration order.
  static ScopedPermissionRule? _mostSpecific(
    Iterable<ScopedPermissionRule> candidates,
  ) {
    ScopedPermissionRule? best;
    for (final rule in candidates) {
      if (best == null ||
          rule.scope.depth > best.scope.depth ||
          (rule.scope.depth == best.scope.depth &&
              rule.id.compareTo(best.id) < 0)) {
        best = rule;
      }
    }
    return best;
  }
}

/// Mutable home for human grants, vetoes and revocations.
///
/// The store is where consent surfaces write. Deciding still goes
/// through the frozen [ScopedPermissionRuleSet], so grants are data and
/// the precedence law cannot be edited at call time.
final class ScopedPermissionRuleStore implements PermissionPolicy {
  ScopedPermissionRuleStore({Iterable<ScopedPermissionRule>? rules})
    : _rules = <ScopedPermissionRule>[...(rules ?? const [])];

  final List<ScopedPermissionRule> _rules;

  /// Insertion-ordered snapshot. Mutating it has no effect on the store.
  List<ScopedPermissionRule> get rules => List.unmodifiable(_rules);

  /// Add a rule, replacing any earlier rule with the same [id].
  void put(ScopedPermissionRule rule) {
    _rules.removeWhere((existing) => existing.id == rule.id);
    _rules.add(rule);
  }

  /// Record a human veto. An allow rule cannot be used as a veto.
  void veto(ScopedPermissionRule rule) {
    if (!rule.isVeto) {
      throw ArgumentError.value(rule.effect, 'rule.effect', 'veto needs deny');
    }
    put(rule);
  }

  /// Revoke one rule by id. `true` when a rule was removed. Revoking an
  /// allow falls back to `ask` (or to a broader allow); revoking a veto
  /// uncovers the allow beneath it.
  bool revoke(String ruleId) {
    final before = _rules.length;
    _rules.removeWhere((rule) => rule.id == ruleId);
    return _rules.length != before;
  }

  @override
  PermissionDecision decide(PermissionRequest request) =>
      ScopedPermissionRuleSet(_rules).decide(request);
}
