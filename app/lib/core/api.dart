import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';

import 'models/admin_models.dart';
import 'models/models.dart';

class ApiError implements Exception {
  final int status;
  final String code;
  final String message;
  const ApiError(this.status, this.code, this.message);

  bool get isUnauthorized => status == 401;
  bool get isNetwork => status == 0;

  @override
  String toString() => message;

  static ApiError from(Object e) {
    if (e is ApiError) return e;
    if (e is DioException) {
      final data = e.response?.data;
      if (data is Map && data['error'] is Map) {
        final err = data['error'] as Map;
        return ApiError(e.response?.statusCode ?? 0, '${err['code']}', '${err['message']}');
      }
      if (e.response != null) {
        return ApiError(e.response!.statusCode ?? 0, 'http', '服务器返回了错误（${e.response!.statusCode}）');
      }
      return switch (e.type) {
        DioExceptionType.connectionTimeout || DioExceptionType.receiveTimeout || DioExceptionType.sendTimeout =>
          const ApiError(0, 'timeout', '连接超时，请检查网络'),
        DioExceptionType.cancel => const ApiError(0, 'cancelled', '已取消'),
        _ => const ApiError(0, 'network', '网络连接失败，请检查网络或服务器地址'),
      };
    }
    return ApiError(0, 'unknown', e.toString());
  }
}

/// Normalises what a user types ("192.168.1.5:8080", "chat.example.com") into a base URL.
String normalizeServer(String input) {
  var s = input.trim();
  if (s.isEmpty) return s;
  if (!s.startsWith('http://') && !s.startsWith('https://')) {
    final isLocal = RegExp(r'^(localhost|127\.|10\.|192\.168\.|172\.(1[6-9]|2\d|3[01])\.)').hasMatch(s) || RegExp(r':\d+$').hasMatch(s);
    s = '${isLocal ? 'http' : 'https'}://$s';
  }
  while (s.endsWith('/')) {
    s = s.substring(0, s.length - 1);
  }
  return s;
}

class SseEvent {
  final String event;
  final Map<String, dynamic> data;
  const SseEvent(this.event, this.data);
}

class Api {
  Api(this.baseUrl, {this.token, this.onUnauthorized})
      : dio = Dio(BaseOptions(
          baseUrl: baseUrl,
          connectTimeout: const Duration(seconds: 12),
          receiveTimeout: const Duration(seconds: 60),
          sendTimeout: const Duration(seconds: 60),
          headers: {if (token != null) 'Authorization': 'Bearer $token'},
        )) {
    dio.interceptors.add(InterceptorsWrapper(onError: (e, h) {
      if (e.response?.statusCode == 401 && token != null) onUnauthorized?.call();
      h.next(e);
    }));
  }

  /// Supplies the current sending device snapshot without coupling API to state.
  Map<String, dynamic> Function()? clientContext;

  final String baseUrl;
  final String? token;
  final void Function()? onUnauthorized;
  final Dio dio;

  Map<String, String> get authHeaders => {if (token != null) 'Authorization': 'Bearer $token'};
  String fileUrl(String id) => '$baseUrl/api/files/$id';
  String asrStreamUrl() {
    final wsBase = baseUrl.startsWith('https://')
        ? 'wss://${baseUrl.substring(8)}'
        : (baseUrl.startsWith('http://') ? 'ws://${baseUrl.substring(7)}' : 'ws://$baseUrl');
    return '$wsBase/api/asr/stream';
  }

  Future<Uint8List> fileBytes(String id) async {
    try {
      final r = await dio.get<List<int>>('/api/files/$id', options: Options(responseType: ResponseType.bytes));
      return Uint8List.fromList(r.data ?? const []);
    } catch (e) {
      throw ApiError.from(e);
    }
  }

  Future<dynamic> _req(String method, String path, {Object? body, Map<String, dynamic>? query, CancelToken? cancel}) async {
    try {
      final r = await dio.request(path, data: body, queryParameters: query, cancelToken: cancel, options: Options(method: method));
      return r.data;
    } catch (e) {
      throw ApiError.from(e);
    }
  }

  // ---- auth ----
  Future<bool> ping() async {
    try {
      final r = await dio.get('/healthz', options: Options(receiveTimeout: const Duration(seconds: 5)));
      return r.data is Map && r.data['ok'] == true;
    } catch (_) {
      return false;
    }
  }

