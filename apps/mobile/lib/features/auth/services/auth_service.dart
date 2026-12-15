import 'package:google_sign_in/google_sign_in.dart';
import 'package:flutter/services.dart';
import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import '../models/multiplayer_user.dart';
import '../models/avatar_catalog.dart';
import 'package:cloud_functions/cloud_functions.dart';
import '../../../../core/config/firebase_config.dart';

class AuthService {
  static final AuthService _instance = AuthService._internal();
  factory AuthService() => _instance;
  AuthService._internal();

  MultiplayerUser? _currentUser;
  MultiplayerUser? get currentUser => _currentUser;

  StreamSubscription<User?>? _authSub;
  StreamSubscription<DocumentSnapshot<Map<String, dynamic>>>? _userDocSub;
  int _profileGeneration = 0;

  final List<void Function(MultiplayerUser?)> _listeners = [];

  void addListener(void Function(MultiplayerUser?) listener) {
    _listeners.add(listener);
    listener(_currentUser);
  }

  void removeListener(void Function(MultiplayerUser?) listener) {
    _listeners.remove(listener);
  }

  void _notify(MultiplayerUser? user) {
    _currentUser = user;
    for (final l in List.of(_listeners)) {
      l(user);
    }
  }

  /// Initialize and listen to Firebase Auth state.
  Future<void> init() async {
    if (_authSub != null || !await FirebaseConfig.initialize() || _authSub != null) return;
    _authSub = FirebaseAuth.instance.authStateChanges().listen((user) async {
      if (user == null) {
        if (FirebaseAuth.instance.currentUser == null) {
          await _stopWatchingProfile();
          if (FirebaseAuth.instance.currentUser == null) _notify(null);
        }
      } else {
        await _handleAuthStateUser(user);
      }
    }, onError: (Object error) {
      debugPrint('[AuthService] Auth state listener error: $error');
    });
  }

  Future<void> _stopWatchingProfile() async {
    _profileGeneration++;
    final sub = _userDocSub;
    _userDocSub = null;
    await sub?.cancel();
  }

  bool _isSettingGuestName = false;

  Future<MultiplayerUser?> _handleAuthStateUser(User user) async {
    if (_isSettingGuestName || FirebaseAuth.instance.currentUser?.uid != user.uid) return null;
    final cancellation = _stopWatchingProfile();
    final generation = _profileGeneration;
    await cancellation;
    bool isCurrent() => generation == _profileGeneration &&
        FirebaseAuth.instance.currentUser?.uid == user.uid;
    if (!isCurrent()) return null;

    if (user.isAnonymous) {
      final existingName = _currentUser?.uid == user.uid ? _currentUser?.displayName : null;
      final guest = MultiplayerUser(
        uid: user.uid, displayName: user.displayName ?? existingName ?? 'Guest Player',
        photoURL: user.photoURL ?? '', isGuest: true,
      );
      _notify(guest);
      return guest;
    }

    final docRef = FirebaseFirestore.instance.collection('users').doc(user.uid);
    final pending = MultiplayerUser(
      uid: user.uid, displayName: user.displayName ?? 'Player', name: user.displayName ?? '',
      photoURL: user.photoURL ?? '', email: user.email,
    );

    MultiplayerUser fromSnapshot(DocumentSnapshot<Map<String, dynamic>> snapshot) {
      final data = snapshot.data();
      return data == null ? pending : MultiplayerUser.fromJson({...data, 'uid': user.uid});
    }

    _userDocSub = docRef.snapshots().listen((snapshot) {
      if (isCurrent()) _notify(fromSnapshot(snapshot));
    }, onError: (Object error) {
      debugPrint('[AuthService] Profile subscription error: $error');
    });

    try {
      final doc = await docRef.get();
      if (!isCurrent()) return _currentUser?.uid == user.uid &&
          FirebaseAuth.instance.currentUser?.uid == user.uid ? _currentUser : null;
      final profile = fromSnapshot(doc);
      if (_currentUser?.uid != user.uid) _notify(profile);
      if (doc.exists) {
        unawaited(docRef.update({'lastLoginAt': FieldValue.serverTimestamp()}).catchError((Object _) {}));
      }
      return profile;
    } catch (_) {
      if (!isCurrent()) return null;
      if (_currentUser?.uid == user.uid) return _currentUser;
      _notify(pending);
      return pending;
    }
  }

