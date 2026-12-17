import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:maya_ai_rummy_mobile/core/widgets/table_asset_gate.dart';

void main() {
  test('card list covers the whole deck, back and jokers', () {
    expect(kCardImageAssets.length, 55);
    expect(kCardImageAssets.toSet().length, 55);
    expect(kCardImageAssets, contains('assets/cards/hearts_queen.webp'));
    expect(kCardImageAssets, contains('assets/cards/card_back.webp'));
  });

  testWidgets('loading screen renders on a phone-sized table', (tester) async {
    tester.view.physicalSize = const Size(844, 390);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(const MaterialApp(home: TableLoadingScreen(progress: 0.4)));
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('Shuffling the deck…'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('the gate shows the table straight away under test', (tester) async {
    await tester.pumpWidget(const MaterialApp(
      home: TableAssetGate(images: ['assets/cards/card_back.webp'], child: Text('table')),
    ));
    expect(find.text('table'), findsOneWidget);
    expect(find.byType(TableLoadingScreen), findsNothing);
  });
}