  Future<(String, User)> login(String username, String password, String device) async {
    final d = await _req('POST', '/api/auth/login', body: {'username': username, 'password': password, 'device': device});
    return (d['token'] as String, User.fromJson((d['user'] as Map).cast()));
  }

  Future<void> logout() => _req('POST', '/api/auth/logout');

  /// First-run setup: whether this server still has no accounts.
  Future<bool> needsSetup() async {
    try {
      final d = await _req('GET', '/api/setup');
      return d is Map && d['needs_setup'] == true;
    } catch (_) {
      return false; // older servers have no setup endpoint
    }
  }

  Future<(String, User)> setup({required String code, required String username, required String password, required String displayName, required String device}) async {
    final d = await _req('POST', '/api/setup',
        body: {'code': code, 'username': username, 'password': password, 'display_name': displayName, 'device': device});
    return (d['token'] as String, User.fromJson((d['user'] as Map).cast()));
  }

  Future<Bootstrap> bootstrap() async => Bootstrap.fromJson((await _req('GET', '/api/bootstrap') as Map).cast());

  Future<User> updateMe(Map<String, dynamic> patch) async => User.fromJson((await _req('PATCH', '/api/me', body: patch) as Map).cast());

  // ---- personal memories ----
  Future<MemoriesResult> memories() async => MemoriesResult.fromJson((await _req('GET', '/api/memories') as Map).cast());
  Future<Memory> createMemory(MemoryDraft item) async => Memory.fromJson((await _req('POST', '/api/memories', body: item.toJson()) as Map).cast());
  Future<Memory> updateMemory(String id, {MemoryCategory? category, String? content}) async => Memory.fromJson((await _req('PATCH', '/api/memories/${Uri.encodeComponent(id)}', body: {
    if (category != null) 'category': category.name,
    if (content != null) 'content': memoryToStorage(content),
  }) as Map).cast());
  Future<void> deleteMemory(String id) => _req('DELETE', '/api/memories/${Uri.encodeComponent(id)}');
  Future<void> clearMemories() => _req('DELETE', '/api/memories');
  /// Starts organizing pasted text in the background (replacing any earlier job).
  Future<MemoryImportJob> startMemoryImport(String text) async =>
      MemoryImportJob.fromJson((await _req('POST', '/api/memories/import/preview', body: {'text': text}) as Map).cast());

  /// The current user's import job, or null when there is none.
  Future<MemoryImportJob?> memoryImportJob() async {
    try {
      return MemoryImportJob.fromJson((await _req('GET', '/api/memories/import/preview') as Map).cast());
    } on ApiError catch (e) {
      if (e.status == 404) return null;
      rethrow;
    }
  }

  Future<void> cancelMemoryImport() => _req('DELETE', '/api/memories/import/preview');

  /// Saves confirmed candidates; returns the saved memories and how many were already remembered.
  Future<(List<Memory>, int)> importMemories(List<MemoryDraft> items) async {
    final d = await _req('POST', '/api/memories/import', body: {'items': items.map((i) => i.toJson()).toList()});
    return (_list(d['memories'], Memory.fromJson), (d['skipped'] as num?)?.toInt() ?? 0);
  }

  // ---- personal schedules & reminders ----
  Future<SchedulesResult> schedules() async =>
      SchedulesResult.fromJson((await _req('GET', '/api/schedules') as Map).cast());

  Future<Schedule> createSchedule(ScheduleDraft draft) async =>
      Schedule.fromJson((await _req('POST', '/api/schedules', body: draft.toJson()) as Map).cast());

  Future<Schedule> updateSchedule(String id, Map<String, dynamic> patch) async =>
      Schedule.fromJson((await _req('PATCH', '/api/schedules/${Uri.encodeComponent(id)}', body: patch) as Map).cast());

  Future<Schedule> toggleScheduleComplete(String id, {required bool completed, String? occurrenceDate}) async =>
      Schedule.fromJson((await _req('PATCH', '/api/schedules/${Uri.encodeComponent(id)}', body: {
        'completed': completed,
        if (occurrenceDate != null && occurrenceDate.isNotEmpty) 'occurrence_date': occurrenceDate,
      }) as Map).cast());

  Future<void> deleteSchedule(String id) => _req('DELETE', '/api/schedules/${Uri.encodeComponent(id)}');

