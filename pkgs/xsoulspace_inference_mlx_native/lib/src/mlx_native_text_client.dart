import 'dart:convert';
import 'dart:io';

import 'package:xsoulspace_inference_core/xsoulspace_inference_core.dart';

import 'laya_native_decision_engine.dart' show resolveQwenSnapshotDir;
import 'laya_native_lfm2_chat_template.dart';
import 'laya_native_lfm2_client.dart';
import 'laya_native_qwen_chat_template.dart';
import 'laya_native_qwen_client.dart';
import 'mlx_native_resource_gates.dart';
import 'native_text_protocol.dart';

export 'native_text_model_names.dart';

/// A non-product VM (debug or JIT run) — decode on these is slow and
/// hot; the client says so in its warnings rather than pretending.
const bool _releaseVm = bool.fromEnvironment('dart.vm.product');

/// The EOS stop's emitted token must not ride the answer (HF convention —
/// the native stop keeps the token; the wire and the unified client strip
/// its literal). A small model can emit a special token ANYWHERE — not only
/// at the tail (`<|endoftext|>u` was observed live) — so strip every
/// occurrence, not just the trailing one. The raw completion is preserved
/// separately as evidence; this is the presentation cut only.
String _stripEosLiteral(String text) => text
    .replaceAll(RegExp(r'<\|im_start\|>'), '')
    .replaceAll(RegExp(r'<\|im_end\|>'), '')
    .replaceAll(RegExp(r'<\|endoftext\|>'), '')
    .replaceAll(RegExp(r'[ \t]+\n'), '\n')
    .trim();

/// Qwen3.5's renderer prefills an EMPTY `<think>` block when thinking is
/// off, but a small checkpoint can still emit its own `<think> … </think>`
/// span. It is reasoning, never an answer: strip it from the presentation
/// text regardless of the request's thinking switch. An unterminated span
/// is stripped to the end so half a thought never reaches a beat.
/// Qwen3.5 checkpoints renumber the ChatML special tokens (this machine's
/// 0.8B uses 248044/248046, not Qwen3's 151643/151645). The native stop
/// matches exact ids, so a hardcoded list makes the model overrun its own
/// EOS and leak `<|endoftext|>` plus pretraining text into the answer.
/// Resolve the ids from the checkpoint the client actually loads: added
/// tokens first, then `config.json`, with the Qwen3 ids as a last resort.
List<int> qwenCheckpointEosIds(String? snapshotDir) {
  try {
    final dir = resolveQwenSnapshotDir(snapshotDir);
    final tokenizer = File('$dir/tokenizer.json');
    if (tokenizer.existsSync()) {
      final raw = jsonDecode(tokenizer.readAsStringSync()) as Map;
      final ids = <int>[];
      for (final entry in (raw['added_tokens'] as List? ?? const <Object?>[])) {
        if (entry is! Map) continue;
        final content = '${entry['content'] ?? ''}';
        if ((content == '<|im_end|>' || content == '<|endoftext|>') &&
            entry['id'] is int) {
          ids.add(entry['id']! as int);
        }
      }
      if (ids.isNotEmpty) return ids;
    }
    final config = File('$dir/config.json');
    if (config.existsSync()) {
      final raw = jsonDecode(config.readAsStringSync()) as Map;
      final textConfig = raw['text_config'];
      final eos =
          raw['eos_token_id'] ??
          (textConfig is Map ? textConfig['eos_token_id'] : null);
      if (eos is int) return <int>[eos, 151643, 151645];
    }
  } on Object {
    // A missing or unusual checkpoint keeps the historical ids, named in
    // the fallback below — never a crash at construction time.
  }
  return const <int>[151645, 151643];
}

/// Removes stray/orphan think markers before tool-call parsing. A real
/// prefilled `<think>…</think>` region is left intact so the qualified
/// syntax profile can mask it with exact source spans.
String _normalizeThinkForTools(
  String text, {
  required bool thinkingPrefilled,
}) {
  if (thinkingPrefilled &&
      text.trimLeft().startsWith('<think>') &&
      text.contains('</think>')) {
    return text;
  }
  return text.replaceAll('<think>', '').replaceAll('</think>', '');
}

String _stripThinkSpan(String text) {
  final start = text.indexOf('<think>');
  if (start < 0) return text;
  final close = text.indexOf('</think>', start + '<think>'.length);
  final rest = close < 0 ? '' : text.substring(close + '</think>'.length);
  return text.substring(0, start) + rest;
}

({List<int> promptIds, List<int> ids, String text}) _toRecord(
  List<int> promptIds,
  List<int> ids,
  String text,
) => (promptIds: promptIds, ids: ids, text: text);

/// One normalized completion from either driver (the two engines expose
/// identically-shaped completions; this signature is the seam that lets
/// one client serve both casts, eager or lazy). `temperature` and
/// `repetitionPenalty` are the opt-in sampling rung: null keeps the
/// byte-identical greedy path, non-null rides the request when the dylib
/// has the sampling ABI (checked via the engines' static probes).
typedef _Generate =
    Future<({List<int> promptIds, List<int> ids, String text})> Function({
      required String prompt,
      required int maxTokens,
      required bool stopOnEos,
      required List<int> eosIds,
      double? temperature,
      double? repetitionPenalty,
    });

typedef _Render = String Function({
  required String system,
  required String user,
  required List<ChatMessage> messages,
  required List<Object?>? tools,
  required bool thinking,
});

