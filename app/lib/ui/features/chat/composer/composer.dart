import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/models/models.dart';
import '../../../../platform/media/image_input.dart';
import '../../../../platform/platform_capabilities.dart';
import '../../../../state/chat.dart';
import '../../../../state/incoming_share.dart';
import '../../../../state/session.dart';
import '../../../theme/icons.dart';
import '../../../theme/theme.dart';
import '../../../widgets/base_widgets.dart';
import '../../../widgets/sheets.dart';
import 'quote_bar.dart';
import 'voice_button.dart';

/// The input area: text, photos, deep-thinking toggle and send / stop.
class Composer extends ConsumerStatefulWidget {
  const Composer({super.key, this.focusNode});
  final FocusNode? focusNode;

  @override
  ConsumerState<Composer> createState() => ComposerState();
}

class ComposerState extends ConsumerState<Composer> {
  final _ctrl = TextEditingController();
  late final FocusNode _focus = widget.focusNode ?? FocusNode();
  final List<PickedImage> _images = [];
  bool _picking = false;
  Future<void> _shareQueue = Future.value();

  @override
  void initState() {
    super.initState();
    _ctrl.addListener(() => setState(() {}));
  }

  @override
  void dispose() {
    _ctrl.dispose();
    if (widget.focusNode == null) _focus.dispose();
    super.dispose();
  }

  /// Used by suggestion chips on the welcome screen.
  void sendText(String text) {
    ref.read(chatProvider.notifier).send(text);
  }

  /// Dismisses focus and soft keyboard from the input field.
  void unfocus() => _focus.unfocus();

  /// Clears unsent text and removes any locally compressed draft images.
  void clearDraft() {
    for (final img in _images) {
      ImageInput.discard(img.path);
    }
    _ctrl.clear();
    if (_images.isNotEmpty && mounted) setState(() => _images.clear());
  }

  /// Populates the input box with text and/or images shared from external apps without auto-sending.
  Future<void> applyShared({
    String text = '',
    List<String> imagePaths = const [],
    int totalImages = 0,
    int failedImages = 0,
  }) =>
      _shareQueue = _shareQueue.then(
        (_) => _applySharedNow(text: text, imagePaths: imagePaths, totalImages: totalImages, failedImages: failedImages),
      );

