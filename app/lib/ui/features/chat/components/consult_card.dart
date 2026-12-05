import 'package:flutter/material.dart';

import '../../../../core/models/models.dart';
import '../../../theme/icons.dart';
import '../../../theme/theme.dart';
import '../../../widgets/base_widgets.dart';
import '../../../widgets/markdown.dart';

/// One panelist's original opinion from an expert consult.
@immutable
class ConsultOpinion {
  const ConsultOpinion({required this.model, required this.role, required this.ok, required this.opinion, this.rebuttal = '', this.rebuttalFailed = false});

  factory ConsultOpinion.fromJson(Map<String, dynamic> j) => ConsultOpinion(
    model: '${j['model'] ?? ''}'.trim(),
    role: '${j['role'] ?? ''}'.trim(),
    ok: j['status'] == 'done',
    opinion: '${j['opinion'] ?? ''}'.trim(),
    rebuttal: j['rebuttal_status'] == 'done' ? '${j['rebuttal'] ?? ''}'.trim() : '',
    rebuttalFailed: j['rebuttal_status'] == 'error',
  );

  final String model, role, opinion;
  final bool ok;

  /// Reply in the cross-review round; empty when this expert was not asked or failed.
  final String rebuttal;
  final bool rebuttalFailed;

  /// Plain one-line teaser for the collapsed row, with Markdown markers stripped.
  String get preview => opinion.replaceAll(RegExp(r'[#*>`_\-]+'), ' ').replaceAll(RegExp(r'\s+'), ' ').trim();
}

/// Width at which panelists sit side by side; below it each opinion is its own fold.
const double kConsultSideBySideWidth = 720;

/// The raw expert opinions behind a consult reply. Folded by default: the lead's synthesis
/// is the answer, these are here so the family can check who said what.
class ConsultCard extends StatefulWidget {
  const ConsultCard({super.key, required this.component});
  final MessageComponent component;

  @override
  State<ConsultCard> createState() => _ConsultCardState();
}

class _ConsultCardState extends State<ConsultCard> {
  bool _open = false;

  @override
  Widget build(BuildContext context) {
    final p = context.pal;
    final raw = widget.component.data['experts'];
    final experts = [
      if (raw is List)
        for (final e in raw)
          if (e is Map) ConsultOpinion.fromJson(e.cast<String, dynamic>()),
    ];
    if (experts.isEmpty) return const SizedBox.shrink();
    final answered = experts.where((e) => e.ok).length;
    final disagreement = '${widget.component.data['disagreement'] ?? ''}'.trim();
    final names = [experts.where((e) => e.ok).map((e) => e.model).join('、'), if (disagreement.isNotEmpty) '已交叉质询'].join(' · ');

    return Container(
      decoration: BoxDecoration(
        color: p.surface,
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: p.line),
        boxShadow: [BoxShadow(color: p.shadow, blurRadius: 12, offset: const Offset(0, 4))],
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Tooltip(
            message: _open ? '收起专家原文' : '查看每位专家的原始意见',
            child: Pressable(
              scale: 0.99,
              onTap: () => setState(() => _open = !_open),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 14, 14, 14),
                child: Row(
                  children: [
                    Container(
                      width: 34,
                      height: 34,
                      decoration: BoxDecoration(color: p.accentSoft, borderRadius: BorderRadius.circular(11)),
                      child: Center(child: AppIcon(AppIcons.family, size: 19, color: p.accent)),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            '$answered 位专家的原始意见',
                            style: TextStyle(fontSize: 15.5, fontWeight: FontWeight.w700, color: p.text),
                          ),
                          if (names.isNotEmpty)
                            Text(
                              names,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontSize: 12.5, color: p.muted),
                            ),
                        ],
                      ),
                    ),
                    AppIcon(_open ? AppIcons.chevronUp : AppIcons.chevronDown, size: 18, color: p.muted),
                  ],
                ),
              ),
            ),
          ),
          if (_open)
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (disagreement.isNotEmpty) ...[
                    Container(
                      padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
                      decoration: BoxDecoration(color: p.accentSoft, borderRadius: BorderRadius.circular(14)),
                      child: Text.rich(
                        TextSpan(
                          children: [
                            TextSpan(
                              text: '分歧点  ',
                              style: TextStyle(fontWeight: FontWeight.w700, color: p.accent),
                            ),
                            TextSpan(
                              text: disagreement,
                              style: TextStyle(color: p.text),
                            ),
                          ],
                        ),
                        style: const TextStyle(fontSize: 13.5, height: 1.5),
                      ),
                    ),
                    const SizedBox(height: 8),
                  ],
                  LayoutBuilder(
                    builder: (context, c) => c.maxWidth >= kConsultSideBySideWidth && experts.length > 1
                        ? Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              for (var i = 0; i < experts.length; i++) ...[
                                if (i > 0) const SizedBox(width: 10),
                                Expanded(child: _ExpertColumn(expert: experts[i])),
                              ],
                            ],
                          )
                        : Column(
                            children: [
                              for (var i = 0; i < experts.length; i++) ...[if (i > 0) const SizedBox(height: 8), _ExpertFold(expert: experts[i])],
                            ],
                          ),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