  Future<int> clearCompletedSchedules() async {
    final d = await _req('DELETE', '/api/schedules');
    return d is Map ? ((d['deleted'] as num?)?.toInt() ?? 0) : 0;
  }

  // ---- AI scheduled automation tasks ----
  Future<ScheduledTasksResult> scheduledTasks() async =>
      ScheduledTasksResult.fromJson((await _req('GET', '/api/scheduled-tasks') as Map).cast());

  Future<ScheduledTask> createScheduledTask(ScheduledTaskDraft draft) async =>
      ScheduledTask.fromJson((await _req('POST', '/api/scheduled-tasks', body: draft.toJson()) as Map).cast());

  Future<ScheduledTask> updateScheduledTask(String id, Map<String, dynamic> patch) async =>
      ScheduledTask.fromJson((await _req('PATCH', '/api/scheduled-tasks/${Uri.encodeComponent(id)}', body: patch) as Map).cast());

  Future<void> deleteScheduledTask(String id) =>
      _req('DELETE', '/api/scheduled-tasks/${Uri.encodeComponent(id)}');

  Future<void> runScheduledTaskNow(String id) =>
      _req('POST', '/api/scheduled-tasks/${Uri.encodeComponent(id)}/run');

  Future<List<ScheduledTaskRun>> scheduledTaskRuns(String id) async {
    final d = await _req('GET', '/api/scheduled-tasks/${Uri.encodeComponent(id)}/runs');
    return ((d['items'] as List?) ?? const []).map((e) => ScheduledTaskRun.fromJson((e as Map).cast())).toList();
  }

  // ---- conversations ----
  Future<List<Conversation>> conversations({int? before, String? q, int limit = 50}) async {
    final d = await _req('GET', '/api/conversations', query: {
      'limit': limit,
      'before': ?before,
      if (q != null && q.isNotEmpty) 'q': q,
    });
    return ((d['items'] as List?) ?? []).map((e) => Conversation.fromJson((e as Map).cast())).toList();
  }

  Future<ConversationDetail> conversation(String id, {String? focusMessageId}) async {
    final d = (await _req(
      'GET',
      '/api/conversations/$id',
      query: {if (focusMessageId != null && focusMessageId.isNotEmpty) 'focus_message_id': focusMessageId},
    ) as Map)
        .cast<String, dynamic>();
    return ConversationDetail(
      conversation: Conversation.fromJson((d['conversation'] as Map).cast()),
      messages: ((d['messages'] as List?) ?? []).map((e) => Message.fromJson((e as Map).cast())).toList(),
      hasMore: d['has_more'] == true,
      activeMessageId: (d['active_message_id'] as String?) ?? '',
      activeUserId: (d['active_user_id'] as String?) ?? '',
      activeUserName: (d['active_user_name'] as String?) ?? '',
    );
  }

  Future<(List<Message>, bool)> olderMessages(String convId, String before) async {
    final d = await _req('GET', '/api/conversations/$convId/messages', query: {'before': before, 'limit': 60});
    return (((d['items'] as List?) ?? []).map((e) => Message.fromJson((e as Map).cast())).toList(), d['has_more'] == true);
  }

  Future<Conversation> updateConversation(String id, Map<String, dynamic> patch) async =>
      Conversation.fromJson((await _req('PATCH', '/api/conversations/$id', body: patch) as Map).cast());

  Future<void> deleteConversation(String id) => _req('DELETE', '/api/conversations/$id');

  // ---- sharing & family collaboration ----
  Future<List<FamilyMember>> familyMembers() async =>
      _list(((await _req('GET', '/api/family/members')) as Map)['items'], FamilyMember.fromJson);

  Future<List<Conversation>> ownedSharedConversations() async =>
      _list(((await _req('GET', '/api/shared-conversations')) as Map)['items'], Conversation.fromJson);

  Future<Conversation> addConversationMembers(String convId, List<String> userIds) async {
    final d = (await _req('POST', '/api/conversations/$convId/members', body: {'user_ids': userIds}) as Map).cast<String, dynamic>();
    return Conversation.fromJson((d['conversation'] as Map).cast());
  }

  Future<Conversation?> removeConversationMember(String convId, String userId) async {
    final d = (await _req('DELETE', '/api/conversations/$convId/members/$userId') as Map).cast<String, dynamic>();
    return d['conversation'] is Map ? Conversation.fromJson((d['conversation'] as Map).cast()) : null;
  }

