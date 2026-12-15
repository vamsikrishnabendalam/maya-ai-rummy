import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../core/theme/app_colors.dart';
import '../auth/models/multiplayer_user.dart';
import '../auth/providers/auth_provider.dart';
import 'premium_controller.dart';

const _gold = Color(0xFFFFC94D);
const _goldDeep = Color(0xFFE89B1C);

/// "Maya Rummy Premium": the ad-free subscription.
class PremiumSheet extends ConsumerWidget {
  const PremiumSheet({super.key});

  static Future<void> show(BuildContext context) async {
    final controller = ProviderScope.containerOf(context).read(premiumControllerProvider.notifier);
    controller.clearMessage();
    await showDialog<void>(
      context: context,
      barrierColor: Colors.black87,
      builder: (_) => const PremiumSheet(),
    );
    controller.clearMessage();
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final user = ref.watch(authProvider);
    final state = ref.watch(premiumControllerProvider);
    final controller = ref.read(premiumControllerProvider.notifier);
    final premium = user?.isPremium ?? false;

    return Dialog(
      backgroundColor: Colors.transparent,
      insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 24),
      child: Container(
        constraints: const BoxConstraints(maxWidth: 460, maxHeight: 640),
        decoration: BoxDecoration(
          gradient: const LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [Color(0xFF1E1436), Color(0xFF0D1B2A)],
          ),
          borderRadius: BorderRadius.circular(22),
          border: Border.all(color: _gold.withValues(alpha: 0.7), width: 1.5),
          boxShadow: [BoxShadow(color: _gold.withValues(alpha: 0.15), blurRadius: 30)],
        ),
        child: Stack(
          children: [
            SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(20, 22, 20, 18),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  const _Header(),
                  const SizedBox(height: 18),
                  if (premium) _ActivePlan(user!.premium) else ...[
                    const _Benefits(),
                    const SizedBox(height: 18),
                    _Plans(state: state, user: user, onBuy: controller.buy, onRetry: controller.retry),
                  ],
                  if (state.message != null) ...[
                    const SizedBox(height: 12),
                    _Note(icon: Icons.info_outline_rounded, text: state.message!),
                  ],
                  const SizedBox(height: 14),
                  _Footer(
                    premium: premium,
                    canRestore: state.phase != PremiumPhase.unavailable && state.phase != PremiumPhase.loading,
                    busy: state.busy,
                    onRestore: controller.restore,
                  ),
                ],
              ),
            ),
            Positioned(
              right: 4,
              top: 4,
              child: IconButton(
                tooltip: 'Close',
                icon: const Icon(Icons.close_rounded, color: AppColors.textMuted),
                onPressed: () => Navigator.of(context).pop(),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _Header extends StatelessWidget {
  const _Header();

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        Container(
          width: 64,
          height: 64,
          decoration: const BoxDecoration(
            shape: BoxShape.circle,
            gradient: LinearGradient(colors: [_gold, _goldDeep]),
            boxShadow: [BoxShadow(color: Color(0x66FFC94D), blurRadius: 18)],
          ),
          child: const Icon(Icons.workspace_premium_rounded, color: Color(0xFF3A2400), size: 36),
        ),
        const SizedBox(height: 12),
        const Text(
          'Maya Rummy Premium',
          textAlign: TextAlign.center,
          style: TextStyle(color: Colors.white, fontSize: 21, fontWeight: FontWeight.w800),
        ),
        const SizedBox(height: 4),
        const Text(
          'Play without ads',
          textAlign: TextAlign.center,
          style: TextStyle(color: _gold, fontSize: 13, fontWeight: FontWeight.w600),
        ),
      ],
    );
  }
}

class _Benefits extends StatelessWidget {
  const _Benefits();

  static const _items = [
    (Icons.block_rounded, 'No ads', 'No banners and no full-screen ads after matches.'),
    (Icons.play_circle_outline_rounded, 'Free coins stay yours', 'Reward videos are still there if you want extra coins.'),
    (Icons.workspace_premium_rounded, 'Premium badge', 'A gold badge on your profile.'),
    (Icons.devices_rounded, 'Everywhere you sign in', 'Works on your phone and on the website.'),
  ];

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        for (final (icon, title, text) in _items)
          Padding(
            padding: const EdgeInsets.only(bottom: 10),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(icon, color: _gold, size: 22),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(title, style: const TextStyle(color: Colors.white, fontSize: 14, fontWeight: FontWeight.w700)),
                      const SizedBox(height: 2),
                      Text(text, style: const TextStyle(color: AppColors.textMuted, fontSize: 12)),
                    ],
                  ),
                ),
              ],
            ),
          ),
      ],
    );
  }
}

