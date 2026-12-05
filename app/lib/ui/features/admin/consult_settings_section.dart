import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/api.dart';
import '../../../core/models/admin_models.dart';
import '../../../state/catalog.dart';
import '../../../state/session.dart';
import '../../adaptive/adaptive_modal.dart';
import '../../theme/icons.dart';
import '../../theme/theme.dart';
import '../../widgets/base_widgets.dart';
import '../../widgets/sheets.dart';
import 'admin_common.dart';
import 'models_page.dart';

/// Panel size limits, mirrored from the server so the picker can guide before saving.
const int kConsultMinExperts = 2, kConsultMaxExperts = 3;

/// 设置 → 模型与供应商 → 专家会诊: who chairs, who sits on the panel, and how often members may ask.
class ConsultSettingsSection extends ConsumerWidget {
  const ConsultSettingsSection({super.key, required this.catalog});
  final Catalog catalog;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final p = context.pal;
    final s = catalog.settings;
    final chatModels = catalog.usableModels.where((m) => m.isChat).toList();
    final experts = s.consultExpertModelIds;
    final unusable = experts.where((id) => !chatModels.any((m) => m.id == id)).length;
    String name(String id) => catalog.model(id)?.displayName ?? '已删除';

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SectionHeader('专家会诊', subtitle: '家人点「会诊」时，请几个模型分工出意见，再由主治汇总'),
        GroupCard(
          children: [
            InfoRow(
              icon: AppIcons.family,
              title: '会诊专家',
              subtitle: unusable > 0 ? '有 $unusable 个已停用或删除，会自动补位' : (experts.isEmpty ? '每家厂商挑最强的一个，最多 3 个' : '按厂商自动分工：评估 / 风险 / 方案'),
              value: experts.isEmpty ? '自动挑选' : experts.map(name).join('、'),
              valueColor: unusable > 0 ? p.bad : null,
              onTap: () => _pickExperts(context, ref, chatModels, experts),
            ),
            SwitchRow(
              icon: AppIcons.chatBubble,
              title: '分歧时交叉质询',
              desc: '主治发现专家有实质分歧时，把分歧发回相关专家各回应一次再汇总；有分歧的会诊会多花约半分钟和一半费用',
              value: s.consultCrossReview,
              onChanged: (v) => _save(context, ref, {'consult_cross_review': v ? '1' : '0'}),
            ),
            InfoRow(
              icon: AppIcons.star,
              title: '主治模型',
              subtitle: '负责追问、整理情况和汇总结论，需要能调用工具',
              value: s.consultLeadModelId.isEmpty ? '自动（最强的 Claude）' : name(s.consultLeadModelId),
              onTap: () => _pickLead(context, ref, s.consultLeadModelId),
            ),
            InfoRow(
              icon: AppIcons.repeat,
              title: '每人每天',
              subtitle: '最多会诊几次，管理员不受限',
              value: s.consultDailyLimit > 0 ? '${s.consultDailyLimit} 次' : '不限',
              onTap: () => _pickDailyLimit(context, ref, s.consultDailyLimit),
            ),
          ],
        ),
      ],
    );
  }

  Future<void> _save(BuildContext context, WidgetRef ref, Map<String, String> patch) async {
    try {
      final s = await ref.read(apiProvider).adminPutModelSettings(patch);
      ref.read(catalogProvider.notifier).setSettings(s);
      if (context.mounted) showToast(context, '已保存');
    } on ApiError catch (e) {
      if (context.mounted) showToast(context, e.message);
    }
  }

  Future<void> _pickLead(BuildContext context, WidgetRef ref, String current) async {
    final picked = await showAdminModelChooser(context, catalog, title: '会诊主治模型', current: current, noneLabel: '自动（最强的 Claude，没有则用当前对话的模型）');
    if (picked == null || picked == current || !context.mounted) return;
    await _save(context, ref, {'consult_lead_model_id': picked});
  }

  Future<void> _pickExperts(BuildContext context, WidgetRef ref, List<AdminModel> models, List<String> current) async {
    if (models.length < kConsultMinExperts) {
      showToast(context, '至少要有 $kConsultMinExperts 个可用的聊天模型才能会诊');
      return;
    }
    final picked = await showAdaptiveModal<List<String>>(
      context: context,
      builder: (_) => ConsultExpertPicker(
        models: models,
        initial: [
          for (final id in current)
            if (models.any((m) => m.id == id)) id,
        ],
      ),
    );
    if (picked == null || !context.mounted || picked.join(',') == current.join(',')) return;
    await _save(context, ref, {'consult_expert_model_ids': picked.join(',')});
  }

  Future<void> _pickDailyLimit(BuildContext context, WidgetRef ref, int current) async {
    Future<void> save(int n) => _save(context, ref, {'consult_daily_limit': '$n'});
    SheetAction option(int n) => SheetAction(n == current ? AppIcons.checkCircle : AppIcons.circle, n == 0 ? '不限' : '$n 次', () => save(n));
    const presets = [5, 10, 20, 50];
    await showActionSheet(
      context,
      title: '每人每天最多会诊几次（一次会诊约等于 4～5 次普通回答的费用）',
      actions: [
        option(0),
        for (final n in presets) option(n),
        if (current > 0 && !presets.contains(current)) option(current),
        SheetAction(AppIcons.edit, '自定义…', () async {
          final v = await showTextEditor(context, title: '每人每天最多会诊几次', initial: current > 0 ? '$current' : '', maxLines: 1, hint: '填数字，0 表示不限');
          if (v == null) return;
          final n = int.tryParse(v.trim());
          if (n == null || n < 0) {
            if (context.mounted) showToast(context, '请填一个数字');
            return;
          }
          if (context.mounted) await save(n);
        }),
      ],
    );
  }
}

