import 'package:test/test.dart';
import 'package:xsoulspace_permission_core/xsoulspace_permission_core.dart';

PermissionRequest req(PermissionKind kind, PermissionScope scope) =>
    PermissionRequest(id: 'r', title: 't', kind: kind, scope: scope);

ScopedPermissionRule allow(
  String id,
  PermissionScope scope,
  Set<PermissionKind> kinds, [
  PermissionGrantScope grantScope = PermissionGrantScope.session,
]) => ScopedPermissionRule(
  id: id,
  scope: scope,
  kinds: kinds,
  effect: PermissionRuleEffect.allow,
  allowScope: grantScope,
);

ScopedPermissionRule vetoOf(
  String id,
  PermissionScope scope,
  Set<PermissionKind> kinds, [
  String? reason,
]) => ScopedPermissionRule(
  id: id,
  scope: scope,
  kinds: kinds,
  effect: PermissionRuleEffect.deny,
  reason: reason,
);

void main() {
  final project = PermissionScope.project('p');
  final channel = PermissionScope.channel('p', 'c');
  final task = PermissionScope.task('p', 'c', 't');

  group('PermissionScope', () {
    test('orphan child levels are dropped, never wildcarded', () {
      expect(PermissionScope(channel: 'c'), PermissionScope.global);
      expect(
        PermissionScope(project: 'p', task: 't'),
        PermissionScope.project('p'),
      );
      expect(PermissionScope(channel: 'c').depth, 0);
    });

    test('covers is a strict prefix, with no cross-project inheritance', () {
      expect(PermissionScope.global.covers(task), isTrue);
      expect(project.covers(channel), isTrue);
      expect(project.covers(task), isTrue);
      expect(channel.covers(task), isTrue);
      expect(task.covers(channel), isFalse);
      // Same channel name in another project is a different branch.
      expect(channel.covers(PermissionScope.channel('other', 'c')), isFalse);
      expect(PermissionScope.channel('other', 'c').covers(task), isFalse);
      // An unscoped request is only covered by a global rule.
      expect(
        project.covers(const PermissionRequest(id: 'r', title: 't').scope),
        isFalse,
      );
    });

    test('depth orders global < project < channel < task', () {
      expect([
        PermissionScope.global.depth,
        project.depth,
        channel.depth,
        task.depth,
      ], equals([0, 1, 2, 3]));
    });
  });

  group('ScopedPermissionRule', () {
    test('matches on inherited scope and closed kind vocabulary', () {
      final rule = allow('r1', channel, const {PermissionKind.edit});
      expect(rule.matches(req(PermissionKind.edit, task)), isTrue);
      expect(
        rule.matches(
          req(PermissionKind.edit, PermissionScope.channel('p', 'x')),
        ),
        isFalse,
      );
      expect(rule.matches(req(PermissionKind.delete, task)), isFalse);
      // `other` is not covered by an unrelated kind, even on the wire.
      expect(
        PermissionRequest(
          id: 'r',
          title: 't',
          kind: PermissionKind.other,
          wireKindOverride: 'teleport',
          scope: task,
        ).kind,
        isNot(PermissionKind.edit),
      );
    });

    test('value equality compares kind sets by content, not identity', () {
      expect(
        allow('r', project, {PermissionKind.read}),
        allow('r', project, const {PermissionKind.read}),
      );
    });
  });

  group('ScopedPermissionRuleSet', () {
    test('no matching rule escalates — ask stays the default', () {
      const set = ScopedPermissionRuleSet();
      expect(
        set.decide(req(PermissionKind.read, task)),
        isA<PermissionEscalate>(),
      );
      final onlyOtherKind = ScopedPermissionRuleSet([
        allow('a', PermissionScope.global, const {PermissionKind.delete}),
      ]);
      expect(
        onlyOtherKind.decide(req(PermissionKind.read, task)),
        isA<PermissionEscalate>(),
      );
      final noKinds = ScopedPermissionRuleSet([
        allow('a', PermissionScope.global, const {}),
      ]);
      expect(
        noKinds.decide(req(PermissionKind.read, task)),
        isA<PermissionEscalate>(),
      );
    });

    test('the most specific allow wins, independent of rule order', () {
      final broad = allow('a-broad', PermissionScope.global, const {
        PermissionKind.read,
      }, PermissionGrantScope.once);
      final narrow = allow('z-narrow', task, const {
        PermissionKind.read,
      }, PermissionGrantScope.always);
      final forward = ScopedPermissionRuleSet([broad, narrow]);
      final reverse = ScopedPermissionRuleSet([narrow, broad]);
      expect(
        forward.decide(req(PermissionKind.read, task)),
        equals(const PermissionAllow(PermissionGrantScope.always)),
      );
      expect(
        reverse.decide(req(PermissionKind.read, task)),
        equals(forward.decide(req(PermissionKind.read, task))),
      );
    });

    test('a project rule covers its tasks but not a sibling project', () {
      final set = ScopedPermissionRuleSet([
        allow('p', project, const {PermissionKind.edit}),
      ]);
      expect(
        set.decide(req(PermissionKind.edit, task)),
        isA<PermissionAllow>(),
      );
      expect(
        set.decide(
          req(PermissionKind.edit, PermissionScope.task('other', 'c', 't')),
        ),
        isA<PermissionEscalate>(),
      );
    });

    test('a veto beats an allow at any depth', () {
      final set = ScopedPermissionRuleSet([
        allow('a-task', task, const {PermissionKind.execute}),
        vetoOf('v-global', PermissionScope.global, const {
          PermissionKind.execute,
        }, 'human said no'),
      ]);
      expect(
        set.decide(req(PermissionKind.execute, task)),
        equals(const PermissionDeny('human said no')),
      );
    });

    test('equal specificity is broken by id, not insertion order', () {
      final allows = ScopedPermissionRuleSet([
        allow('z', channel, const {
          PermissionKind.read,
        }, PermissionGrantScope.once),
        allow('a', channel, const {
          PermissionKind.read,
        }, PermissionGrantScope.always),
      ]);
      expect(
        allows.decide(req(PermissionKind.read, task)),
        equals(const PermissionAllow(PermissionGrantScope.always)),
      );
      final vetoes = ScopedPermissionRuleSet([
        vetoOf('z', channel, const {PermissionKind.read}, 'z says no'),
        vetoOf('a', channel, const {PermissionKind.read}, 'a says no'),
      ]);
      expect(
        vetoes.decide(req(PermissionKind.read, task)),
        equals(const PermissionDeny('a says no')),
      );
    });

    test('a deny with no reason still reports the rule id', () {
      final set = ScopedPermissionRuleSet([
        vetoOf('v1', project, const {PermissionKind.delete}),
      ]);
      expect(
        set.decide(req(PermissionKind.delete, task)),
        equals(const PermissionDeny('vetoed by rule v1')),
      );
    });
  });

  group('ScopedPermissionRuleStore', () {
    test('put replaces by id and revoke falls back to ask', () {
      final store = ScopedPermissionRuleStore();
      expect(
        store.decide(req(PermissionKind.edit, task)),
        isA<PermissionEscalate>(),
      );
      store.put(allow('g', project, const {PermissionKind.edit}));
      expect(
        store.decide(req(PermissionKind.edit, task)),
        isA<PermissionAllow>(),
      );
      expect(store.rules, hasLength(1));
      expect(store.revoke('g'), isTrue);
      expect(store.revoke('g'), isFalse);
      expect(
        store.decide(req(PermissionKind.edit, task)),
        isA<PermissionEscalate>(),
      );
    });

    test('veto refuses an allow rule', () {
      final store = ScopedPermissionRuleStore();
      expect(
        () => store.veto(allow('a', project, const {PermissionKind.read})),
        throwsA(isA<ArgumentError>()),
      );
      expect(store.rules, isEmpty);
    });

    test('a human veto revokes a grant and can itself be revoked', () {
      final store = ScopedPermissionRuleStore()
        ..put(allow('g', PermissionScope.global, const {PermissionKind.read}));
      expect(
        store.decide(req(PermissionKind.read, task)),
        isA<PermissionAllow>(),
      );
      store.veto(vetoOf('v', task, const {PermissionKind.read}, 'stop'));
      expect(
        store.decide(req(PermissionKind.read, task)),
        equals(const PermissionDeny('stop')),
      );
      // The veto is task-scoped: other tasks still use the grant.
      expect(
        store.decide(
          req(PermissionKind.read, PermissionScope.task('p', 'c', 'other')),
        ),
        isA<PermissionAllow>(),
      );
      expect(store.revoke('v'), isTrue);
      expect(
        store.decide(req(PermissionKind.read, task)),
        isA<PermissionAllow>(),
      );
    });

    test('rules snapshot cannot mutate the store', () {
      final store = ScopedPermissionRuleStore()
        ..put(allow('g', project, const {PermissionKind.read}));
      final snapshot = store.rules;
      expect(() => snapshot.clear(), throwsUnsupportedError);
      expect(store.rules, hasLength(1));
      expect(
        store.decide(req(PermissionKind.read, task)),
        isA<PermissionAllow>(),
      );
    });
  });

  group('backward compatibility', () {
    test('unscoped requests keep working and fall through to ask', () {
      final request = PermissionRequest(
        id: 'r',
        title: 't',
        kind: PermissionKind.read,
      );
      expect(request.scope, PermissionScope.global);
      final chain = FirstMatchPolicy([
        const ScopedPermissionRuleSet([
          ScopedPermissionRule(
            id: 'g',
            scope: PermissionScope.global,
            kinds: {PermissionKind.read},
            effect: PermissionRuleEffect.allow,
          ),
        ]),
        PermissionStance.ask.policy(),
      ]);
      expect(chain.decide(request), isA<PermissionAllow>());
      expect(
        chain.decide(
          const PermissionRequest(
            id: 'r2',
            title: 't',
            kind: PermissionKind.execute,
          ),
        ),
        isA<PermissionEscalate>(),
      );
    });

    test('scope participates in request value equality', () {
      const plain = PermissionRequest(
        id: 'r',
        title: 't',
        kind: PermissionKind.read,
      );
      final scoped = PermissionRequest(
        id: 'r',
        title: 't',
        kind: PermissionKind.read,
        scope: project,
      );
      expect(plain, isNot(scoped));
      expect(
        PermissionRequest(
          id: 'r',
          title: 't',
          kind: PermissionKind.read,
          scope: PermissionScope.global,
        ),
        plain,
      );
    });

    test(
      'a gate with the scoped policy asks only for uncovered requests',
      () async {
        final store = ScopedPermissionRuleStore()
          ..put(
            allow('g', PermissionScope.global, const {PermissionKind.edit}),
          );
        var sinkCalls = 0;
        final gate = PermissionGate(
          policies: [store, PermissionStance.ask.policy()],
          onEscalate: (request) async {
            sinkCalls++;
            return const PermissionDeny('user declined');
          },
        );
        expect(
          await gate.resolve(req(PermissionKind.edit, task)),
          isA<PermissionAllow>(),
        );
        expect(
          await gate.resolve(req(PermissionKind.execute, task)),
          equals(const PermissionDeny('user declined')),
        );
        expect(sinkCalls, 1);
        // A veto removes the prompt entirely — no rubber-stamp path.
        store.veto(vetoOf('v', task, const {PermissionKind.edit}, 'revoked'));
        expect(
          await gate.resolve(req(PermissionKind.edit, task)),
          equals(const PermissionDeny('revoked')),
        );
        expect(sinkCalls, 1);
      },
    );
  });
}
