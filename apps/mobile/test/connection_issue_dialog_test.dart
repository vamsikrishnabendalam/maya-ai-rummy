import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:maya_ai_rummy_mobile/features/multiplayer/presentation/widgets/connection_issue_watcher.dart';
import 'package:maya_ai_rummy_mobile/features/multiplayer/providers/multiplayer_providers.dart';

void main() {
  Future<ValueNotifier<bool>> open(WidgetTester tester) async {
    final recovered = ValueNotifier<bool>(false);
    await tester.pumpWidget(ProviderScope(
      overrides: [
        networkStatusProvider.overrideWith(
          (ref) => Stream.value(const NetworkStatus(isOffline: true, pendingActions: 2)),
        ),
      ],
      child: MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: Center(
              child: ElevatedButton(
                onPressed: () => showDialog<void>(
                  context: context,
                  builder: (_) => ConnectionIssueDialog(
                    since: DateTime.now().subtract(const Duration(seconds: 12)),
                    recovered: recovered,
                  ),
                ),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      ),
    ));
    await tester.tap(find.text('open'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    return recovered;
  }

  testWidgets('explains the problem and offers every way out', (tester) async {
    await open(tester);
    expect(find.text('Connection problem'), findsOneWidget);
    expect(find.text('2 moves are waiting to be sent'), findsOneWidget);
    for (final label in ['Try again', 'Report problem', 'Close', 'Go to Home']) {
      expect(find.text(label), findsOneWidget);
    }
    await tester.tap(find.text('Close'));
    await tester.pumpAndSettle();
    expect(find.text('Connection problem'), findsNothing);
  });

  testWidgets('closes itself when the connection comes back', (tester) async {
    final recovered = await open(tester);
    recovered.value = true;
    await tester.pumpAndSettle();
    expect(find.text('Connection problem'), findsNothing);
    expect(find.text('open'), findsOneWidget);
  });

  testWidgets('Go to Home asks first', (tester) async {
    await open(tester);
    await tester.tap(find.text('Go to Home'));
    await tester.pumpAndSettle();
    expect(find.text('Leave the table?'), findsOneWidget);
    await tester.tap(find.text('Stay'));
    await tester.pumpAndSettle();
    expect(find.text('Connection problem'), findsOneWidget);
  });
}
