import 'dart:async';
import 'package:flutter/foundation.dart';

/// Serialized FIFO Action Queue for multiplayer rummy transactions.
/// Prevents concurrent transaction contention storms, race conditions, and deadlocks.
/// Automatically detects and drops stale turn actions if the turn has already advanced.
class MultiplayerActionQueue {
  MultiplayerActionQueue({this.actionTimeout = const Duration(seconds: 20)});

  final Duration actionTimeout;
  final List<_QueuedAction> _queue = [];
  bool _isProcessing = false;

  int get pendingCount => _queue.length;

  /// Pending (not yet started) actions keyed by [dedupeKey], so repeated
  /// timer-driven requests (e.g. turn-timeout ticks) collapse into one.
  final Map<String, Future<dynamic>> _pendingByKey = {};
  bool get isProcessing => _isProcessing;

  /// Enqueue an asynchronous action to run sequentially.
  /// If [expectedTurnNumber] is provided and [currentTurnNumberGetter] reports
  /// that the server has already moved to a higher turn, the action is aborted
  /// without hitting Firestore.
  ///
  /// If [dedupeKey] is given and an action with the same key is still waiting in
  /// the queue, no new action is queued; the caller gets the pending one's future.
  Future<T> enqueue<T>({
    required String actionType,
    int? expectedTurnNumber,
    int Function()? currentTurnNumberGetter,
    String? dedupeKey,
    required Future<T> Function() task,
  }) {
    if (dedupeKey != null) {
      final pending = _pendingByKey[dedupeKey];
      if (pending is Future<T>) return pending;
    }
    final completer = Completer<T>();
    final queued = _QueuedAction<T>(
      actionType: actionType,
      expectedTurnNumber: expectedTurnNumber,
      currentTurnNumberGetter: currentTurnNumberGetter,
      task: task,
      completer: completer,
      dedupeKey: dedupeKey,
    );

    if (dedupeKey != null) _pendingByKey[dedupeKey] = completer.future;
    _queue.add(queued);
    _processNext();
    return completer.future;
  }

  void _processNext() async {
    if (_isProcessing || _queue.isEmpty) return;
    _isProcessing = true;

    try {
      while (_queue.isNotEmpty) {
        final action = _queue.removeAt(0);
        final key = action.dedupeKey;
        if (key != null) _pendingByKey.remove(key);

        try {
          final currentTurn = action.currentTurnNumberGetter?.call();
          final expectedTurn = action.expectedTurnNumber;
          if (expectedTurn != null && currentTurn != null && currentTurn > expectedTurn) {
            throw StateError('Stale action: Turn has already progressed from $expectedTurn to $currentTurn');
          }

          // execute() never throws (it routes errors into the caller's completer).
          final running = action.execute();
          try {
            await running.timeout(actionTimeout);
          } on TimeoutException catch (e, st) {
            // Surface the timeout to the caller, then give the underlying
            // request one more timeout period to settle so the next action
            // doesn't run concurrently with it. The wait is bounded: a request
            // that never settles must not freeze every later action.
            debugPrint('[MultiplayerActionQueue] ${action.actionType} timed out; waiting for it to settle');
            action.completeError(e, st);
            await running.timeout(actionTimeout, onTimeout: () {
              debugPrint('[MultiplayerActionQueue] ${action.actionType} never settled; releasing the queue');
            });
          }
        } catch (e, st) {
          debugPrint('[MultiplayerActionQueue] Error executing ${action.actionType}: $e');
          action.completeError(e, st);
        }
      }
    } finally {
      _isProcessing = false;
    }
  }

  void clear() {
    for (final action in _queue) {
      action.completeError(StateError('Action queue cleared'));
    }
    _queue.clear();
    _pendingByKey.clear();
    // Note: If an action is currently executing in _processNext(), we let it finish
    // its current task naturally. _processNext will reset _isProcessing = false
    // once the while loop finishes, preventing race conditions or concurrent loops.
  }
}

abstract class _QueuedAction<T> {
  String get actionType;
  int? get expectedTurnNumber;
  int Function()? get currentTurnNumberGetter;
  String? get dedupeKey;
  Future<void> execute();
  void completeError(Object error, [StackTrace? stackTrace]);

  factory _QueuedAction({
    required String actionType,
    int? expectedTurnNumber,
    int Function()? currentTurnNumberGetter,
    required Future<T> Function() task,
    required Completer<T> completer,
    String? dedupeKey,
  }) = _TypedQueuedAction<T>;
}

class _TypedQueuedAction<T> implements _QueuedAction<T> {
  @override
  final String actionType;
  @override
  final int? expectedTurnNumber;
  @override
  final int Function()? currentTurnNumberGetter;
  @override
  final String? dedupeKey;
  final Future<T> Function() task;
  final Completer<T> completer;

  _TypedQueuedAction({
    required this.actionType,
    this.expectedTurnNumber,
    this.currentTurnNumberGetter,
    required this.task,
    required this.completer,
    this.dedupeKey,
  });

  @override
  Future<void> execute() async {
    try {
      final res = await task();
      if (!completer.isCompleted) completer.complete(res);
    } catch (e, st) {
      if (!completer.isCompleted) completer.completeError(e, st);
    }
  }

  @override
  void completeError(Object error, [StackTrace? stackTrace]) {
    if (!completer.isCompleted) completer.completeError(error, stackTrace);
  }
}