class _Plans extends StatelessWidget {
  const _Plans({required this.state, required this.user, required this.onBuy, required this.onRetry});

  final PremiumState state;
  final MultiplayerUser? user;
  final void Function(PremiumOffer) onBuy;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    switch (state.phase) {
      case PremiumPhase.loading:
        return const Center(
          child: Padding(padding: EdgeInsets.all(16), child: CircularProgressIndicator(color: _gold)),
        );
      case PremiumPhase.unavailable:
        if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) {
          return const _Note(
            icon: Icons.android_rounded,
            text: 'Subscribe in the Maya Rummy Android app from Google Play. '
                'Premium then works here too when you sign in with the same account.',
          );
        }
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const _Note(
              icon: Icons.cloud_off_rounded,
              text: "Premium plans couldn't be loaded from Google Play. Check that the Play Store "
                  'is installed and signed in, then try again.',
            ),
            const SizedBox(height: 8),
            TextButton(
              onPressed: onRetry,
              child: const Text('Try again', style: TextStyle(color: _gold)),
            ),
          ],
        );
      default:
        break;
    }
    final signedIn = user != null && !user!.isGuest && user!.isProfileComplete;
    final monthly = state.offers.where((o) => !o.yearly).firstOrNull;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (!signedIn)
          const Padding(
            padding: EdgeInsets.only(bottom: 10),
            child: _Note(
              icon: Icons.login_rounded,
              text: 'Sign in with Google and finish your profile first, so Premium is saved to your account.',
            ),
          ),
        for (final offer in state.offers)
          Padding(
            padding: const EdgeInsets.only(bottom: 10),
            child: _PlanTile(
              offer: offer,
              badge: offer.yearly && monthly != null ? 'Best value' : null,
              enabled: signedIn && !state.busy,
              busy: state.busy,
              onTap: () => onBuy(offer),
            ),
          ),
        if (state.phase == PremiumPhase.verifying)
          const Padding(
            padding: EdgeInsets.only(top: 4),
            child: Text('Confirming with Google Play…',
                textAlign: TextAlign.center, style: TextStyle(color: AppColors.textMuted, fontSize: 12)),
          ),
      ],
    );
  }
}

class _PlanTile extends StatelessWidget {
  const _PlanTile({required this.offer, required this.enabled, required this.busy, required this.onTap, this.badge});

  final PremiumOffer offer;
  final bool enabled;
  final bool busy;
  final VoidCallback onTap;
  final String? badge;