  /// Google Sign-In (Firebase Auth)
  Future<MultiplayerUser?> signInWithGoogle() async {
    try {
      if (kIsWeb) {
        final GoogleAuthProvider googleProvider = GoogleAuthProvider();
        googleProvider.addScope('email');
        googleProvider.setCustomParameters({'prompt': 'select_account'});
        final userCredential = await FirebaseAuth.instance.signInWithPopup(googleProvider);
        if (userCredential.user != null) {
          return await _handleAuthStateUser(userCredential.user!);
        }
      } else {
        final GoogleSignIn googleSignIn = GoogleSignIn(
          serverClientId: '1017354829104-1bl9bms1l4kclj4v6ltb2d46def4s2h0.apps.googleusercontent.com',
          scopes: ['email', 'profile'],
        );
        GoogleSignInAccount? googleUser;
        try {
          googleUser = await googleSignIn.signIn();
        } catch (signInErr) {
          debugPrint('[AuthService] GoogleSignIn signIn with serverClientId failed: $signInErr');
          // Fallback attempt: sign in without serverClientId
          try {
            final fallbackSignIn = GoogleSignIn(scopes: ['email', 'profile']);
            googleUser = await fallbackSignIn.signIn();
          } catch (fallbackErr) {
            debugPrint('[AuthService] GoogleSignIn fallback signIn error: $fallbackErr');
          }

          if (googleUser == null) {
            if (signInErr is PlatformException &&
                (signInErr.code == 'sign_in_failed' ||
                    signInErr.message?.contains('10') == true ||
                    signInErr.toString().contains('10'))) {
              throw Exception(
                'Google Play Services Error 10 (DEVELOPER_ERROR): SHA-1 (45:5D:AE:7A:CB:65:C4:C7:F9:86:2A:23:20:A7:57:1C:19:4A:7B:C6) or SHA-256 (8A:5F:21:EC:DB:42:41:61:2A:D3:F7:F9:24:6B:A2:3D:D8:95:6A:CE:06:BB:59:67:09:C9:68:90:89:CE:9D:CE) is not registered in Firebase Console for package "com.maya.rummy.maya_ai_rummy_mobile".',
              );
            }
            rethrow;
          }
        }
        if (googleUser == null) {
          debugPrint('[AuthService] Google Sign-In canceled by user');
          return null;
        }

        User? firebaseUser;
        try {
          final GoogleSignInAuthentication googleAuth = await googleUser.authentication;
          if (googleAuth.idToken != null) {
            final OAuthCredential credential = GoogleAuthProvider.credential(
              accessToken: googleAuth.accessToken,
              idToken: googleAuth.idToken,
            );
            final userCredential = await FirebaseAuth.instance.signInWithCredential(credential);
            firebaseUser = userCredential.user;
          }
        } catch (authErr) {
          debugPrint('[AuthService] Direct signInWithCredential notice: $authErr');
        }

        if (firebaseUser != null) return await _handleAuthStateUser(firebaseUser);

        // A device OAuth session alone is not a verified Firebase identity.
        return await signInAsGuest(name: googleUser.displayName);
      }
    } catch (e, st) {
      debugPrint('[AuthService] Google Sign-In exception: $e\n$st');
      rethrow;
    }
    return null;
  }

  /// Guest Sign-In: 0 coins, no rewards, no coin tables
  Future<MultiplayerUser> signInAsGuest({String? name, bool forceNewSession = false}) async {
    final chosenName = (name != null && name.trim().isNotEmpty) ? name.trim() : 'Guest Player';
    _isSettingGuestName = true;
    try {
      if (FirebaseConfig.isInitialized) {
        try {
          await _stopWatchingProfile();
          User? user = FirebaseAuth.instance.currentUser;
          if (user != null && forceNewSession) {
            await FirebaseAuth.instance.signOut();
            user = null;
          }

          if (user == null || !user.isAnonymous) {
            final cred = await FirebaseAuth.instance.signInAnonymously();
            user = cred.user;
          }

          if (user != null) {
            try {
              await user.updateDisplayName(chosenName);
              await user.reload();
            } catch (_) {}
            final guestUser = MultiplayerUser(
              uid: user.uid,
              displayName: chosenName,
              photoURL: '',
              coins: 0,
              isGuest: true,
              isProfileComplete: false,
            );
            _notify(guestUser);
            return guestUser;
          }
        } catch (e) {
          debugPrint('[AuthService] signInAsGuest notice: $e');
        }
      }

      final mockUid = _currentUser?.isGuest == true && _currentUser!.uid.isNotEmpty
          ? _currentUser!.uid
          : 'guest_${DateTime.now().millisecondsSinceEpoch}_${(DateTime.now().microsecondsSinceEpoch % 1000)}';
      final guestUser = MultiplayerUser(
        uid: mockUid,
        displayName: chosenName,
        photoURL: '',
        coins: 0,
        isGuest: true,
        isProfileComplete: false,
      );
      _notify(guestUser);
      return guestUser;
    } finally {
      _isSettingGuestName = false;
    }
  }