/// A native text engine (Qwen3 or LFM2.5) bound as an [InferenceClient]
/// — the unified interface every provider in the monorepo answers to
/// (ADR 0058).
///
/// The client IS the bench's winning cell: requests render through the
/// checkpoint's fixture-gated chat template and generation stops at the
/// model's EOS ids (emitted, then stripped from the answer). There is no
/// raw mode here on purpose — raw cells are a bench reproduction, not a
/// serving shape (the bench reproduces them with its own flags).
///
/// Capability honesty, mirroring `MlxLocalTextClient`: `id` names the
/// cast; [InferenceTask.text] and [InferenceTask.implicitlyStructuredText]
/// are supported; the engines decode greedily UNLESS the request carries
/// sampling fields and the dylib has the sampling ABI (temperature
/// sampling + HF/CTRL repetition penalty over prompt+generated tokens;
/// temperature 0 stays greedy over the penalized logits). A sampling
/// request on an older dylib lands in [InferenceResult.warnings] instead
/// of being silently pretended; a request seed is echoed in the response
/// meta and reported in the same warnings (the greedy draw is
/// deterministic by construction, the sampled draw is clock-seeded —
/// neither is seed-derived); tool rendering is a template fact —
/// both casts render a [ToolRegistry] into their fixture-gated template
/// (ADR 0058 tools rung), and the Qwen's delimited JSON answer is
/// normalized into typed tool calls with its raw source retained.
/// Unqualified checkpoint formats refuse explicitly. A request-level
/// `thinking` overrides the cast's constructor default on Qwen3 and draws
/// an honest warning on LFM2.5 (no switch); non-empty `request.messages`
/// render as the full conversation; otherwise only the projected context
/// cut is reconstructed through the core codec.
///
/// Structured output is PROMPT-RENDERED: the request's `outputSchema` is
/// spelled out in the prompt and the answer is parsed back as JSON. There
/// is no server-side and no token-level grammar enforcement here, so
/// [InferenceTask.nativelyStructuredText] is NOT claimed — a model that
/// ignores the prompt yields the named `structured_output_unparseable`
/// refusal, never a success with an empty map.
///
/// Loading is a construction detail, not a lifecycle requirement: the
/// eager factories ([loadQwen]/[loadLfm2], a passed-in engine) hold a
/// loaded engine, while the LAZY constructors ([lazyQwen]/[lazyLfm2])
/// defer the weight load to the first [load] — the readiness contract
/// `ModelRuntime` already speaks. A lazy client answers `isAvailable`
/// false until the load succeeds; a failed load is recorded (see
/// [loadError]) and re-attempted by the next [load]; [infer] before a
/// successful load returns the typed `unavailable` failure (retryable) —
/// never a socket error, never a hang, never a crash (ADR 0059 palette
/// law). Dispatch rides the engines' `generateAsync` (isolate escape) —
/// a long decode never blocks the calling isolate.
final class MlxNativeTextClient implements LoraAttachableInferenceClient {
  MlxNativeTextClient._({
    required this._id,
    required this._eosIds,
    required this._generate,
    required this._render,
    required this.hasThinkingSwitch,
    required this.thinking,
    required this.model,
    required this.defaultMaxTokens,
    required this.defaultTemperature,
    required this.toolSyntax,
    required this.samplingSupported,
    required this.loraAttachProbe,
    this._attachLora,
    this._loadEngine,
    this._qwenEngine,
    this._qwenCacheScope,
    this._loadGate,
    this._weightsBytesOf,
    MxlLane? lane,
  }) : _lane = lane ?? MxlLane();

  /// The Qwen3 cast: ChatML with the thinking switch, EOS stop on
  /// `<|im_end|>`/`<|endoftext|>`, tools rendered via the fixture-gated
  /// `# Tools` system block.
  factory MlxNativeTextClient.qwen(
    NativeQwenTextEngine engine, {
    bool thinking = false,
    QwenCacheScope? cacheScope,
    String model = 'qwen3-mlx-4bit',
    int defaultMaxTokens = 320,
    double defaultTemperature = 0.0,
    ToolCallSyntax? toolSyntax = ToolCallSyntax.qwenJson,
    MlxLoadGate? loadGate = MlxLoadGate.defaults,
    int maxLaneDepth = 3,
  }) => MlxNativeTextClient._(
    id: 'mlx_native_qwen',
    eosIds: () => const <int>[151645, 151643], // <|im_end|>, <|endoftext|>
    generate:
        ({
          required String prompt,
          required int maxTokens,
          required bool stopOnEos,
          required List<int> eosIds,
          double? temperature,
          double? repetitionPenalty,
        }) async {
          final completion = await engine.generateAsync(
            prompt: prompt,
            cacheScope: cacheScope,
            maxTokens: maxTokens,
            stopOnEos: stopOnEos,
            eosIds: eosIds,
            temperature: temperature,
            repetitionPenalty: repetitionPenalty,
          );
          return _toRecord(
            completion.promptIds,
            completion.ids,
            completion.text,
          );
        },
    render: _qwenRender,
    hasThinkingSwitch: true,
    thinking: thinking,
    model: model,
    defaultMaxTokens: defaultMaxTokens,
    defaultTemperature: defaultTemperature,
    toolSyntax: toolSyntax,
    samplingSupported: () => NativeQwenTextEngine.samplingApiSupported,
    loraAttachProbe: () => NativeQwenTextEngine.loraApiSupported,
    attachLora: (adapterPath, {scale = 1.0}) async =>
        engine.attachLora(adapterPath, scale: scale),
    qwenEngine: () => engine,
    qwenCacheScope: cacheScope,
    loadGate: loadGate,
    lane: MxlLane(maxLaneDepth: maxLaneDepth),
  );