class _ExpertHeader extends StatelessWidget {
  const _ExpertHeader({required this.expert, this.trailing});
  final ConsultOpinion expert;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final p = context.pal;
    return Row(
      children: [
        Flexible(
          child: Text(
            expert.model,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700, color: p.text),
          ),
        ),
        if (expert.role.isNotEmpty) ...[
          const SizedBox(width: 6),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
            decoration: BoxDecoration(color: p.accentSoft, borderRadius: BorderRadius.circular(8)),
            child: Text(
              expert.role,
              style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600, color: p.accent),
            ),
          ),
        ],
        if (trailing != null) ...[const Spacer(), trailing!],
      ],
    );
  }
}

Widget _expertBody(BuildContext context, ConsultOpinion e) {
  final p = context.pal;
  if (!e.ok) return Text('这位专家这次没能给出意见', style: TextStyle(fontSize: 13.5, color: p.muted));
  if (e.rebuttal.isEmpty && !e.rebuttalFailed) return Md(e.opinion);
  return Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Md(e.opinion),
      Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Divider(height: 1, color: p.line),
      ),
      Text(
        '第二轮回应',
        style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: p.accent),
      ),
      const SizedBox(height: 4),
      if (e.rebuttal.isNotEmpty) Md(e.rebuttal) else Text('这位专家这次没能回应', style: TextStyle(fontSize: 13.5, color: p.muted)),
    ],
  );
}

/// Wide windows: every panelist in its own column so opinions can be compared at a glance.
class _ExpertColumn extends StatelessWidget {
  const _ExpertColumn({required this.expert});
  final ConsultOpinion expert;

  @override
  Widget build(BuildContext context) {
    final p = context.pal;
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(color: p.surfaceAlt, borderRadius: BorderRadius.circular(14)),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _ExpertHeader(expert: expert),
          const SizedBox(height: 8),
          _expertBody(context, expert),
        ],
      ),
    );
  }
}

/// Narrow windows: one fold per panelist with a one-line teaser, so the card stays short on phones.
class _ExpertFold extends StatefulWidget {
  const _ExpertFold({required this.expert});
  final ConsultOpinion expert;

  @override
  State<_ExpertFold> createState() => _ExpertFoldState();
}

class _ExpertFoldState extends State<_ExpertFold> {
  bool _open = false;

  @override
  Widget build(BuildContext context) {
    final p = context.pal;
    final e = widget.expert;
    return Container(
      decoration: BoxDecoration(color: p.surfaceAlt, borderRadius: BorderRadius.circular(14)),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Pressable(
            scale: 0.99,
            onTap: e.ok ? () => setState(() => _open = !_open) : null,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(12, 10, 10, 10),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _ExpertHeader(
                    expert: e,
                    trailing: e.ok ? AppIcon(_open ? AppIcons.chevronUp : AppIcons.chevronDown, size: 16, color: p.muted) : null,
                  ),
                  if (!_open) ...[
                    const SizedBox(height: 4),
                    Text(
                      e.ok ? e.preview : '这位专家这次没能给出意见',
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 13, height: 1.45, color: p.muted),
                    ),
                  ],
                ],
              ),
            ),
          ),
          if (_open) Padding(padding: const EdgeInsets.fromLTRB(12, 0, 12, 12), child: _expertBody(context, e)),
        ],
      ),
    );
  }
}
