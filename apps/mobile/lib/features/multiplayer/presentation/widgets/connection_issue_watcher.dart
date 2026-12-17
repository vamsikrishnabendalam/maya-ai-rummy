import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../../core/config/firebase_config.dart';
import '../../../auth/providers/auth_provider.dart';
import '../../providers/multiplayer_providers.dart';

/// Watches the connection to the game server while a table is open. When it
/// has been lost for [graceperiod], a popup explains what is wrong and offers
/// Try again, Report problem, Close and Go to Home. The popup closes itself
/// when the connection comes back.
class ConnectionIssueWatcher extends ConsumerStatefulWidget {
  const ConnectionIssueWatcher({
    super.key,
    required this.gameId,
    required this.child,
    this.onRetry,
    this.enabled = true,
    this.graceperiod = const Duration(seconds: 8),
    this.snoozeAfterClose = const Duration(seconds: 60),
  });

  final String gameId;
  final Widget child;

  /// Re-subscribes to the game, in addition to restarting the network.
  final VoidCallback? onRetry;

  /// Off once the match is over: no more server traffic is expected then.
  final bool enabled;
  final Duration graceperiod;
  final Duration snoozeAfterClose;

  @override
  ConsumerState<ConnectionIssueWatcher> createState() => _ConnectionIssueWatcherState();
}

class _ConnectionIssueWatcherState extends ConsumerState<ConnectionIssueWatcher> {
  StreamSubscription<bool>? _syncSub;
  bool _serverInSync = true;
  DateTime? _troubleSince;
  Timer? _graceTimer;
  bool _dialogOpen = false;
  DateTime? _snoozedUntil;
  final ValueNotifier<bool> _recovered = ValueNotifier<bool>(false);

  @override
  void initState() {
    super.initState();
    _watchSync();
  }

  @override
  void didUpdateWidget(ConnectionIssueWatcher oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.gameId != widget.gameId) _watchSync();
    if (oldWidget.enabled != widget.enabled) _evaluate();
  }

  void _watchSync() {
    _syncSub?.cancel();
    if (!FirebaseConfig.isInitialized || widget.gameId.isEmpty) return;
    // A snapshot served from the local cache means the server is unreachable.
    _syncSub = FirebaseFirestore.instance
        .collection('games')
        .doc(widget.gameId)
        .snapshots(includeMetadataChanges: true)
        .map((snapshot) => !snapshot.metadata.isFromCache)
        .listen((inSync) {
      _serverInSync = inSync;
      _evaluate();
    }, onError: (_) {});
  }

  @override
  void dispose() {
    _syncSub?.cancel();
    _graceTimer?.cancel();
    _recovered.dispose();
    super.dispose();
  }

  // Only a real loss of connection counts. A slow ping (cold starts, 3G)
  // stays on the small network indicator instead.
  bool get _inTrouble {
    if (!widget.enabled) return false;
    final net = ref.read(networkStatusProvider).value;
    return !_serverInSync || (net?.isOffline ?? false);
  }

  void _evaluate() {
    if (!mounted) return;
    if (!_inTrouble) {
      _troubleSince = null;
      _graceTimer?.cancel();
      _graceTimer = null;
      _snoozedUntil = null;
      if (_dialogOpen) {
        // The dialog removes only its own route, whatever is on top of it.
        _recovered.value = true;
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(
          const SnackBar(content: Text('Back online.'), duration: Duration(seconds: 2)),
        );
      }
      return;
    }
    _troubleSince ??= DateTime.now();
    _graceTimer ??= Timer(widget.graceperiod, _maybeShow);
  }

  void _maybeShow() {
    _graceTimer = null;
    if (!mounted || _dialogOpen || !_inTrouble) return;
    final snooze = _snoozedUntil;
    if (snooze != null && DateTime.now().isBefore(snooze)) {
      _graceTimer = Timer(snooze.difference(DateTime.now()), _maybeShow);
      return;
    }
    _show();
  }

  Future<void> _show() async {
    _dialogOpen = true;
    _recovered.value = false;
    final action = await showDialog<_IssueAction>(
      context: context,
      barrierDismissible: false,
      useRootNavigator: true,
      builder: (_) => ConnectionIssueDialog(since: _troubleSince ?? DateTime.now(), recovered: _recovered),
    );
    _dialogOpen = false;
    if (!mounted) return;
    switch (action) {
      case _IssueAction.retry:
        await _retry();
      case _IssueAction.report:
        await showProblemReportSheet(context, ref, gameId: widget.gameId, kind: 'connection',
            details: _diagnostics());
        _snooze();
      case _IssueAction.home:
        context.go('/');
      case _IssueAction.close:
      case null:
        _snooze();
    }
  }

  void _snooze() {
    _snoozedUntil = DateTime.now().add(widget.snoozeAfterClose);
    _evaluate();
  }

  Future<void> _retry() async {
    widget.onRetry?.call();
    if (FirebaseConfig.isInitialized) {
      try {
        // Restarting the connection makes Firestore try the server right away.
        await FirebaseFirestore.instance.disableNetwork();
        await FirebaseFirestore.instance.enableNetwork();
      } catch (_) {}
    }
    // Give the reconnect a moment before judging again.
    _graceTimer?.cancel();
    _graceTimer = Timer(const Duration(seconds: 6), _maybeShow);
  }

  String _diagnostics() {
    final net = ref.read(networkStatusProvider).value;
    final since = _troubleSince;
    return [
      'gameId=${widget.gameId}',
      'serverInSync=$_serverInSync',
      if (net != null) 'offline=${net.isOffline} pingMs=${net.pingMs} pendingMoves=${net.pendingActions}',
      if (since != null) 'troubleFor=${DateTime.now().difference(since).inSeconds}s',
      'platform=${kIsWeb ? 'web' : defaultTargetPlatform.name}',
    ].join('\n');
  }

  @override
  Widget build(BuildContext context) {
    ref.listen<AsyncValue<NetworkStatus>>(networkStatusProvider, (_, __) => _evaluate());
    return widget.child;
  }
}