  Future<Conversation?> revokeAllConversationMembers(String convId) async {
    final d = (await _req('DELETE', '/api/conversations/$convId/members') as Map).cast<String, dynamic>();
    return d['conversation'] is Map ? Conversation.fromJson((d['conversation'] as Map).cast()) : null;
  }

  Future<int> deleteConversationMessage(String convId, String msgId) async {
    final d = (await _req('DELETE', '/api/conversations/$convId/messages/$msgId') as Map).cast<String, dynamic>();
    return (d['deleted'] as num?)?.toInt() ?? 0;
  }

  Future<int> deleteConversationMessages(String convId, List<String> msgIds) async {
    final d = (await _req('POST', '/api/conversations/$convId/messages/delete', body: {'message_ids': msgIds}) as Map).cast<String, dynamic>();
    return (d['deleted'] as num?)?.toInt() ?? 0;
  }

  Future<ConversationSyncResult> syncConversation(String convId, {int since = 0}) async {
    final d = (await _req('GET', '/api/conversations/$convId/sync', query: {if (since > 0) 'since': since}) as Map).cast<String, dynamic>();
    final changed = d['changed'] == true;
    return ConversationSyncResult(
      changed: changed,
      updatedAt: (d['updated_at'] as num?)?.toInt() ?? 0,
      conversation: d['conversation'] is Map ? Conversation.fromJson((d['conversation'] as Map).cast()) : null,
      messages: changed ? ((d['messages'] as List?) ?? []).map((e) => Message.fromJson((e as Map).cast())).toList() : const [],
      hasMore: d['has_more'] == true,
      activeMessageId: (d['active_message_id'] as String?) ?? '',
      activeUserId: (d['active_user_id'] as String?) ?? '',
      activeUserName: (d['active_user_name'] as String?) ?? '',
    );
  }

  Future<ConversationShare> createConversationShare(String convId, {List<String>? messageIds}) async {
    final d = (await _req('POST', '/api/conversations/$convId/shares', body: {
      if (messageIds != null && messageIds.isNotEmpty) 'message_ids': messageIds,
    }) as Map)
        .cast<String, dynamic>();
    return ConversationShare.fromJson(d);
  }

  Future<List<ConversationShare>> userShares() async =>
      _list(((await _req('GET', '/api/shares')) as Map)['items'], ConversationShare.fromJson);

  Future<void> revokeShare(String shareId) => _req('DELETE', '/api/shares/$shareId');

  Future<ConversationShare> previewShare(String code) async =>
      ConversationShare.fromJson((await _req('GET', '/api/shares/${Uri.encodeComponent(code)}/preview') as Map).cast());

  Future<Conversation> importShare(String code) async {
    final d = (await _req('POST', '/api/shares/${Uri.encodeComponent(code)}/import') as Map).cast<String, dynamic>();
    return Conversation.fromJson((d['conversation'] as Map).cast());
  }