  /// Update guest player nickname
  Future<void> updateGuestName(String newName) async {
    final trimmed = newName.trim();
    if (trimmed.isEmpty) return;
    if (_currentUser != null && _currentUser!.isGuest) {
      if (FirebaseConfig.isInitialized && FirebaseAuth.instance.currentUser != null) {
        try {
          await FirebaseAuth.instance.currentUser!.updateDisplayName(trimmed);
        } catch (_) {}
      }
      final updated = _currentUser!.copyWith(displayName: trimmed);
      _notify(updated);
    }
  }

  /// Update player avatar or custom uploaded profile photo
  Future<void> updateAvatar(String newPhotoUrl) async {
    final uid = _currentUser?.uid;
    if (uid == null) return;

    final updated = _currentUser!.copyWith(photoURL: newPhotoUrl);
    _currentUser = updated;
    _notify(updated);

    try {
      final user = FirebaseAuth.instance.currentUser;
      if (user != null && !user.isAnonymous) {
        await user.updatePhotoURL(newPhotoUrl);
      }
    } catch (_) {}

    if (FirebaseConfig.isInitialized) {
      try {
        await FirebaseFirestore.instance.collection('users').doc(uid).update({
          'photoURL': newPhotoUrl,
          'updatedAt': FieldValue.serverTimestamp(),
        });
      } catch (_) {}
    }
  }

  /// Complete player profile for newly signed-in Google user.
  /// Atomically creates account, grants 5,000 initial coins, and writes ledger entry.
  Future<MultiplayerUser> createAccountWithProfile({
    required String name,
    required String dateOfBirth,
    required String country,
    String? photoURL,
  }) async {
    final currentUser = FirebaseAuth.instance.currentUser;
    if (currentUser == null || currentUser.isAnonymous) {
      throw Exception('Must be authenticated with Google to create an account.');
    }

    final fs = FirebaseFirestore.instance;
    await FirebaseFunctions.instance.httpsCallable('createUserAccount').call({
      'name': name, 'dateOfBirth': dateOfBirth, 'country': country,
      'photoURL': photoURL ?? currentUser.photoURL ?? AvatarCatalog.getRandom().id,
    });
    final doc = await fs.collection('users').doc(currentUser.uid).get();
    final data = doc.data();
    if (data == null || FirebaseAuth.instance.currentUser?.uid != currentUser.uid) {
      throw StateError('Your session changed while completing the profile.');
    }
    final profile = MultiplayerUser.fromJson({...data, 'uid': currentUser.uid});
    _notify(profile);
    return profile;
  }

  /// Direct profile sign-in fallback (when Google Play Services OAuth is unconfigured)
  Future<MultiplayerUser> signInWithProfileDetails({
    required String name,
    required String email,
    String? photoURL,
  }) async {
    final guest = await signInAsGuest(name: name);
    if (photoURL != null && photoURL.isNotEmpty) {
      await updateAvatar(photoURL);
    }
    return _currentUser ?? guest;
  }

  /// Permanently deletes the signed-in account on the server (profile, stats,
  /// wallet ledger and Firebase Auth user), then signs out locally.
  Future<void> deleteAccount() async {
    await FirebaseFunctions.instance
        .httpsCallable('deleteAccount', options: HttpsCallableOptions(timeout: const Duration(seconds: 60)))
        .call();
    if (!kIsWeb) {
      try {
        await GoogleSignIn().disconnect();
      } catch (e) {
        debugPrint('[AuthService] Google disconnect after deletion: $e');
      }
    }
    await signOut();
  }

  Future<void> signOut() async {
    await _stopWatchingProfile();
    try {
      if (FirebaseConfig.isInitialized) {
        await FirebaseAuth.instance.signOut();
      }
    } catch (e) {
      debugPrint('[AuthService] Sign out error: $e');
    }
    _notify(null);
  }
}