enum _IssueAction { retry, report, close, home }

/// The popup itself. Public so it can be shown on its own in tests.
class ConnectionIssueDialog extends ConsumerStatefulWidget {
  const ConnectionIssueDialog({super.key, required this.since, this.recovered});

  final DateTime since;

  /// Turns true when the connection is back; the dialog then closes itself.
  final ValueListenable<bool>? recovered;

  @override
  ConsumerState<ConnectionIssueDialog> createState() => _ConnectionIssueDialogState();
}

class _ConnectionIssueDialogState extends ConsumerState<ConnectionIssueDialog> {
  Timer? _tick;

  @override
  void initState() {
    super.initState();
    widget.recovered?.addListener(_onRecovered);
    _tick = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    widget.recovered?.removeListener(_onRecovered);
    _tick?.cancel();
    super.dispose();
  }

  void _onRecovered() {
    if (widget.recovered?.value != true || !mounted) return;
    final route = ModalRoute.of(context);
    if (route != null && route.isActive) Navigator.of(context).removeRoute(route);
  }

  @override
  Widget build(BuildContext context) {
    final since = widget.since;
    final net = ref.watch(networkStatusProvider).value;
    final pending = net?.pendingActions ?? 0;
    final seconds = DateTime.now().difference(since).inSeconds;
    return AlertDialog(
      backgroundColor: const Color(0xFF101F36),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(18),
        side: const BorderSide(color: Color(0x66EF4444)),
      ),
      titlePadding: const EdgeInsets.fromLTRB(22, 20, 22, 4),
      title: const Row(children: [
        Icon(Icons.wifi_off_rounded, color: Color(0xFFF87171)),
        SizedBox(width: 10),
        Expanded(
          child: Text('Connection problem',
              style: TextStyle(color: Colors.white, fontWeight: FontWeight.w800, fontSize: 18)),
        ),
      ]),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 420),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              "We can't reach the game server. Check your Wi-Fi or mobile data. "
              "We'll keep trying in the background.",
              style: TextStyle(color: Colors.white70, height: 1.35),
            ),
            const SizedBox(height: 12),
            _fact(Icons.timer_outlined, 'Lost for ${seconds < 60 ? '$seconds s' : '${seconds ~/ 60} min'}'),
            if (pending > 0)
              _fact(Icons.sync_problem_rounded,
                  '$pending ${pending == 1 ? 'move is' : 'moves are'} waiting to be sent'),
            _fact(Icons.hourglass_bottom_rounded, 'Your turn timer keeps running on the server'),
          ],
        ),
      ),
      actionsPadding: const EdgeInsets.fromLTRB(16, 0, 16, 14),
      actions: [
        Wrap(
          alignment: WrapAlignment.end,
          spacing: 8,
          runSpacing: 6,
          children: [
            TextButton.icon(
              onPressed: () => _leave(context),
              icon: const Icon(Icons.home_rounded, size: 18),
              label: const Text('Go to Home'),
              style: TextButton.styleFrom(foregroundColor: Colors.white70),
            ),
            TextButton.icon(
              onPressed: () => Navigator.of(context).pop(_IssueAction.report),
              icon: const Icon(Icons.flag_outlined, size: 18),
              label: const Text('Report problem'),
              style: TextButton.styleFrom(foregroundColor: Colors.white70),
            ),
            TextButton(
              onPressed: () => Navigator.of(context).pop(_IssueAction.close),
              style: TextButton.styleFrom(foregroundColor: Colors.white),
              child: const Text('Close'),
            ),
            ElevatedButton.icon(
              onPressed: () => Navigator.of(context).pop(_IssueAction.retry),
              icon: const Icon(Icons.refresh_rounded, size: 18),
              label: const Text('Try again'),
              style: ElevatedButton.styleFrom(
                backgroundColor: const Color(0xFFF2CA50),
                foregroundColor: Colors.black,
              ),
            ),
          ],
        ),
      ],
    );
  }

  static Widget _fact(IconData icon, String text) => Padding(
        padding: const EdgeInsets.only(top: 6),
        child: Row(children: [
          Icon(icon, size: 16, color: const Color(0xFFFDE68A)),
          const SizedBox(width: 8),
          Expanded(child: Text(text, style: const TextStyle(color: Colors.white, fontSize: 13))),
        ]),
      );

  Future<void> _leave(BuildContext context) async {
    final sure = await showDialog<bool>(
      context: context,
      builder: (inner) => AlertDialog(
        backgroundColor: const Color(0xFF101F36),
        title: const Text('Leave the table?', style: TextStyle(color: Colors.white)),
        content: const Text(
          'You keep your seat, but the game goes on without you: turns you miss run out on the timer. '
          'You can return from Multiplayer while the match is still running.',
          style: TextStyle(color: Colors.white70),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.of(inner).pop(false), child: const Text('Stay')),
          ElevatedButton(onPressed: () => Navigator.of(inner).pop(true), child: const Text('Go to Home')),
        ],
      ),
    );
    if (sure == true && context.mounted) Navigator.of(context).pop(_IssueAction.home);
  }
}

