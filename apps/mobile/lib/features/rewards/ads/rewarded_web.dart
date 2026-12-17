import 'dart:js_interop';
import 'dart:js_interop_unsafe';

@JS('mayaShowRewardedAd')
external JSPromise<JSString> _mayaShowRewardedAd();

/// Runs `window.mayaShowRewardedAd()` from web/index.html, which wraps the
/// H5 Games Ads adBreak API. Resolves 'viewed', 'dismissed' or 'unavailable'.
Future<String> showWebRewardedAd() async {
  try {
    if (!globalContext.has('mayaShowRewardedAd')) return 'unavailable';
    return (await _mayaShowRewardedAd().toDart).toDart;
  } catch (_) {
    return 'unavailable';
  }
}

@JS('mayaLoadAds')
external void _mayaLoadAds();

/// Loads Google's ad script (web/index.html); only for non-Premium players.
void loadWebAds() {
  try {
    if (globalContext.has('mayaLoadAds')) _mayaLoadAds();
  } catch (_) {}
}