  /// The LFM2.5 cast: the fixture-gated instruct template (tools render
  /// into the system block), EOS stop on the checkpoint's own ids. No
  /// thinking switch — the checkpoint ships none (non-claim).
  factory MlxNativeTextClient.lfm2(
    NativeLfm2TextEngine engine, {
    String model = 'lfm2.5-instruct-mlx-4bit',
    int defaultMaxTokens = 320,
    double defaultTemperature = 0.0,
    ToolCallSyntax? toolSyntax,
    MlxLoadGate? loadGate = MlxLoadGate.defaults,
    int maxLaneDepth = 3,
  }) => MlxNativeTextClient._(
    id: 'mlx_native_lfm2',
    eosIds: () => engine.specialIds().chatStopIds,
    generate:
        ({
          required String prompt,
          required int maxTokens,
          required bool stopOnEos,
          required List<int> eosIds,
          double? temperature,
          double? repetitionPenalty,
        }) async {
          final completion = await engine.generateAsync(
            prompt: prompt,
            maxTokens: maxTokens,
            stopOnEos: stopOnEos,
            eosIds: eosIds,
            temperature: temperature,
            repetitionPenalty: repetitionPenalty,
          );
          return _toRecord(
            completion.promptIds,
            completion.ids,
            completion.text,
          );
        },
    render: _lfmRender,
    hasThinkingSwitch: false,
    thinking: false,
    model: model,
    defaultMaxTokens: defaultMaxTokens,
    defaultTemperature: defaultTemperature,
    toolSyntax: toolSyntax,
    samplingSupported: () => NativeLfm2TextEngine.samplingApiSupported,
    loraAttachProbe: () => NativeLfm2TextEngine.loraApiSupported,
    attachLora: (adapterPath, {scale = 1.0}) async =>
        engine.attachLora(adapterPath, scale: scale),
    loadGate: loadGate,
    lane: MxlLane(maxLaneDepth: maxLaneDepth),
  );

  /// The lazy Qwen3 cast: the weight load happens on the first [load]
  /// (composition stays cheap; a bounded last-in-order lane is used only
  /// on explicit cast). Same render/stop behavior as
  /// [MlxNativeTextClient.qwen]. The load itself rides
  /// [NativeQwenTextEngine.loadAsync] — off the calling isolate.
  factory MlxNativeTextClient.lazyQwen({
    String? snapshotDir,
    bool thinking = false,
    String model = 'qwen3-mlx-4bit',
    int defaultMaxTokens = 320,
    double defaultTemperature = 0.0,
    ToolCallSyntax? toolSyntax = ToolCallSyntax.qwenJson,
    MlxLoadGate? loadGate = MlxLoadGate.defaults,
    int maxLaneDepth = 3,
  }) {
    // The sizer resolves the SAME snapshot the load resolves (explicit
    // dir, QWEN3_SNAPSHOT, else the newest cached cast — 0.8B preferred)
    // and sums its files, so the gate judges the model it gates.
    int? weightsBytesOf() {
      try {
        return directoryWeightsBytes(resolveQwenSnapshotDir(snapshotDir));
      } on Object {
        return null;
      }
    }

    NativeQwenTextEngine? engine;
    // Qwen3.5 renumbers the ChatML special tokens: resolve from the exact
    // snapshot this client loads, not from the Qwen3 ids.
    final eosIds = qwenCheckpointEosIds(snapshotDir);
    final client = MlxNativeTextClient._(
      id: 'mlx_native_qwen',
      eosIds: () => eosIds,
      generate: _boxedQwenGenerate(() => engine),
      render: _qwenRender,
      hasThinkingSwitch: true,
      thinking: thinking,
      model: model,
      defaultMaxTokens: defaultMaxTokens,
      defaultTemperature: defaultTemperature,
      toolSyntax: toolSyntax,
      samplingSupported: () => NativeQwenTextEngine.samplingApiSupported,
      loraAttachProbe: () => NativeQwenTextEngine.loraApiSupported,
      attachLora: _boxedQwenAttachLora(() => engine),
      loadEngine: () async {
        engine = await NativeQwenTextEngine.loadAsync(snapshotDir: snapshotDir);
      },
      qwenEngine: () => engine,
      loadGate: loadGate,
      weightsBytesOf: weightsBytesOf,
      lane: MxlLane(maxLaneDepth: maxLaneDepth),
    );
    client._onUnloadEngine = () {
      engine?.dispose();
      engine = null;
    };
    return client;
  }

  /// The lazy LFM2.5 cast: see [lazyQwen]. The EOS stop ids resolve from
  /// the checkpoint's own tokenizer once loaded (never carried across
  /// checkpoints); until then the empty list simply never matches, and
  /// [infer] refuses before reaching a generate call anyway.
  factory MlxNativeTextClient.lazyLfm2({
    String? snapshotDir,
    String model = 'lfm2.5-instruct-mlx-4bit',
    int defaultMaxTokens = 320,
    double defaultTemperature = 0.0,
    // The checkpoint's own qualified native signature grammar
    // (ADR 0058 law: the textual format is fixture-gated before it
    // executes). Null keeps prose-only behavior.
    ToolCallSyntax? toolSyntax = ToolCallSyntax.lfmNative,
    MlxLoadGate? loadGate = MlxLoadGate.defaults,
    int maxLaneDepth = 3,
  }) {
    NativeLfm2TextEngine? engine;
    final client = MlxNativeTextClient._(
      id: 'mlx_native_lfm2',
      eosIds: () => engine?.specialIds().chatStopIds ?? const <int>[],
      generate: _boxedLfmGenerate(() => engine),
      render: _lfmRender,
      hasThinkingSwitch: false,
      thinking: false,
      model: model,
      defaultMaxTokens: defaultMaxTokens,
      defaultTemperature: defaultTemperature,
      toolSyntax: toolSyntax,
      samplingSupported: () => NativeLfm2TextEngine.samplingApiSupported,
      loraAttachProbe: () => NativeLfm2TextEngine.loraApiSupported,
      attachLora: _boxedLfmAttachLora(() => engine),
      loadEngine: () async {
        engine = await NativeLfm2TextEngine.loadAsync(snapshotDir: snapshotDir);
      },
      loadGate: loadGate,
      lane: MxlLane(maxLaneDepth: maxLaneDepth),
    );
    client._onUnloadEngine = () {
      engine?.dispose();
      engine = null;
    };
    return client;
  }

