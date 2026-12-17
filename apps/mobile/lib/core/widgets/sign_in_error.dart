import 'package:flutter/material.dart';

/// Shows a player-facing message for a failed Google sign-in.
///
/// Raw exception text (status codes, fingerprints, stack details) is only
/// logged, never shown to players.
void showSignInError(BuildContext context, Object error) {
  debugPrint('[SignIn] Google sign-in failed: $error');
  final text = error.toString();
  final network = text.contains('network') || text.contains('7:');
  ScaffoldMessenger.of(context).showSnackBar(
    SnackBar(
      content: Text(network
          ? 'No internet connection. Check your network and try again.'
          : 'Google sign-in is unavailable right now. You can keep playing as a guest.'),
      backgroundColor: Colors.redAccent,
    ),
  );
}