/// Ordered multi-select for the consult panel. Pops the chosen ids in pick order; an empty list
/// means "pick automatically".
class ConsultExpertPicker extends StatefulWidget {
  const ConsultExpertPicker({super.key, required this.models, required this.initial});
  final List<AdminModel> models;
  final List<String> initial;

  @override
  State<ConsultExpertPicker> createState() => _ConsultExpertPickerState();
}

class _ConsultExpertPickerState extends State<ConsultExpertPicker> {
  late final List<String> _picked = [...widget.initial];

  void _toggle(String id) {
    setState(() {
      if (_picked.remove(id)) return;
      if (_picked.length >= kConsultMaxExperts) {
        showToast(context, '最多选 $kConsultMaxExperts 个');
        return;
      }
      _picked.add(id);
    });
  }

  @override
  Widget build(BuildContext context) {
    final p = context.pal;
    final valid = _picked.isEmpty || _picked.length >= kConsultMinExperts;
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text('选择会诊专家', style: Theme.of(context).textTheme.titleMedium),
            const SizedBox(height: 4),
            Text('选 $kConsultMinExperts～$kConsultMaxExperts 个，尽量来自不同厂商，意见才更多元；角色按厂商自动分工。都不选则每次自动挑选。', style: TextStyle(fontSize: 13, color: p.muted)),
            const SizedBox(height: 12),
            Flexible(child: ListView(shrinkWrap: true, children: [for (final m in widget.models) _row(context, m)])),
            const SizedBox(height: 8),
            Row(
              children: [
                TextButton(onPressed: () => Navigator.pop(context, const <String>[]), child: const Text('恢复自动挑选')),
                const Spacer(),
                FilledButton(onPressed: valid ? () => Navigator.pop(context, _picked) : null, child: Text(valid ? '保存' : '至少选 $kConsultMinExperts 个')),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _row(BuildContext context, AdminModel m) {
    final p = context.pal;
    final order = _picked.indexOf(m.id);
    final on = order >= 0;
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Pressable(
        scale: 0.985,
        onTap: () => _toggle(m.id),
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 160),
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
          decoration: BoxDecoration(
            color: on ? Color.lerp(p.surface, p.accentSoft, 0.45) : p.surfaceAlt,
            borderRadius: BorderRadius.circular(16),
            border: Border.all(color: on ? p.accent.withValues(alpha: 0.6) : Colors.transparent, width: 1.3),
          ),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      m.displayName,
                      style: TextStyle(fontSize: 16, fontWeight: on ? FontWeight.w600 : FontWeight.w500, color: p.text),
                    ),
                    if (m.description.isNotEmpty)
                      Text(
                        m.description,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 13, color: p.muted),
                      ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              Container(
                width: 26,
                height: 26,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: on ? p.accent : Colors.transparent,
                  border: Border.all(color: on ? p.accent : p.line, width: 1.5),
                ),
                child: on
                    ? Text(
                        '${order + 1}',
                        style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: Colors.white),
                      )
                    : null,
              ),
            ],
          ),
        ),
      ),
    );
  }
}