  /// The shared per-engine generate closure: eager clients close over a
  /// loaded engine; lazy clients over the nullable box their loader
  /// fills ([infer] refuses before a generate when still null).
  static _Generate _boxedQwenGenerate(
    NativeQwenTextEngine? Function() engineBox,
  ) =>
      ({
        required String prompt,
        required int maxTokens,
        required bool stopOnEos,
        required List<int> eosIds,
        double? temperature,
        double? repetitionPenalty,
      }) async {
        final engine = engineBox();
        if (engine == null) {
          throw StateError('native engine not loaded for this client');
        }
        final completion = await engine.generateAsync(
          prompt: prompt,
          maxTokens: maxTokens,
          stopOnEos: stopOnEos,
          eosIds: eosIds,
          temperature: temperature,
          repetitionPenalty: repetitionPenalty,
        );
        return _toRecord(completion.promptIds, completion.ids, completion.text);
      };

  static _Generate _boxedLfmGenerate(
    NativeLfm2TextEngine? Function() engineBox,
  ) =>
      ({
        required String prompt,
        required int maxTokens,
        required bool stopOnEos,
        required List<int> eosIds,
        double? temperature,
        double? repetitionPenalty,
      }) async {
        final engine = engineBox();
        if (engine == null) {
          throw StateError('native engine not loaded for this client');
        }
        final completion = await engine.generateAsync(
          prompt: prompt,
          maxTokens: maxTokens,
          stopOnEos: stopOnEos,
          eosIds: eosIds,
          temperature: temperature,
          repetitionPenalty: repetitionPenalty,
        );
        return _toRecord(completion.promptIds, completion.ids, completion.text);
      };

  /// The lazy qwen cast's attach closure: same box discipline as
  /// [_boxedQwenGenerate] — [attachLora] refuses before the box is filled
  /// (the caller loads first; the weights land once per client lifetime).
  static Future<NativeLoraAttachment> Function(String, {double scale})
  _boxedQwenAttachLora(NativeQwenTextEngine? Function() engineBox) =>
      (adapterPath, {scale = 1.0}) async {
        final engine = engineBox();
        if (engine == null) {
          throw StateError('native engine not loaded for this client');
        }
        return engine.attachLora(adapterPath, scale: scale);
      };

  /// The lazy LFM2 cast's attach closure: see [_boxedQwenAttachLora].
  static Future<NativeLoraAttachment> Function(String, {double scale})
  _boxedLfmAttachLora(NativeLfm2TextEngine? Function() engineBox) =>
      (adapterPath, {scale = 1.0}) async {
        final engine = engineBox();
        if (engine == null) {
          throw StateError('native engine not loaded for this client');
        }
        return engine.attachLora(adapterPath, scale: scale);
      };

  /// Qwen's fixture-gated ChatML render: the request's `messages` when
  /// present, else the synthesized system+user pair.
  static String _qwenRender({
    required String system,
    required String user,
    required List<ChatMessage> messages,
    required List<Object?>? tools,
    required bool thinking,
  }) => renderQwenChatPrompt(
    messages: <QwenChatMessage>[
      if (messages.isNotEmpty)
        for (final message in messages)
          QwenChatMessage(role: message.role.name, content: message.content)
      else ...[
        if (system.isNotEmpty) QwenChatMessage(role: 'system', content: system),
        QwenChatMessage(role: 'user', content: user),
      ],
    ],
    tools: tools,
    enableThinking: thinking,
  );

  /// LFM2.5's fixture-gated instruct render. Tool-role turns have no
  /// fixture-gated rendering on this template — [infer] warns; here they
  /// render as user turns.
  static String _lfmRender({
    required String system,
    required String user,
    required List<ChatMessage> messages,
    required List<Object?>? tools,
    required bool thinking,
  }) => renderLfm2ChatPrompt(
    messages: <Lfm2ChatMessage>[
      if (messages.isNotEmpty)
        for (final message in messages)
          Lfm2ChatMessage(
            role: message.role == ChatRole.tool ? 'user' : message.role.name,
            content: message.content,
          )
      else ...[
        if (system.isNotEmpty) Lfm2ChatMessage(role: 'system', content: system),
        Lfm2ChatMessage(role: 'user', content: user),
      ],
    ],
    // The render omits the BOS: the native text path prepends the BOS
    // id itself, so exactly one lands in the token stream.
    includeBos: false,
    tools: tools,
  );

  /// Loads the cached Qwen3 snapshot and returns the client. See
  /// [NativeQwenTextEngine.loadAsync] for the resolution order (never
  /// downloads); the weight load runs off the calling isolate.
  static Future<MlxNativeTextClient> loadQwen({
    String? snapshotDir,
    bool thinking = false,
    String model = 'qwen3-mlx-4bit',
    MlxLoadGate? loadGate = MlxLoadGate.defaults,
  }) async => MlxNativeTextClient.qwen(
    await NativeQwenTextEngine.loadAsync(snapshotDir: snapshotDir),
    thinking: thinking,
    model: model,
    loadGate: loadGate,
  );

