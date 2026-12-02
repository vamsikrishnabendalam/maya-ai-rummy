import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:maya_ai_rummy_mobile/features/multiplayer/services/multiplayer_action_queue.dart';

void main() {
  test('a stalled request releases the FIFO for the next action', () async {
    final queue = MultiplayerActionQueue(actionTimeout: const Duration(milliseconds: 10));
    final pending = Completer<int>();
    final stalled = queue.enqueue(actionType: 'DRAW', task: () => pending.future);
    final failed = expectLater(stalled, throwsA(isA<TimeoutException>()));
    final next = queue.enqueue(actionType: 'DRAW', task: () async => 2);

    await failed;
    expect(await next, 2);
    expect(queue.pendingCount, 0);
    pending.complete(1);
  });
}