  Future<void> _applySharedNow({
    required String text,
    required List<String> imagePaths,
    required int totalImages,
    required int failedImages,
  }) async {
    if (!mounted) return;
    final trimmed = text.trim();
    if (trimmed.isNotEmpty) {
      final existing = _ctrl.text.trim();
      final merged = existing.isEmpty ? trimmed : '$existing\n$trimmed';
      _ctrl.value = TextEditingValue(
        text: merged,
        selection: TextSelection.collapsed(offset: merged.length),
      );
    }

    var added = 0;
    var decodeFailed = failedImages;
    final room = 9 - _images.length;
    final overflow = totalImages > room || imagePaths.length > room;
    final input = ref.read(imageInputProvider);
    for (final path in imagePaths.take(room)) {
      final temporary = SharedPayload.isTemporaryCopy(path);
      try {
        final img = await input.prepare(path, sourceIsTemporary: temporary);
        if (img != null && mounted) {
          setState(() => _images.add(img));
          added++;
        } else {
          decodeFailed++;
        }
      } catch (_) {
        decodeFailed++;
      } finally {
        if (temporary) ImageInput.discard(path);
      }
    }
    for (final extra in imagePaths.skip(room)) {
      if (SharedPayload.isTemporaryCopy(extra)) ImageInput.discard(extra);
    }

    if (!mounted) return;
    if (overflow) {
      showToast(context, '最多同时发 9 张图片，已选取前 9 张');
    } else if (added == 0 && decodeFailed > 0) {
      showToast(context, '没能读取分享过来的图片');
    } else if (added > 0) {
      final chat = ref.read(chatProvider);
      final boot = ref.read(sessionProvider).boot;
      final model = boot?.effectiveModel(chat.modelId, chat.assistantId);
      if (model != null && !model.vision) {
        showToast(context, '当前模型「${model.displayName}」看不了图片，点顶部可切换模型');
      }
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _focus.requestFocus();
    });
  }

  void _send() {
    final text = _ctrl.text.trim();
    if (text.isEmpty && _images.isEmpty) return;
    final chat = ref.read(chatProvider);
    if (chat.busy) return;
    final boot = ref.read(sessionProvider).boot;
    final model = boot?.effectiveModel(chat.modelId, chat.assistantId);
    if (_images.isNotEmpty && model != null && !model.vision) {
      showToast(context, '当前模型「${model.displayName}」看不了图片，请换一个模型');
      return;
    }
    HapticFeedback.lightImpact();
    ref.read(chatProvider.notifier).send(text, images: List.of(_images));
    _ctrl.clear();
    setState(() => _images.clear());
  }

  KeyEventResult _onDesktopKey(FocusNode node, KeyEvent event) {
    final enter = event.logicalKey == LogicalKeyboardKey.enter || event.logicalKey == LogicalKeyboardKey.numpadEnter;
    if (!enter || event is KeyUpEvent) return KeyEventResult.ignored;
    final keyboard = HardwareKeyboard.instance;
    // Shift/Alt+Enter: newline. While an IME is composing (pinyin), Enter
    // commits the candidate and must not send.
    if (keyboard.isShiftPressed || keyboard.isAltPressed || _ctrl.value.composing.isValid) return KeyEventResult.ignored;
    if (event is KeyDownEvent) _send();
    return KeyEventResult.handled;
  }

  void _sendVoice(String text) {
    if (ref.read(chatProvider).busy) {
      _ctrl.text = text;
      return;
    }
    ref.read(chatProvider.notifier).send(text, images: List.of(_images));
    setState(() => _images.clear());
  }

  Future<void> _pick({required bool camera}) async {
    if (_picking) return;
    _picking = true;
    final input = ref.read(imageInputProvider);
    try {
      final room = 9 - _images.length;
      final paths = camera ? [?await input.takePhoto()] : await input.pickFromGallery(limit: room);
      for (final path in paths.take(room)) {
        final img = await input.prepare(path);
        if (img != null && mounted) setState(() => _images.add(img));
      }
    } catch (e) {
      if (mounted) showToast(context, '没能打开${camera ? '相机' : '相册'}，请检查权限');
    } finally {
      _picking = false;
    }
  }

  void _addPhotos() {
    FocusScope.of(context).unfocus();
    if (!ref.read(imageInputProvider).canTakePhoto) {
      // No camera here (desktop): go straight to the file chooser.
      _pick(camera: false);
      return;
    }
    showActionSheet(context, actions: [
      SheetAction(AppIcons.camera, '拍照', () => _pick(camera: true)),
      SheetAction(AppIcons.image, '从相册选择', () => _pick(camera: false)),
    ]);
  }

  @override
  Widget build(BuildContext context) {
    // Wipe unsent text & picked images whenever navigating out of a private session.
    ref.listen(chatProvider.select((s) => (s.isPrivate, s.epoch)), (prev, next) {
      if (prev != null && prev.$1 && prev != next) {
        clearDraft();
      }
    });
    // Focus the composer when a component quote is newly attached.
    ref.listen(chatProvider.select((s) => s.pendingQuote), (prev, next) {
      if (next != null && !identical(prev, next)) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _focus.requestFocus();
        });
      }
    });
    final p = context.pal;
    final chat = ref.watch(chatProvider);
    final quote = chat.pendingQuote;
    final boot = ref.watch(sessionProvider).boot;
    final model = boot?.effectiveModel(chat.modelId, chat.assistantId);
    final canSend = (_ctrl.text.trim().isNotEmpty || _images.isNotEmpty) && !chat.busy;
    final showMic = boot?.voiceInput == true && !chat.busy && _ctrl.text.trim().isEmpty;
    final canTakePhoto = ref.watch(imageInputProvider).canTakePhoto;
    final isDesktop = ref.watch(platformCapabilitiesProvider).isDesktop;

    return Container(
      margin: const EdgeInsets.fromLTRB(12, 4, 12, 10),
      decoration: BoxDecoration(
        color: p.surface,
        borderRadius: BorderRadius.circular(28),
        border: Border.all(color: chat.isPrivate ? p.privateAccent.withValues(alpha: 0.35) : p.line),
        boxShadow: [BoxShadow(color: p.shadow, blurRadius: 24, offset: const Offset(0, 6))],
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          AnimatedSize(
            duration: const Duration(milliseconds: 220),
            curve: Curves.easeOutCubic,
            child: quote == null
                ? const SizedBox(width: double.infinity)
                : ComposerQuoteBar(
                    quote: quote,
                    onDismiss: () => ref.read(chatProvider.notifier).setPendingQuote(null),
                  ),
          ),
          AnimatedSize(
            duration: const Duration(milliseconds: 220),
            curve: Curves.easeOutCubic,
            child: _images.isEmpty
                ? const SizedBox(width: double.infinity)
                : SizedBox(
                    height: 84,
                    child: ListView.separated(
                      scrollDirection: Axis.horizontal,
                      padding: const EdgeInsets.fromLTRB(14, 12, 14, 0),
                      itemCount: _images.length,
                      separatorBuilder: (_, _) => const SizedBox(width: 8),
                      itemBuilder: (_, i) => Stack(clipBehavior: Clip.none, children: [
                        ClipRRect(
                          borderRadius: BorderRadius.circular(12),
                          child: Image.memory(_images[i].bytes, width: 72, height: 72, fit: BoxFit.cover, cacheWidth: 216),
                        ),
                        Positioned(
                          right: -6,
                          top: -6,
                          child: Pressable(
                            onTap: () => setState(() => _images.removeAt(i)),
                            child: Container(
                              padding: const EdgeInsets.all(3.5),
                              decoration: const BoxDecoration(color: Color(0xCC000000), shape: BoxShape.circle),
                              child: const AppIcon(AppIcons.closeSmall, size: 13.5, color: Colors.white),
                            ),
                          ),
                        ),
                      ]),
                    ),
                  ),
          ),
          Focus(
            // Desktop: Enter sends, Shift+Enter inserts a newline.
            canRequestFocus: false,
            skipTraversal: true,
            onKeyEvent: isDesktop ? _onDesktopKey : null,
            child: TextField(
              controller: _ctrl,
              focusNode: _focus,
              minLines: 1,
              maxLines: 6,
              textInputAction: TextInputAction.send,
              keyboardType: TextInputType.text,
              onSubmitted: (_) => _send(),
              style: const TextStyle(fontSize: 17, height: 1.45),
              decoration: InputDecoration(
                hintText: chat.isPrivate
                    ? (_images.isEmpty ? '在隐私对话中提问…' : '想问这张图片什么？（离开后清除）')
                    : quote != null
                        ? '关于这张卡片，想问什么…'
                        : (_images.isEmpty ? '有什么问题尽管问我…' : '想问这张图片什么？'),
                filled: false,
                border: InputBorder.none,
                enabledBorder: InputBorder.none,
                focusedBorder: InputBorder.none,
                contentPadding: const EdgeInsets.fromLTRB(20, 14, 20, 6),
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(8, 0, 8, 8),
            child: Row(
              children: [
                _ToolButton(
                  icon: canTakePhoto ? AppIcons.camera : AppIcons.image,
                  label: canTakePhoto ? '拍照/图片' : '添加图片',
                  onTap: chat.busy ? null : _addPhotos,
                ),
                if (model?.think == true) ...[
                  const SizedBox(width: 6),
                  _ToggleChip(
                    on: chat.think,
                    icon: chat.think ? AppIcons.thinkOn : AppIcons.thinkOff,
                    label: '深度思考',
                    tooltip: chat.think ? '关闭深度思考' : '开启深度思考',
                    onTap: () => ref.read(chatProvider.notifier).setThink(!chat.think),
                  ),
                ],
                const SizedBox(width: 6),
                _ToggleChip(
                  on: chat.consult,
                  icon: AppIcons.family,
                  label: '会诊',
                  tooltip: chat.consult ? '取消专家会诊' : '专家会诊：请几位顶级模型分别出意见，再汇总成方案（仅对下一条消息生效）',
                  onTap: () => ref.read(chatProvider.notifier).setConsult(!chat.consult),
                ),
                const Spacer(),
                if (showMic) ...[
                  VoiceButton(onText: _sendVoice),
                  if (_images.isNotEmpty) const SizedBox(width: 8),
                ],
                if (!showMic || _images.isNotEmpty)
                  _SendButton(
                    busy: chat.busy,
                    enabled: canSend,
                    isPrivate: chat.isPrivate,
                    onSend: _send,
                    onStop: () => ref.read(chatProvider.notifier).stop(),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _ToolButton extends StatelessWidget {
  const _ToolButton({required this.icon, required this.label, this.onTap});
  final IconData icon;
  final String label;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final p = context.pal;
    return Tooltip(
      message: label,
      child: Pressable(
        onTap: onTap,
        child: Container(
          width: 44,
          height: 44,
          decoration: BoxDecoration(color: p.surfaceAlt, shape: BoxShape.circle),
          child: AppIcon(icon, size: 22, color: onTap == null ? p.faint : p.text),
        ),
      ),
    );
  }
}

/// Pill toggle in the composer toolbar (deep thinking, expert consult).
class _ToggleChip extends StatelessWidget {
  const _ToggleChip({required this.on, required this.icon, required this.label, required this.tooltip, required this.onTap});
  final bool on;
  final IconData icon;
  final String label, tooltip;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final p = context.pal;
    return Tooltip(
      message: tooltip,
      child: Pressable(
        onTap: onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 200),
          height: 40,
          padding: const EdgeInsets.symmetric(horizontal: 14),
          decoration: BoxDecoration(
            color: on ? p.accentSoft : p.surfaceAlt,
            borderRadius: BorderRadius.circular(20),
            border: Border.all(color: on ? p.accent.withValues(alpha: 0.6) : Colors.transparent),
          ),
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            AppIcon(icon, size: 18, color: on ? p.accent : p.muted),
            const SizedBox(width: 5),
            Text(label, style: TextStyle(fontSize: 15, fontWeight: FontWeight.w500, color: on ? p.accent : p.muted)),
          ]),
        ),
      ),
    );
  }
}

class _SendButton extends StatelessWidget {
  const _SendButton({required this.busy, required this.enabled, this.isPrivate = false, required this.onSend, required this.onStop});
  final bool busy, enabled, isPrivate;
  final VoidCallback onSend, onStop;

  @override
  Widget build(BuildContext context) {
    final p = context.pal;
    final grad = isPrivate ? Palette.privateGradient : Palette.brandGradient;
    final glow = isPrivate ? p.privateAccent : Palette.brand;
    final child = busy
        ? Container(
            key: const ValueKey('stop'),
            width: 46,
            height: 46,
            decoration: BoxDecoration(color: p.text, shape: BoxShape.circle),
            child: Center(child: Container(width: 15, height: 15, decoration: BoxDecoration(color: p.surface, borderRadius: BorderRadius.circular(3)))),
          )
        : AnimatedContainer(
            key: const ValueKey('send'),
            duration: const Duration(milliseconds: 200),
            width: 46,
            height: 46,
            decoration: BoxDecoration(
              gradient: enabled ? grad : null,
              color: enabled ? null : p.line,
              shape: BoxShape.circle,
              boxShadow: enabled ? [BoxShadow(color: glow.withValues(alpha: 0.35), blurRadius: 12, offset: const Offset(0, 4))] : null,
            ),
            child: AppIcon(AppIcons.arrowUp, color: enabled ? Colors.white : p.faint, size: 22),
          );
    return Tooltip(
      message: busy ? '停止回答' : '发送',
      child: Pressable(
        onTap: busy ? onStop : (enabled ? onSend : null),
        child: AnimatedSwitcher(
          duration: const Duration(milliseconds: 180),
          transitionBuilder: (c, a) => ScaleTransition(scale: a, child: c),
          child: child,
        ),
      ),
    );
  }
}