  /// Loads the cached LFM2.5 snapshot and returns the client. See
  /// [NativeLfm2TextEngine.loadAsync] for the resolution order (never
  /// downloads); the weight load runs off the calling isolate.
  static Future<MlxNativeTextClient> loadLfm2({
    String? snapshotDir,
    String model = 'lfm2.5-instruct-mlx-4bit',
    MlxLoadGate? loadGate = MlxLoadGate.defaults,
  }) async => MlxNativeTextClient.lfm2(
    await NativeLfm2TextEngine.loadAsync(snapshotDir: snapshotDir),
    model: model,
    loadGate: loadGate,
  );

  final String _id;
  final List<int> Function() _eosIds;
  final _Generate _generate;
  final _Render _render;

  /// The weight-load gate (null = disabled — benches and explicit
  /// experiments pass null; everything else rides
  /// [MlxLoadGate.defaults]).
  final MlxLoadGate? _loadGate;

  /// Sizes the weights the load is about to bring resident, so the gate
  /// evaluates the SIZE-AWARE shape (the model's requirement against the
  /// machine's pressure point) instead of the flat weights-unknown floor.
  /// Null (or a null answer) keeps the floor shape.
  final int? Function()? _weightsBytesOf;

  /// The generation lane: ONE decode at a time, bounded depth — the
  /// typed `engine_busy` refusal instead of an unbounded treadmill.
  final MxlLane _lane;

  /// Performs the deferred weight load (lazy form only; null = eager).
  final Future<void> Function()? _loadEngine;
  final NativeQwenTextEngine? Function()? _qwenEngine;
  final QwenCacheScope? _qwenCacheScope;

  /// The cast's constructor-default thinking switch. Requests override
  /// per call (`request.thinking`).
  final bool thinking;

  /// Whether this cast can mean a thinking switch at all (Qwen3: yes;
  /// LFM2.5: the checkpoint ships none).
  final bool hasThinkingSwitch;

  /// Wire label reported in the response meta.
  final String model;
  final int defaultMaxTokens;
  final double defaultTemperature;

  /// Whether the loaded dylib carries the opt-in sampling ABI (solo
  /// generate temperature + repetition penalty). Static engine probe —
  /// the client consults it to keep the honesty warning exact.
  final bool Function() samplingSupported;

  /// The cast's attach-ABI probe: whether the loaded dylib carries the
  /// runtime-LoRA attach ABI (static — answers before any engine is
  /// loaded). [loraAttachSupported] reads it, so a host can refuse a
  /// lora-bearing request with the named `lora_abi_missing` error instead
  /// of discovering it mid-generate.
  final bool Function() loraAttachProbe;

  /// The per-cast attach closure (eager casts close over a loaded engine,
  /// lazy casts over the nullable box their loader fills). Null never
  /// happens for the built-in casts; the public [attachLora] still names
  /// the refusal rather than crashing.
  final Future<NativeLoraAttachment> Function(
    String adapterPath, {
    double scale,
  })?
  _attachLora;

  /// Explicit checkpoint/finetune syntax; null refuses unqualified envelopes.
  final ToolCallSyntax? toolSyntax;

  bool _disposed = false;
  bool _loaded = false;
  Object? _loadError;
  Future<void>? _pendingLoad;

  @override
  String get id => _id;

  @override
  Set<InferenceTask> get supportedTasks => const <InferenceTask>{
    InferenceTask.text,
    // The structured rung is PROMPT-RENDERED: the schema is spelled out
    // in the prompt and the answer is parsed back. There is no server-side
    // and no token-level grammar enforcement, so the natively-structured
    // rung is NOT claimed.
    InferenceTask.implicitlyStructuredText,
  };

  /// Eager clients hold a loaded engine from construction; lazy clients
  /// become available when the first [load] succeeds.
  @override
  bool get isAvailable => !_disposed && (_loaded || _loadEngine == null);

  /// Performs the deferred weight load once per success — a failed load
  /// is recorded ([loadError]) and the next call retries. Concurrent
  /// callers share one attempt. Never throws.
  ///
  /// The load first walks [MlxLoadGate] (when one is set): a machine
  /// that cannot hold the weights gets the typed [MlxLoadRefusal]
  /// recorded instead of a load that pushes it into swap (the
  /// 2026-11-14 incident class).
  @override
  Future<void> load() {
    if (_loaded || _disposed || _loadEngine == null) return Future.value();
    final pending = _pendingLoad ??= () async {
      try {
        final gate = _loadGate;
        if (gate != null) {
          // Try TRUTHFULLY first: size the snapshot this load resolves,
          // so a 400–700 MB cast is judged by its own requirement, not
          // by a flat floor sized for the largest model (owner,
          // 2026-11-28). Sizing failure degrades to the floor.
          int? weightsBytes;
          final sizeOf = _weightsBytesOf;
          if (sizeOf != null) {
            try {
              weightsBytes = sizeOf();
            } on Object {
              weightsBytes = null;
            }
          }
          final refusal = await gate.evaluate(weightsBytes: weightsBytes);
          if (refusal != null) throw refusal;
        }
        await _loadEngine();
        _loaded = true;
      } on Object catch (error) {
        _loadError = error;
      }
    }().whenComplete(() => _pendingLoad = null);
    return pending;
  }

  /// The recorded load failure (lazy form; null = no failed attempt).
  Object? get loadError => _loadError;

  @override
  Future<bool> refreshAvailability() async => isAvailable;

  @override
  void resetAvailabilityCache() {
    // No availability cache: status is a live snapshot.
  }

  @override
  Future<InferenceResult<InferenceResponse>> infer(
    InferenceRequest request, {
    ToolRegistry? toolRegistry,
  }) => _inferUsing(request, toolRegistry: toolRegistry, generate: _generate);

