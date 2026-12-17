import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:cloud_functions/cloud_functions.dart';
import '../models/coin_transaction.dart';
import '../../../../core/config/firebase_config.dart';

class WalletService {
  static final WalletService _instance = WalletService._internal();
  factory WalletService() => _instance;
  WalletService._internal();

  FirebaseFirestore? get _firestore =>
      FirebaseConfig.isInitialized ? FirebaseFirestore.instance : null;

  /// Apply an authorized adjustment with a corresponding audit event.
  Future<void> adminAdjustCoins({
    required String adminUid,
    required String targetUid,
    required int amount,
    required String reason,
  }) async {
    if (amount == 0) throw Exception('Adjustment amount cannot be zero');
    if (_firestore == null) return;
    await FirebaseFunctions.instance.httpsCallable('adminAdjustCoins').call({
      'targetUid': targetUid, 'amount': amount, 'reason': reason,
    });
  }

  /// Stream user transaction history from the append-only ledger
  Stream<List<CoinTransaction>> streamUserTransactions(String uid) {
    final fs = _firestore;
    if (fs == null) return Stream.value([]);

    return fs
        .collection('coinTransactions')
        .where('uid', isEqualTo: uid)
        .orderBy('createdAt', descending: true)
        .limit(50)
        .snapshots()
        .map((snap) => snap.docs.map((d) => CoinTransaction.fromJson(d.data())).toList());
  }

  /// Stream all system transactions for Admin Audit
  Stream<List<CoinTransaction>> streamAllTransactions({int limit = 100}) {
    final fs = _firestore;
    if (fs == null) return Stream.value([]);

    return fs
        .collection('coinTransactions')
        .orderBy('createdAt', descending: true)
        .limit(limit)
        .snapshots()
        .map((snap) => snap.docs.map((d) => CoinTransaction.fromJson(d.data())).toList());
  }
}
