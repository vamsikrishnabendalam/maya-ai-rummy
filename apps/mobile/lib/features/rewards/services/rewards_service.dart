import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter/foundation.dart';
import 'package:cloud_functions/cloud_functions.dart';
import '../../../../core/config/firebase_config.dart';

class DailyRewardTier {
  final int day;
  final int coins;
  final int xp;
  final bool isBonus;

  const DailyRewardTier({
    required this.day,
    required this.coins,
    required this.xp,
    this.isBonus = false,
  });
}

class RewardsService {
  static final RewardsService _instance = RewardsService._internal();
  factory RewardsService() => _instance;
  RewardsService._internal();

  FirebaseFirestore? get _firestore =>
      FirebaseConfig.isInitialized ? FirebaseFirestore.instance : null;

  static const List<DailyRewardTier> schedule = [
    DailyRewardTier(day: 1, coins: 100, xp: 20),
    DailyRewardTier(day: 2, coins: 150, xp: 25),
    DailyRewardTier(day: 3, coins: 200, xp: 30),
    DailyRewardTier(day: 4, coins: 250, xp: 35),
    DailyRewardTier(day: 5, coins: 300, xp: 40),
    DailyRewardTier(day: 6, coins: 400, xp: 50),
    DailyRewardTier(day: 7, coins: 750, xp: 100, isBonus: true),
  ];

  static String getTodayUtcString() {
    return DateTime.now().toUtc().toIso8601String().substring(0, 10);
  }

  static String getYesterdayUtcString() {
    return DateTime.now().toUtc().subtract(const Duration(days: 1)).toIso8601String().substring(0, 10);
  }

  /// Checks if the user is eligible for today's daily reward
  Future<bool> isEligibleForDailyReward(String uid) async {
    final fs = _firestore;
    if (fs == null) return false;

    try {
      final doc = await fs.collection('users').doc(uid).get();
      if (!doc.exists) return false;
      final data = doc.data()!;
      if (data['isGuest'] == true || ['BLOCKED', 'SUSPENDED'].contains(data['accountStatus'])) return false;

      final lastDate = data['lastRewardDate'] as String?;
      final today = getTodayUtcString();
      final claimed = DateTime.tryParse(lastDate ?? '')?.toUtc().toIso8601String().substring(0, 10);
      return claimed == null || claimed.compareTo(today) < 0;
    } catch (e) {
      debugPrint('[RewardsService] isEligible error: $e');
      return false;
    }
  }

  /// Authoritative claim of today's daily reward
  Future<Map<String, dynamic>> claimDailyReward(String uid) async {
    if (_firestore == null) throw StateError('Database not available');
    final result = await FirebaseFunctions.instance.httpsCallable('claimDailyReward').call<Map<String, dynamic>>();
    return result.data;
  }
}