  Future<InferenceResult<InferenceResponse>> _inferUsing(
    InferenceRequest request, {
    required ToolRegistry? toolRegistry,
    required _Generate generate,
  }) async {
    if (!supportedTasks.contains(request.task)) {
      return InferenceResult.fail(
        code: 'unsupported_task',
        message:
            '$id supports InferenceTask.text and '
            'InferenceTask.implicitlyStructuredText only '
            '(requested ${request.task.name}); the native engines have no '
            'server-side grammar enforcement, so nativelyStructuredText is '
            'not claimed',
      );
    }
    if (_disposed) {
      return InferenceResult.fail(
        code: 'unavailable',
        message: 'The native engine client was disposed',
        details: <String, Object?>{'retryable': false},
      );
    }
    List<Object?>? tools;
    if (toolRegistry != null && toolRegistry.tools.isNotEmpty) {
      try {
        tools = nativeTextFunctionTools(toolRegistry);
      } on ArgumentError catch (error) {
        return InferenceResult.fail(
          code: 'tool_schema_unsupported',
          message: 'Native function schema cannot be materialized: $error',
        );
      }
    }
    if (!isAvailable) {
      await load();
      if (!isAvailable) {
        final refusal = _loadError;
        if (refusal is MlxLoadRefusal) {
          return InferenceResult.fail(
            code: 'engine_load_refused',
            message: refusal.message,
            details: <String, Object?>{
              'retryable': true,
              'required_available_megabytes':
                  refusal.requiredAvailableMegabytes,
              'available_megabytes': refusal.availableMegabytes,
            },
          );
        }
        return InferenceResult.fail(
          code: 'unavailable',
          message:
              'The native engine for $id is not loaded '
              '(${_loadError ?? 'weights absent or load deferred'})',
          details: <String, Object?>{'retryable': true},
        );
      }
    }
    final warnings = <String>[];
    if (!_releaseVm) {
      warnings.add(
        'mlx_native runs in a non-product (debug/JIT) build; decode is '
        'slow and hot — use a release or profile build for local casts',
      );
    }
    final temperature = request.temperature ?? defaultTemperature;
    final repetitionPenalty = request.repetitionPenalty;
    final samplingRequested =
        temperature != 0.0 ||
        (repetitionPenalty != null && repetitionPenalty != 1.0);
    if (samplingRequested && !samplingSupported()) {
      // Honest degradation on a dylib without the sampling ABI: the
      // request keys are ignored by the old native decoder, so the greedy
      // draw answers and the warning says exactly that (ADR 0059 — map or
      // refuse, never silently pretend).
      warnings.add(
        'mlx_native dylib predates the sampling ABI; decodes greedily — '
        'temperature $temperature'
        '${repetitionPenalty == null ? '' : ', repetitionPenalty $repetitionPenalty'} '
        'ignored',
      );
    }
    final seed = request.seed;
    if (seed != null) {
      // NOT HONOURED as a draw: the greedy path is deterministic by
      // construction, and the sampled rung draws from a clock-seeded
      // process-local generator. Either way the seed cannot move the
      // answer; it is echoed in the meta and reported (ADR 0059 — map or
      // refuse, never silently drop).
      warnings.add(
        'mlx_native does not derive its draw from the seed; seed $seed '
        'recorded but the answer is deterministic-by-construction (greedy) '
        'or clock-seeded (sampled), not seed-derived',
      );
    }
    final requestThinking = request.thinking;
    final effectiveThinking = requestThinking ?? thinking;
    if (requestThinking != null && requestThinking && !hasThinkingSwitch) {
      warnings.add(
        '$id has no thinking switch; thinking=true on the request is '
        'honored as a plain generation',
      );
    }
    // The native engines have no grammar enforcement, so a requested
    // schema is spelled out in the prompt and the answer is parsed back
    // (the same contract as the wire providers' prompt-rendered schema).
    var jsonSchema = const <String, dynamic>{};
    if (request.task == InferenceTask.implicitlyStructuredText &&
        request.outputSchema.isEmpty) {
      return InferenceResult.fail(
        code: 'request_schema_empty',
        message:
            'InferenceTask.implicitlyStructuredText requires a non-empty '
            'outputSchema',
      );
    }
    if (request.outputSchema.isNotEmpty) {
      try {
        jsonSchema = nativeTextJsonSchema(request.outputSchema);
      } on Object catch (error) {
        return InferenceResult.fail(
          code: 'structured_output_schema_invalid',
          message:
              'The output schema cannot be rendered as JSON Schema: '
              '$error',
        );
      }
    }
    final messages = nativeTextStructuredMessages(
      nativeTextMessages(request),
      jsonSchema,
    );
    if (!hasThinkingSwitch &&
        messages.any((message) => message.role == ChatRole.tool)) {
      warnings.add(
        '$id has no fixture-gated tool-result rendering; tool turns '
        'render as user turns',
      );
    }
    final maxTokens = request.maxTokens ?? defaultMaxTokens;
    final ({List<int> promptIds, List<int> ids, String text}) completion;
    try {
      // The lane bound: ONE decode at a time, at most `maxLaneDepth`
      // requests held — a deeper caller gets the typed `engine_busy`
      // refusal NOW instead of joining an unbounded treadmill that
      // keeps the machine hot forever (the 2026-11-14 incident class).
      completion = await _lane.run(
        () => generate(
          prompt: _render(
            system: request.systemPrompt,
            user: request.prompt,
            messages: messages,
            tools: tools,
            thinking: effectiveThinking,
          ),
          maxTokens: maxTokens,
          stopOnEos: true,
          eosIds: _eosIds(),
          temperature: temperature,
          repetitionPenalty: repetitionPenalty,
        ),
      );
    } on MxlLaneBusy catch (busy) {
      return InferenceResult.fail(
        code: 'engine_busy',
        message: busy.message,
        details: <String, Object?>{
          'retryable': true,
          'lane_depth': busy.laneDepth,
        },
      );
    } on NativeQwenRequestCancelled {
      return InferenceResult.fail(
        code: 'cancelled',
        message: 'Native Qwen generation was cancelled before completion',
        details: <String, Object?>{'retryable': false},
      );
    } on NativeQwenCancellationUnavailable {
      return InferenceResult.fail(
        code: 'unavailable',
        message:
            'This native Qwen library does not support request cancellation',
        details: <String, Object?>{'retryable': false},
      );
    } on StateError catch (error) {
      return InferenceResult.fail(
        code: 'native_engine',
        message: error.message,
        details: <String, Object?>{'retryable': false},
      );
    }
    final rawOutput = _stripEosLiteral(completion.text);
    // A tiny cast often emits a bare `</think>` without its opening tag.
    // Tool-call syntax treats that as an ambiguous thinking region and
    // refuses the whole response. Normalize orphan markers for PARSING
    // only; the verbatim rawOutput stays as evidence and presentation is
    // still cleaned below.
    final toolText = _normalizeThinkForTools(
      rawOutput,
      thinkingPrefilled: hasThinkingSwitch && effectiveThinking,
    );
    if (toolText != rawOutput) {
      warnings.add('orphan_think_tokens_normalized');
    }
    final normalized = normalizeNativeTextCalls(
      text: toolText,
      syntax: toolSyntax,
      registry: toolRegistry,
      thinkingPrefilled: hasThinkingSwitch && effectiveThinking,
    );
    if (!normalized.success) {
      return nativeTextNormalizationRefusal(
        normalized: normalized,
        rawOutput: rawOutput,
        promptTokens: completion.promptIds.length,
        completionTokens: completion.ids.length - completion.promptIds.length,
      );
    }
    var structuredOutput = const <String, dynamic>{};
    if (jsonSchema.isNotEmpty) {
      // The raw text is the evidence; the presentation text is the
      // normalized cut (tool spans removed). Either may carry the answer.
      final parsed = nativeTextParseStructuredOutput(
        raw: rawOutput,
        preferred: normalized.data!.presentationText,
      );
      if (!parsed.success) {
        return InferenceResult.fail(
          code: parsed.error!.code,
          message: parsed.error!.message,
          details: parsed.error!.details,
        );
      }
      structuredOutput = parsed.data!;
    }
    return InferenceResult.ok(
      InferenceResponse(
        task: request.task,
        structuredOutput: structuredOutput,
        rawOutput: rawOutput,
        presentationText: _stripEosLiteral(
          _stripThinkSpan(normalized.data!.presentationText),
        ),
        toolCalls: normalized.data!.calls,
        meta: <String, dynamic>{
          'usage': <String, dynamic>{
            'prompt_tokens': completion.promptIds.length,
            'completion_tokens':
                completion.ids.length - completion.promptIds.length,
          },
          'model': model,
          'tool_syntax': toolSyntax?.id,
          'tool_calls_normalized': true,
          'tool_call_sources': normalized.data!.sources,
          'finish_reason': 'stop',
          inferenceSeedMetaKey: ?seed,
        },
      ),
      warnings: warnings,
    );
  }

