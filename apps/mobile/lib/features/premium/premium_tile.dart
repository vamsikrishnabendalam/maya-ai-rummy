import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/ads/ads_gate.dart';
import 'premium_sheet.dart';

/// "Go ad-free" entry (or "Premium active") for settings and profile.
class PremiumTile extends ConsumerWidget {
  const PremiumTile({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final premium = ref.watch(isPremiumProvider);
    return Material(
      color: Colors.transparent,
      child: InkWell(
        borderRadius: BorderRadius.circular(14),
        onTap: () => PremiumSheet.show(context),
        child: Ink(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(14),
            gradient: const LinearGradient(colors: [Color(0xFF3B2A0A), Color(0xFF1E1436)]),
            border: Border.all(color: const Color(0xFFFFC94D), width: 1.2),
          ),
          child: Row(
            children: [
              const Icon(Icons.workspace_premium_rounded, color: Color(0xFFFFC94D), size: 26),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(premium ? 'Premium is active' : 'Go ad-free with Premium',
                        style: const TextStyle(color: Colors.white, fontSize: 14, fontWeight: FontWeight.w800)),
                    const SizedBox(height: 2),
                    Text(premium ? 'Thanks for supporting Maya Rummy' : 'No ads between matches',
                        style: const TextStyle(color: Colors.white70, fontSize: 11.5)),
                  ],
                ),
              ),
              const Icon(Icons.chevron_right_rounded, color: Color(0xFFFFC94D)),
            ],
          ),
        ),
      ),
    );
  }
}
