import 'package:family_chat/core/models/admin_models.dart';
import 'package:family_chat/ui/features/admin/consult_settings_section.dart';
import 'package:family_chat/ui/theme/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

AdminModel _model(String id, String name) => AdminModel.fromJson({'id': id, 'provider_id': 'p', 'kind': 'chat', 'display_name': name, 'enabled': true});

void main() {
  test('model settings parse consult fields with defaults', () {
    final empty = ModelSettings.fromJson({});
    expect(empty.consultDailyLimit, 20);
    expect(empty.consultExpertModelIds, isEmpty);
    expect(empty.consultLeadModelId, '');
    expect(empty.consultCrossReview, isTrue);
    expect(ModelSettings.fromJson({'consult_cross_review': '0'}).consultCrossReview, isFalse);

    final s = ModelSettings.fromJson({'consult_daily_limit': '0', 'consult_expert_model_ids': 'a, b,', 'consult_lead_model_id': 'c'});
    expect(s.consultDailyLimit, 0);
    expect(s.consultExpertModelIds, ['a', 'b']);
    expect(s.consultLeadModelId, 'c');
  });

  testWidgets('expert picker keeps pick order, caps at three and needs at least two', (tester) async {
    List<String>? result;
    final models = [_model('a', 'Alpha'), _model('b', 'Beta'), _model('c', 'Gamma'), _model('d', 'Delta')];
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.light),
        home: Builder(
          builder: (context) => Scaffold(
            body: Center(
              child: TextButton(
                onPressed: () async {
                  result = await showModalBottomSheet<List<String>>(
                    context: context,
                    isScrollControlled: true,
                    builder: (_) => ConsultExpertPicker(models: models, initial: const []),
                  );
                },
                child: const Text('open'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('Gamma'));
    await tester.pump();
    expect(find.text('至少选 2 个'), findsOneWidget);
    await tester.tap(find.text('Alpha'));
    await tester.tap(find.text('Beta'));
    await tester.tap(find.text('Delta')); // over the cap: ignored
    await tester.pump();
    expect(find.text('3'), findsOneWidget);

    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(result, ['c', 'a', 'b']);
  });
}