  @override
  bool get loraAttachSupported => loraAttachProbe();

  /// Attaches (or re-confirms) a runtime LoRA adapter on this client's
  /// engine — the seam the LA brain isolate's serialized attach command
  /// drives. Lazy casts load their weights first (the attach needs a live
  /// engine). Named refusals, never silent ignores: the named
  /// [NativeLoraAttachUnavailable] when the dylib predates the attach ABI,
  /// a [StateError] when the engine cannot load or the cast has no attach
  /// surface, and the engine's own refusal message when the adapter targets
  /// modules the checkpoint does not have.
  @override
  Future<NativeLoraAttachment> attachLora(
    String adapterPath, {
    double scale = 1.0,
  }) async {
    if (_disposed) {
      throw StateError('the native engine client was disposed');
    }
    if (!isAvailable) {
      await load();
      if (!isAvailable) {
        throw StateError(
          'native engine not loaded for this client '
          '(${_loadError ?? 'weights absent or load deferred'})',
        );
      }
    }
    if (!loraAttachProbe()) {
      throw const NativeLoraAttachUnavailable();
    }
    final attach = _attachLora;
    if (attach == null) {
      throw StateError('mlx_native attach_lora_unsupported_cast');
    }
    return attach(adapterPath, scale: scale);
  }

  /// Creates a request-cancellable view of this Qwen client. The view shares  /// the same lazy engine and weights while keeping cancellation request IDs
  /// local to that view, so sibling routers cannot cancel one another.
  CancellableInferenceClient cancellableQwenScope() =>
      _NativeQwenInferenceScope(this);

  /// Marks this client disposed (subsequent [infer] calls answer the
  /// typed `unavailable` failure). Does NOT unload the engine — whoever
  /// loaded it owns its lifetime ([NativeQwenTextEngine.dispose] /
  /// [NativeLfm2TextEngine.dispose]). Not part of the
  /// [InferenceClient] contract.
  void dispose() {
    _disposed = true;
  }