  // ---- chat ----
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
    final d = await _req('POST', '/api/chat', body: {
      'conversation_id': ?conversationId,
      'assistant_id': ?assistantId,
      'model_id': ?modelId,
      'content': content,
      if (clientContext != null) 'client_context': clientContext!(),
      'attachments': attachments.map((a) => {'file_id': a.fileId}).toList(),
      if (quotedComponent != null) 'quoted_component': quotedComponent.toRequestRef(),
      'edit_of': ?editOf,
      'think': think,
      if (consult) 'consult': true,
      if (isPrivate) 'private': true,
    });
    return SendResult.fromJson((d as Map).cast());
  }

  Future<SendResult> regenerate(String convId, {String? modelId, bool think = false}) async {
    final d = await _req('POST', '/api/conversations/$convId/regenerate', body: {'model_id': ?modelId, 'think': think});
    return SendResult.fromJson((d as Map).cast());
  }

  Future<MessageComponent> updateMessageComponentState(
    String messageId,
    String compId,
    Map<String, dynamic> state,
  ) =>
      updateMessageComponent(messageId, compId, state: state);

  Future<MessageComponent> updateMessageComponent(
    String messageId,
    String compId, {
    Map<String, dynamic>? data,
    Map<String, dynamic>? state,
  }) async {
    final d = await _req(
      'PATCH',
      '/api/messages/${Uri.encodeComponent(messageId)}/components/${Uri.encodeComponent(compId)}',
      body: {
        'data': ?data,
        'state': ?state,
      },
    );
    final comp = (d as Map)['component'];
    return comp is Map
        ? MessageComponent.fromJson(comp.cast())
        : MessageComponent(id: compId, kind: '', data: data ?? const {}, state: state ?? const {});
  }

  Future<void> deleteMessageComponent(String messageId, String compId) =>
      _req('DELETE', '/api/messages/${Uri.encodeComponent(messageId)}/components/${Uri.encodeComponent(compId)}');

  // ---- live component entities & version history ----
  Future<ComponentEntity> getComponentEntity(String entityId) async {
    final d = await _req('GET', '/api/components/${Uri.encodeComponent(entityId)}');
    return ComponentEntity.fromJson((d as Map).cast());
  }

  Future<ComponentVersionsResponse> listComponentVersions(String entityId) async {
    final d = await _req('GET', '/api/components/${Uri.encodeComponent(entityId)}/versions');
    return ComponentVersionsResponse.fromJson((d as Map).cast());
  }

  Future<ComponentEntity> updateComponentEntity(
    String entityId, {
    Map<String, dynamic>? data,
    Map<String, dynamic>? state,
    String? changeSummary,
  }) async {
    final d = await _req(
      'PATCH',
      '/api/components/${Uri.encodeComponent(entityId)}',
      body: {
        'data': ?data,
        'state': ?state,
        'change_summary': ?changeSummary,
      },
    );
    return ComponentEntity.fromJson((d as Map).cast());
  }

  Future<void> deleteComponentEntity(String entityId) =>
      _req('DELETE', '/api/components/${Uri.encodeComponent(entityId)}');

  // ---- pinned components ----
  Future<List<PinnedComponent>> pinnedComponents() async {
    final d = await _req('GET', '/api/pinned-components');
    return ((d['items'] as List?) ?? const []).map((e) => PinnedComponent.fromJson((e as Map).cast())).toList();
  }

  Future<PinnedComponent> pinComponent(String messageId, String compId) async {
    final d = await _req('POST', '/api/pinned-components', body: {
      'message_id': messageId,
      'component_id': compId,
    });
    return PinnedComponent.fromJson((d as Map).cast());
  }

  Future<void> unpinComponent(String messageId, String compId) =>
      _req('DELETE', '/api/pinned-components/${Uri.encodeComponent(messageId)}/${Uri.encodeComponent(compId)}');

  Future<List<PinnedComponent>> reorderPinnedComponents(List<String> pinIds) async {
    final d = await _req('PUT', '/api/pinned-components/order', body: {'ids': pinIds});
    return ((d['items'] as List?) ?? const []).map((e) => PinnedComponent.fromJson((e as Map).cast())).toList();
  }

  // ---- home suggestions ----
  Future<List<HomeSuggestion>> homeSuggestions() async {
    final d = await _req('GET', '/api/suggestions');
    return ((d['items'] as List?) ?? const []).map((e) => HomeSuggestion.fromJson((e as Map).cast())).toList();
  }

  Future<void> cancel(String messageId) => _req('POST', '/api/messages/$messageId/cancel');

  /// Opens the SSE stream for a generation. The stream ends after `done`
  /// or throws on network failure (callers reconnect; the server replays a snapshot).
  Stream<SseEvent> stream(String messageId, CancelToken cancel) async* {
    Response<ResponseBody> resp;
    try {
      resp = await dio.get<ResponseBody>(
        '/api/messages/$messageId/stream',
        cancelToken: cancel,
        options: Options(responseType: ResponseType.stream, receiveTimeout: const Duration(seconds: 45), headers: {'Accept': 'text/event-stream'}),
      );
    } catch (e) {
      throw ApiError.from(e);
    }
    var event = 'message';
    final data = StringBuffer();
    try {
      await for (final line in resp.data!.stream.cast<List<int>>().transform(utf8.decoder).transform(const LineSplitter())) {
        if (line.isEmpty) {
          if (data.isNotEmpty) {
            final decoded = jsonDecode(data.toString());
            yield SseEvent(event, decoded is Map ? decoded.cast<String, dynamic>() : {});
          }
          event = 'message';
          data.clear();
        } else if (line.startsWith('event:')) {
          event = line.substring(6).trim();
        } else if (line.startsWith('data:')) {
          if (data.isNotEmpty) data.write('\n');
          data.write(line.substring(5).trimLeft());
        }
      }
    } catch (e) {
      throw ApiError.from(e);
    }
  }

  // ---- files ----
  Future<Attachment> upload(Uint8List bytes, String filename, {bool isPrivate = false, void Function(double)? onProgress}) async {
    final form = FormData.fromMap({'file': MultipartFile.fromBytes(bytes, filename: filename)});
    try {
      final r = await dio.post(
        '/api/files',
        data: form,
        queryParameters: isPrivate ? const {'private': '1'} : null,
        onSendProgress: (a, b) => onProgress?.call(b > 0 ? a / b : 0),
      );
      final d = (r.data as Map).cast<String, dynamic>();
      return Attachment(fileId: d['id'], mime: d['mime'], width: d['width'] ?? 0, height: d['height'] ?? 0);
    } catch (e) {
      throw ApiError.from(e);
    }
  }

  Future<String> transcribe(String path) async {
    final form = FormData.fromMap({'file': await MultipartFile.fromFile(path, filename: 'voice.m4a')});
    final d = await _req('POST', '/api/audio/transcriptions', body: form);
    return (d['text'] as String?) ?? '';
  }

  // ---- app update ----
  Future<Map<String, dynamic>> appVersion() async => ((await _req('GET', '/api/app/version')) as Map).cast();

  // ---- admin ----
  Future<List<User>> adminUsers() async => ((await _req('GET', '/api/admin/users')) as List).map((e) => User.fromJson((e as Map).cast())).toList();
  Future<User> adminCreateUser(Map<String, dynamic> body) async => User.fromJson((await _req('POST', '/api/admin/users', body: body) as Map).cast());
  Future<User> adminUpdateUser(String id, Map<String, dynamic> body) async =>
      User.fromJson((await _req('PATCH', '/api/admin/users/$id', body: body) as Map).cast());
  Future<void> adminDeleteUser(String id) => _req('DELETE', '/api/admin/users/$id');
  Future<Map<String, dynamic>> adminSettings() async => ((await _req('GET', '/api/admin/settings')) as Map).cast();
  Future<Map<String, dynamic>> adminPutSettings(Map<String, dynamic> body) async => ((await _req('PUT', '/api/admin/settings', body: body)) as Map).cast();
  Future<UsageReport> adminUsage(int days) async => UsageReport.fromJson(((await _req('GET', '/api/admin/usage', query: {'days': days})) as Map).cast());
  Future<AdminAsrState> adminAsr() async => AdminAsrState.fromJson(((await _req('GET', '/api/admin/asr')) as Map).cast());
  Future<AdminAsrState> adminPutAsr(Map<String, dynamic> body) async => AdminAsrState.fromJson(((await _req('PUT', '/api/admin/asr', body: body)) as Map).cast());
  Future<AsrTestResult> adminTestAsr(Map<String, dynamic> body) async => AsrTestResult.fromJson(((await _req('POST', '/api/admin/asr/test', body: body)) as Map).cast());
  Future<AdminSearchState> adminSearch() async => AdminSearchState.fromJson(((await _req('GET', '/api/admin/search')) as Map).cast());
  Future<AdminSearchState> adminPutSearch(Map<String, dynamic> body) async =>
      AdminSearchState.fromJson(((await _req('PUT', '/api/admin/search', body: body)) as Map).cast());
  Future<SearchTestResult> adminTestSearch(Map<String, dynamic> body) async =>
      SearchTestResult.fromJson(((await _req('POST', '/api/admin/search/test', body: body)) as Map).cast());

  // ---- admin: providers & models ----
  static List<T> _list<T>(dynamic d, T Function(Map<String, dynamic>) f) => ((d as List?) ?? const []).map((e) => f((e as Map).cast<String, dynamic>())).toList();

  Future<List<ProviderPreset>> adminPresets() async => _list(await _req('GET', '/api/admin/provider-presets'), ProviderPreset.fromJson);
  Future<List<AdminProvider>> adminProviders() async => _list(await _req('GET', '/api/admin/providers'), AdminProvider.fromJson);
  Future<AdminProvider> adminCreateProvider(Map<String, dynamic> body) async =>
      AdminProvider.fromJson((await _req('POST', '/api/admin/providers', body: body) as Map).cast());
  Future<AdminProvider> adminUpdateProvider(String id, Map<String, dynamic> body) async =>
      AdminProvider.fromJson((await _req('PATCH', '/api/admin/providers/$id', body: body) as Map).cast());
  Future<ModelSettings> adminDeleteProvider(String id) async => ModelSettings.fromJson((await _req('DELETE', '/api/admin/providers/$id') as Map).cast());
  Future<ProviderTestResult> adminTestProvider(Map<String, dynamic> body) async =>
      ProviderTestResult.fromJson((await _req('POST', '/api/admin/providers/test', body: body) as Map).cast());
  Future<List<UpstreamItem>> adminUpstreamModels(String providerId) async =>
      _list(((await _req('GET', '/api/admin/providers/$providerId/upstream-models')) as Map)['items'], UpstreamItem.fromJson);

  Future<List<AdminModel>> adminModels() async => _list(await _req('GET', '/api/admin/models'), AdminModel.fromJson);
  Future<AdminModel> adminCreateModel(Map<String, dynamic> body) async => AdminModel.fromJson((await _req('POST', '/api/admin/models', body: body) as Map).cast());
  Future<AdminModel> adminUpdateModel(String id, Map<String, dynamic> body) async =>
      AdminModel.fromJson((await _req('PATCH', '/api/admin/models/$id', body: body) as Map).cast());
  Future<ModelSettings> adminDeleteModel(String id) async => ModelSettings.fromJson((await _req('DELETE', '/api/admin/models/$id') as Map).cast());
  Future<List<AdminModel>> adminBatchModels(String providerId, List<Map<String, dynamic>> models) async =>
      _list(((await _req('POST', '/api/admin/models/batch', body: {'provider_id': providerId, 'models': models})) as Map)['items'], AdminModel.fromJson);
  Future<List<AdminModel>> adminReorderModels(List<String> ids) async => _list(await _req('PUT', '/api/admin/models/order', body: {'ids': ids}), AdminModel.fromJson);
  Future<ModelTestResult> adminTestModel(String id, {bool think = false, bool image = false}) async {
    try {
      // Drawing a test picture takes half a minute or more.
      final wait = Duration(seconds: image ? 250 : 100);
      final r = await dio.post('/api/admin/models/$id/test', data: {'think': think}, options: Options(receiveTimeout: wait));
      return ModelTestResult.fromJson((r.data as Map).cast());
    } catch (e) {
      throw ApiError.from(e);
    }
  }

  Future<ModelSettings> adminModelSettings() async => ModelSettings.fromJson((await _req('GET', '/api/admin/settings') as Map).cast());
  Future<ModelSettings> adminPutModelSettings(Map<String, String> body) async =>
      ModelSettings.fromJson((await _req('PUT', '/api/admin/settings', body: body) as Map).cast());
}

