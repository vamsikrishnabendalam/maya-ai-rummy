import 'package:flutter/material.dart';
import 'package:google_mobile_ads/google_mobile_ads.dart';

import '../ads/ads_service.dart';

/// A standard 320x50 AdMob banner for menu screens (home, lobby).
///
/// Never place this on the game table: banners near cards draw accidental
/// taps, which AdMob treats as invalid traffic. Once ads may be requested it
/// reserves its slot (with clearance from neighbouring buttons) before the ad
/// arrives, so the layout never jumps under the user's finger. Takes no space
/// on web, before consent is resolved, or when ads can't be shown.
class GoogleAdBanner extends StatefulWidget {
  const GoogleAdBanner({super.key});

  @override
  State<GoogleAdBanner> createState() => _GoogleAdBannerState();
}

class _GoogleAdBannerState extends State<GoogleAdBanner> {
  BannerAd? _ad;
  bool _loaded = false;

  @override
  void initState() {
    super.initState();
    AdsService.instance.ready.addListener(_onReadyChanged);
    AdsService.instance.premium.addListener(_onReadyChanged);
    _load();
  }

  bool _failed = false;

  void _onReadyChanged() {
    final ad = _ad;
    if (AdsService.instance.premium.value && ad != null) {
      // Went premium while the banner was up: take it off screen first,
      // then dispose it once the AdWidget is gone.
      _ad = null;
      _loaded = false;
      WidgetsBinding.instance.addPostFrameCallback((_) => ad.dispose());
    }
    if (mounted) setState(() {}); // reserve or release the slot
    _load();
  }

  void _load() {
    if (!AdsService.instance.adsAllowed || _ad != null || _failed) return;
    _ad = BannerAd(
      adUnitId: AdsService.bannerUnitId,
      size: AdSize.banner,
      request: const AdRequest(),
      listener: BannerAdListener(
        onAdLoaded: (_) {
          if (mounted) setState(() => _loaded = true);
        },
        onAdFailedToLoad: (ad, error) {
          debugPrint('[Ads] Banner failed to load: ${error.message}');
          ad.dispose();
          _ad = null;
          if (mounted) setState(() => _failed = true);
        },
      ),
    )..load();
  }

  @override
  void dispose() {
    AdsService.instance.ready.removeListener(_onReadyChanged);
    AdsService.instance.premium.removeListener(_onReadyChanged);
    _ad?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final ad = _ad;
    if (!AdsService.supported || !AdsService.instance.adsAllowed || _failed) {
      return const SizedBox.shrink();
    }
    // 8 px above and 12 px below keep the banner clear of tappable controls.
    return SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.only(top: 8, bottom: 12),
        child: SizedBox(
          width: AdSize.banner.width.toDouble(),
          height: AdSize.banner.height.toDouble(),
          child: (_loaded && ad != null) ? AdWidget(ad: ad) : null,
        ),
      ),
    );
  }
}