  /// Token-level streaming for a conversational caller. Each event is a
  /// NEW, presentation-clean slice (ChatML tokens and think spans are
  /// removed); the caller owns the single durable final answer. Throws a
  /// named `stream_unavailable` state when the checkpoint or ABI has no
  /// native stream — callers fall back to the awaited [infer] path.
  Stream<String> streamText(
    InferenceRequest request, {
    int maxTokens = 320,
  }) async* {
    if (!isAvailable) await load();
    final engine = _qwenEngine?.call();
    if (engine == null || !engine.supportsStreaming) {
      throw StateError('stream_unavailable');
    }
    final prompt = _render(
      system: request.systemPrompt,
      user: request.prompt,
      messages: nativeTextMessages(request),
      tools: null,
      thinking: thinking,
    );
    var raw = '';
    var emitted = 0;
    // Tag detection MUST run on the accumulated stream: a `<think>` span
    // or an added-token literal split across deltas used to leak its
    // closing half as a bare `</think>` / `<|im_end|>` slice. Hold back a
    // tail that could still become a marker prefix.
    int safeCut(String value) {
      var cut = value.length;
      for (final marker in const <String>[
        '<think>',
        '</think>',
        '<|im_end|>',
        '<|endoftext|>',
        '<|im_start|>',
      ]) {
        for (var prefix = 1; prefix < marker.length; prefix++) {
          if (value.endsWith(marker.substring(0, prefix))) {
            final candidate = value.length - prefix;
            if (candidate < cut) cut = candidate;
          }
        }
      }
      return cut;
    }

    Stream<String> flush(bool finalFlush) async* {
      final cut = finalFlush ? raw.length : safeCut(raw);
      if (cut <= emitted) return;
      final clean = _stripEosLiteral(_stripThinkSpan(raw.substring(0, cut)));
      if (clean.length > emitted) {
        yield clean.substring(emitted);
        emitted = clean.length;
      }
    }

    await for (final delta in engine.generateStream(
      prompt: prompt,
      maxTokens: maxTokens,
      stopOnEos: true,
      eosIds: _eosIds(),
    )) {
      raw += delta.text;
      yield* flush(false);
    }
    yield* flush(true);
  }

  /// Lazy form only: unloads the engine this client loaded (its
  /// `dispose()`) and returns the client to the not-loaded state — the
  /// next [load] re-loads. This is how a long-lived embed (the LA host
  /// restarts its daemon in-process) frees a cast it stopped using
  /// instead of orphaning the weights. No-op on eager clients (they
  /// never own the engine).
  void unloadEngine() {
    _onUnloadEngine?.call();
    _loaded = false;
    _loadError = null;
  }

  /// Set by the lazy factories: disposes the loaded engine box.
  void Function()? _onUnloadEngine;
}

final class _NativeQwenInferenceScope implements CancellableInferenceClient {
  _NativeQwenInferenceScope(this._base);

  final MlxNativeTextClient _base;
  final Set<int> _requestIds = <int>{};
  final Set<Future<InferenceResult<InferenceResponse>>> _inflight =
      <Future<InferenceResult<InferenceResponse>>>{};
  int _cancelEpoch = 0;
  bool _closed = false;

  NativeQwenTextEngine? get _engine => _base._qwenEngine?.call();
  bool get _canCancel => _engine?.supportsRequestCancellation ?? false;

  @override
  String get id => _base.id;
  @override
  Set<InferenceTask> get supportedTasks => _base.supportedTasks;
  @override
  bool get isAvailable => _base.isAvailable && _canCancel && !_closed;

  @override
  Future<void> load() async {
    await _base.load();
  }

  @override
  Future<bool> refreshAvailability() async {
    await _base.refreshAvailability();
    return isAvailable;
  }

  @override
  void resetAvailabilityCache() => _base.resetAvailabilityCache();

  @override
  Future<InferenceResult<InferenceResponse>> infer(
    InferenceRequest request, {
    ToolRegistry? toolRegistry,
  }) {
    if (_closed) {
      return Future.value(
        InferenceResult.fail(
          code: 'unavailable',
          message: 'The cancellable native Qwen scope is closed',
          details: <String, Object?>{'retryable': false},
        ),
      );
    }
    final epoch = _cancelEpoch;
    late final Future<InferenceResult<InferenceResponse>> future;
    future = _base._inferUsing(
      request,
      toolRegistry: toolRegistry,
      generate:
          ({
            required String prompt,
            required int maxTokens,
            required bool stopOnEos,
            required List<int> eosIds,
            double? temperature,
            double? repetitionPenalty,
          }) async {
            if (_closed) {
              throw StateError('cancellable native Qwen scope is closed');
            }
            final engine = _engine;
            if (engine == null || !engine.supportsRequestCancellation) {
              throw const NativeQwenCancellationUnavailable();
            }
            var requestId = 0;
            final completionFuture = engine.generateRequestAsync(
              onRequestCreated: (value) {
                requestId = value;
                _requestIds.add(value);
                if (epoch < _cancelEpoch) engine.cancelRequest(value);
              },
              prompt: prompt,
              maxTokens: maxTokens,
              stopOnEos: stopOnEos,
              eosIds: eosIds,
              cacheScope: _base._qwenCacheScope,
              temperature: temperature,
              repetitionPenalty: repetitionPenalty,
            );
            try {
              final result = await completionFuture;
              return _toRecord(result.promptIds, result.ids, result.text);
            } finally {
              if (requestId != 0) _requestIds.remove(requestId);
            }
          },
    );
    _inflight.add(future);
    return future.whenComplete(() => _inflight.remove(future));
  }

  @override
  void cancelActive() {
    _cancelEpoch++;
    final engine = _engine;
    if (engine == null || !engine.supportsRequestCancellation) return;
    for (final id in List<int>.of(_requestIds)) {
      engine.cancelRequest(id);
    }
  }

  @override
  Future<void> settleActive() async {
    while (_inflight.isNotEmpty) {
      final current = List<Future<InferenceResult<InferenceResponse>>>.of(
        _inflight,
      );
      await Future.wait(
        current.map((future) async {
          try {
            await future;
          } on Object {
            // Settlement is about native completion, not task success.
          }
        }),
      );
    }
  }

  @override
  void close() {
    if (_closed) return;
    _closed = true;
    cancelActive();
  }
}