class ConversationDetail {
  final Conversation conversation;
  final List<Message> messages;
  final bool hasMore;
  final String activeMessageId;
  final String activeUserId;
  final String activeUserName;
  const ConversationDetail({
    required this.conversation,
    required this.messages,
    required this.hasMore,
    required this.activeMessageId,
    this.activeUserId = '',
    this.activeUserName = '',
  });
}

class ConversationSyncResult {
  final bool changed;
  final int updatedAt;
  final Conversation? conversation;
  final List<Message> messages;
  final bool hasMore;
  final String activeMessageId;
  final String activeUserId;
  final String activeUserName;
  const ConversationSyncResult({
    required this.changed,
    required this.updatedAt,
    this.conversation,
    this.messages = const [],
    this.hasMore = false,
    this.activeMessageId = '',
    this.activeUserId = '',
    this.activeUserName = '',
  });
}

class SendResult {
  final Conversation conversation;
  final Message? userMessage;
  final Message assistant;
  const SendResult(this.conversation, this.userMessage, this.assistant);
  factory SendResult.fromJson(Map<String, dynamic> j) => SendResult(
        Conversation.fromJson((j['conversation'] as Map).cast()),
        j['user_message'] == null ? null : Message.fromJson((j['user_message'] as Map).cast()),
        Message.fromJson((j['assistant_message'] as Map).cast()),
      );
}
