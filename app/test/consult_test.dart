import 'package:dio/dio.dart';
import 'package:family_chat/core/api.dart';
import 'package:family_chat/core/models/models.dart';
import 'package:family_chat/core/storage.dart';
import 'package:family_chat/state/chat.dart';
import 'package:family_chat/state/session.dart';
import 'package:family_chat/ui/features/chat/components/chat_components.dart';
import 'package:family_chat/ui/theme/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _MemStorage implements Storage {
  _MemStorage(this.prefs);
  @override
  final SharedPreferences prefs;
  final Map<String, Object?> cache = {};

  @override
  Future<String?> readToken() async => 'test-token';
  @override
  Future<void> writeToken(String? t) async {}
  @override
  Future<dynamic> readCache(String key) async => cache[key];
  @override
  Future<void> writeCache(String key, Object? value) async => cache[key] = value;
  @override
  Future<void> deleteCache(String key) async => cache.remove(key);
  @override
  Future<void> clearCache() async => cache.clear();
}

class _ConsultApi extends Api {
  _ConsultApi() : super('http://localhost:8080', token: 'test');
  final List<bool> consults = [];

  @override
  Future<List<Conversation>> conversations({int? before, String? q, int limit = 50}) async => const [];

  @override
  Future<SendResult> send({
    String? conversationId,
    String? assistantId,
    String? modelId,
    required String content,
    List<Attachment> attachments = const [],
    QuotedComponent? quotedComponent,
    String? editOf,
    bool think = false,
    bool consult = false,
    bool isPrivate = false,
  }) async {
    consults.add(consult);
    final n = consults.length;
    final now = DateTime.now().millisecondsSinceEpoch;
    return SendResult(
      Conversation(id: 'c1', title: '', pinned: false, createdAt: now, updatedAt: now),
      Message(id: 'u-$n', conversationId: 'c1', role: 'user', content: content, createdAt: now),
      Message(id: 'a-$n', conversationId: 'c1', role: 'assistant', status: MsgStatus.streaming, createdAt: now),
    );
  }

  @override
  Stream<SseEvent> stream(String messageId, CancelToken cancel) async* {
    yield SseEvent('done', {
      'message': {'id': messageId, 'conversation_id': 'c1', 'role': 'assistant', 'content': '好的', 'status': 'done'},
    });
  }
}

class _StubSession extends SessionNotifier {
  _StubSession(this._api);
  final Api _api;

  @override
  Session build() => Session(
    status: SessionStatus.loggedIn,
    server: 'http://localhost:8080',
    api: _api,
    boot: const Bootstrap(
      user: User(id: 'u1', username: 'mama', displayName: '妈妈', avatar: '🌸', role: 'member'),
      models: [ChatModel(id: 'm1', displayName: 'Claude', description: '', vision: false, think: false)],
      assistants: [],
      defaultModelId: 'm1',
      voiceInput: false,
    ),
  );
}

const _card = MessageComponent(
  id: 'k1',
  kind: 'consult',
  data: {
    'question': '14 个月还不会走路要紧吗？',
    'experts': [
      {'model': 'Gemini Carbon', 'role': '行动方案', 'status': 'done', 'opinion': '**每天**扶着走 10 分钟，多爬楼梯玩具。'},
      {'model': 'GPT Astra', 'role': '风险把关', 'status': 'done', 'opinion': '18 个月仍不能独走再就诊儿保科。'},
      {'model': 'Claude Opus', 'role': '客观评估', 'status': 'error', 'error': 'timeout'},
    ],
  },
);

Widget _host(Widget child) => MaterialApp(
  theme: buildTheme(Brightness.light),
  home: Scaffold(
    body: SingleChildScrollView(padding: const EdgeInsets.all(16), child: child),
  ),
);

void main() {
  testWidgets('consult card folds by default and shows one fold per expert on phones', (tester) async {
    tester.view.physicalSize = const Size(400, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(_host(const ChatComponentCard(messageId: 'm1', component: _card, isLastMessage: true)));
    expect(find.text('2 位专家的原始意见'), findsOneWidget);
    expect(find.text('行动方案'), findsNothing);

    await tester.tap(find.text('2 位专家的原始意见'));
    await tester.pumpAndSettle();
    expect(find.text('行动方案'), findsOneWidget);
    expect(find.text('这位专家这次没能给出意见'), findsOneWidget);
    // Collapsed folds show a plain teaser without Markdown markers.
    expect(find.textContaining('每天 扶着走'), findsOneWidget);

    await tester.tap(find.text('Gemini Carbon'));
    await tester.pumpAndSettle();
    expect(find.textContaining('每天 扶着走'), findsNothing);
    expect(find.textContaining('扶着走 10 分钟', findRichText: true), findsOneWidget);
  });

  testWidgets('consult card lays experts side by side on wide windows', (tester) async {
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(_host(const ChatComponentCard(messageId: 'm1', component: _card, isLastMessage: true)));
    await tester.tap(find.text('2 位专家的原始意见'));
    await tester.pumpAndSettle();

    final gemini = tester.getTopLeft(find.text('Gemini Carbon'));
    final gpt = tester.getTopLeft(find.text('GPT Astra'));
    expect(gemini.dy, gpt.dy);
    expect(gpt.dx, greaterThan(gemini.dx));
    expect(find.textContaining('18 个月仍不能独走', findRichText: true), findsOneWidget);
  });

  testWidgets('consult card shows the disagreement and second-round replies', (tester) async {
    tester.view.physicalSize = const Size(400, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    const card = MessageComponent(
      id: 'k2',
      kind: 'consult',
      data: {
        'disagreement': '一方认为正常，一方建议就医',
        'experts': [
          {'model': 'Gemini Carbon', 'role': '行动方案', 'status': 'done', 'opinion': '先观察。', 'rebuttal': '同意观察到 18 个月。', 'rebuttal_status': 'done'},
          {'model': 'GPT Astra', 'role': '风险把关', 'status': 'done', 'opinion': '建议就医。', 'rebuttal_status': 'error'},
        ],
      },
    );
    await tester.pumpWidget(_host(const ChatComponentCard(messageId: 'm1', component: card, isLastMessage: true)));
    expect(find.textContaining('已交叉质询'), findsOneWidget);
    await tester.tap(find.text('2 位专家的原始意见'));
    await tester.pumpAndSettle();
    expect(find.textContaining('一方认为正常', findRichText: true), findsOneWidget);
    await tester.tap(find.text('Gemini Carbon'));
    await tester.tap(find.text('GPT Astra'));
    await tester.pumpAndSettle();
    expect(find.text('第二轮回应'), findsNWidgets(2));
    expect(find.textContaining('同意观察到 18 个月', findRichText: true), findsOneWidget);
    expect(find.text('这位专家这次没能回应'), findsOneWidget);
  });

  test('consult applies to the next message only', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final api = _ConsultApi();
    final container = ProviderContainer(
      overrides: [storageProvider.overrideWithValue(_MemStorage(prefs)), sessionProvider.overrideWith(() => _StubSession(api))],
    );
    addTearDown(container.dispose);

    final chat = container.read(chatProvider.notifier);
    chat.setConsult(true);
    expect(container.read(chatProvider).consult, isTrue);
    await chat.send('孩子 14 个月还不会走路');
    expect(container.read(chatProvider).consult, isFalse);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    await chat.send('谢谢');
    expect(api.consults, [true, false]);
  });
}
