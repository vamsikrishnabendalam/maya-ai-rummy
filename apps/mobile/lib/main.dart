import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_web_plugins/url_strategy.dart';
import 'core/theme/app_theme.dart';
import 'core/router/app_router.dart';
import 'core/ads/ads_gate.dart';
import 'features/auth/services/auth_service.dart';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await SystemChrome.setPreferredOrientations([
    DeviceOrientation.landscapeLeft,
    DeviceOrientation.landscapeRight,
  ]);
  await SystemChrome.setEnabledSystemUIMode(
    SystemUiMode.immersiveSticky,
  );
  if (kIsWeb) {
    usePathUrlStrategy();
  }
  await AuthService().init();

  runApp(
    const ProviderScope(
      child: MayaRummyApp(),
    ),
  );
  // Ads (consent + AdMob, or the web ad script) are started by AdsGate once
  // it knows the player isn't Premium.
}

class MayaRummyApp extends StatelessWidget {
  const MayaRummyApp({Key? key}) : super(key: key);

  @override
  Widget build(BuildContext context) {
    return MaterialApp.router(
      title: 'Maya AI Rummy',
      debugShowCheckedModeBanner: false,
      theme: AppTheme.darkTheme,
      routerConfig: appRouter,
      builder: (context, child) => AdsGate(child: child ?? const SizedBox.shrink()),
    );
  }
}