/// Lets the player describe a problem. Saved to Firestore, which keeps it and
/// sends it once the device is back online.
Future<void> showProblemReportSheet(
  BuildContext context,
  WidgetRef ref, {
  required String kind,
  String? gameId,
  String details = '',
}) async {
  final text = TextEditingController();
  final sent = await showModalBottomSheet<bool>(
    context: context,
    isScrollControlled: true,
    backgroundColor: const Color(0xFF101F36),
    shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(18))),
    builder: (sheet) => Padding(
      padding: EdgeInsets.fromLTRB(20, 18, 20, 18 + MediaQuery.of(sheet).viewInsets.bottom),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text('Report a problem',
              style: TextStyle(color: Colors.white, fontSize: 17, fontWeight: FontWeight.w800)),
          const SizedBox(height: 6),
          const Text('Tell us what happened. Connection details are attached automatically.',
              style: TextStyle(color: Colors.white60, fontSize: 12.5)),
          const SizedBox(height: 12),
          TextField(
            controller: text,
            maxLines: 4,
            maxLength: 1000,
            style: const TextStyle(color: Colors.white),
            decoration: InputDecoration(
              hintText: 'e.g. The game froze after I discarded',
              hintStyle: const TextStyle(color: Colors.white38),
              filled: true,
              fillColor: Colors.white.withValues(alpha: 0.06),
              counterStyle: const TextStyle(color: Colors.white38),
              border: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: BorderSide.none),
            ),
          ),
          const SizedBox(height: 10),
          Row(mainAxisAlignment: MainAxisAlignment.end, children: [
            TextButton(onPressed: () => Navigator.of(sheet).pop(false), child: const Text('Cancel')),
            const SizedBox(width: 8),
            ElevatedButton.icon(
              onPressed: () => Navigator.of(sheet).pop(true),
              icon: const Icon(Icons.send_rounded, size: 16),
              label: const Text('Send report'),
              style: ElevatedButton.styleFrom(backgroundColor: const Color(0xFFF2CA50), foregroundColor: Colors.black),
            ),
          ]),
        ],
      ),
    ),
  );
  final message = text.text.trim();
  text.dispose();
  if (sent != true || !context.mounted) return;
  final uid = ref.read(authProvider)?.uid;
  var note = 'Thanks! Your report will be sent as soon as you are back online.';
  if (uid == null || !FirebaseConfig.isInitialized) {
    note = 'Sign in to send reports.';
  } else {
    // Not awaited: offline, the write waits in Firestore's queue.
    unawaited(FirebaseFirestore.instance.collection('problemReports').add({
      'uid': uid,
      'kind': kind,
      'message': message.length > 1000 ? message.substring(0, 1000) : message,
      'details': details.length > 4000 ? details.substring(0, 4000) : details,
      'gameId': gameId ?? '',
      'platform': kIsWeb ? 'web' : defaultTargetPlatform.name,
      'createdAt': FieldValue.serverTimestamp(),
    }).then((_) {}, onError: (Object _) {}));
  }
  if (context.mounted) {
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(note)));
  }
}
