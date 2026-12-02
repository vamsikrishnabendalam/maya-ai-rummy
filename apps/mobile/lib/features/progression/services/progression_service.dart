import 'package:cloud_firestore/cloud_firestore.dart';
import '../models/progression_models.dart';
import '../../../../core/config/firebase_config.dart';

class ProgressionService {
  static final ProgressionService _instance = ProgressionService._internal();
  factory ProgressionService() => _instance;
  ProgressionService._internal();

  FirebaseFirestore? get _firestore =>
      FirebaseConfig.isInitialized ? FirebaseFirestore.instance : null;

  Stream<List<UserAchievement>> streamUserAchievements(String uid) {
    final fs = _firestore;
    if (fs == null) return Stream.value([]);

    return fs
        .collection('users')
        .doc(uid)
        .collection('achievements')
        .snapshots()
        .map((snap) => snap.docs.map((d) => UserAchievement.fromJson(d.data())).toList());
  }

  /// Stream player statistics
  Stream<PlayerStats?> streamPlayerStats(String uid) {
    final fs = _firestore;
    if (fs == null) return Stream.value(null);

    return fs.collection('playerStats').doc(uid).snapshots().map((snap) {
      if (!snap.exists || snap.data() == null) return null;
      return PlayerStats.fromJson(snap.data()!);
    });
  }
}