  @override
  Widget build(BuildContext context) {
    final highlight = badge != null;
    return Material(
      color: Colors.transparent,
      child: InkWell(
        borderRadius: BorderRadius.circular(14),
        onTap: enabled ? onTap : null,
        child: Ink(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(14),
            color: highlight ? _gold.withValues(alpha: 0.12) : Colors.white.withValues(alpha: 0.05),
            border: Border.all(color: highlight ? _gold : Colors.white24, width: highlight ? 1.6 : 1),
          ),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Wrap(
                      spacing: 8,
                      runSpacing: 4,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        Text(offer.yearly ? 'Yearly' : 'Monthly',
                            style: const TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.w800)),
                        if (badge != null) ...[
                          Container(
                            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                            decoration: BoxDecoration(color: _gold, borderRadius: BorderRadius.circular(20)),
                            child: Text(badge!,
                                style: const TextStyle(color: Color(0xFF3A2400), fontSize: 10, fontWeight: FontWeight.w900)),
                          ),
                        ],
                      ],
                    ),
                    const SizedBox(height: 2),
                    Text('${offer.price} / ${offer.yearly ? 'year' : 'month'}',
                        style: const TextStyle(color: AppColors.textMuted, fontSize: 13)),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              FilledButton(
                onPressed: enabled ? onTap : null,
                style: FilledButton.styleFrom(
                  backgroundColor: _gold,
                  foregroundColor: const Color(0xFF3A2400),
                  disabledBackgroundColor: Colors.white12,
                  textStyle: const TextStyle(fontWeight: FontWeight.w800),
                ),
                child: Text(busy ? 'Please wait' : 'Subscribe'),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _ActivePlan extends StatelessWidget {
  const _ActivePlan(this.premium);

  final PremiumStatus premium;

  @override
  Widget build(BuildContext context) {
    final ends = premium.expiresAt?.toLocal();
    final date = ends == null ? null : MaterialLocalizations.of(context).formatMediumDate(ends);
    final fromPlay = premium.source == 'PLAY';
    final plan = premium.basePlanId == null ? 'Premium' : (premium.basePlanId!.contains('year') ? 'Yearly plan' : 'Monthly plan');
    final line = date == null
        ? 'Active'
        : fromPlay && premium.autoRenew
            ? 'Renews on $date'
            : 'Active until $date';
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: _gold.withValues(alpha: 0.1),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: _gold.withValues(alpha: 0.6)),
      ),
      child: Column(
        children: [
          const Icon(Icons.check_circle_rounded, color: _gold, size: 30),
          const SizedBox(height: 8),
          const Text("You're Premium. No ads!",
              style: TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.w800)),
          const SizedBox(height: 4),
          Text(fromPlay ? '$plan · $line' : line, style: const TextStyle(color: AppColors.textMuted, fontSize: 13)),
          if (fromPlay && !premium.autoRenew && date != null)
            const Padding(
              padding: EdgeInsets.only(top: 6),
              child: Text('Cancelled: ads come back after this date.',
                  style: TextStyle(color: AppColors.textMuted, fontSize: 12)),
            ),
          if (fromPlay) ...[
            const SizedBox(height: 12),
            OutlinedButton.icon(
              onPressed: () => launchUrl(managePremiumUri, mode: LaunchMode.externalApplication),
              icon: const Icon(Icons.open_in_new_rounded, size: 16),
              label: const Text('Manage or cancel in Google Play'),
              style: OutlinedButton.styleFrom(foregroundColor: _gold, side: const BorderSide(color: _gold)),
            ),
          ],
        ],
      ),
    );
  }
}

class _Footer extends StatelessWidget {
  const _Footer({required this.premium, required this.canRestore, required this.busy, required this.onRestore});

  final bool premium;
  final bool canRestore;
  final bool busy;
  final VoidCallback onRestore;

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        if (!premium && canRestore)
          TextButton(
            onPressed: busy ? null : onRestore,
            child: const Text('Restore purchase', style: TextStyle(color: _gold)),
          ),
        if (!premium)
          const Text(
            'Payment is charged to your Google Play account. The subscription renews automatically '
            'at the price shown until you cancel in Google Play (Account → Payments & subscriptions). '
            'Cancel anytime; Premium lasts until the end of the period you paid for.',
            textAlign: TextAlign.center,
            style: TextStyle(color: AppColors.textMuted, fontSize: 11),
          ),
      ],
    );
  }
}

class _Note extends StatelessWidget {
  const _Note({required this.icon, required this.text});

  final IconData icon;
  final String text;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: 0.05),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: Colors.white12),
      ),
      child: Row(
        children: [
          Icon(icon, color: _gold, size: 22),
          const SizedBox(width: 10),
          Expanded(child: Text(text, style: const TextStyle(color: Colors.white70, fontSize: 12.5))),
        ],
      ),
    );
  }
}

/// Small gold "PREMIUM" pill for profiles.
class PremiumBadge extends StatelessWidget {
  const PremiumBadge({super.key, this.compact = false});

  final bool compact;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: EdgeInsets.symmetric(horizontal: compact ? 6 : 10, vertical: compact ? 2 : 4),
      decoration: BoxDecoration(
        gradient: const LinearGradient(colors: [_gold, _goldDeep]),
        borderRadius: BorderRadius.circular(20),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.workspace_premium_rounded, size: compact ? 12 : 14, color: const Color(0xFF3A2400)),
          const SizedBox(width: 3),
          Text('PREMIUM',
              style: TextStyle(
                  color: const Color(0xFF3A2400), fontSize: compact ? 9 : 10.5, fontWeight: FontWeight.w900, letterSpacing: 0.8)),
        ],
      ),
    );
  }
}
