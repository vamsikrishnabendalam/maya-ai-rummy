# Releasing the Android app to Google Play

## 1. Create the upload key (once)

Run from `apps/mobile/android`. Choose your own passwords and keep the `.jks`
file and passwords somewhere safe: losing them means you cannot ship updates
without a key reset through Play support.

```powershell
keytool -genkeypair -v -keystore upload-keystore.jks -keyalg RSA -keysize 2048 -validity 10000 -alias upload
```

Then create `apps/mobile/android/key.properties` (git-ignored, never commit it):

```properties
storePassword=<the store password you chose>
keyPassword=<the key password you chose>
keyAlias=upload
storeFile=upload-keystore.jks
```

`storeFile` is relative to `apps/mobile/android`. Without `key.properties`,
release builds fall back to the debug key, which Play Console rejects.

## 2. Register signing fingerprints in Firebase (or Google sign-in breaks)

Play re-signs your app with its own **app signing key**. Add **both** SHA-1
fingerprints to Firebase Console → Project settings → your Android app, then
download the new `google-services.json` into `apps/mobile/android/app/`:

- Upload key: `keytool -list -v -keystore upload-keystore.jks -alias upload`
- App signing key: Play Console → your app → Test and release → App integrity → App signing

## 3. AdMob IDs

1. In AdMob, create the app and three ad units: Banner, Interstitial, Rewarded.
2. Put the **app ID** (`ca-app-pub-…~…`) in `apps/mobile/android/gradle.properties`:
   `admobAppId=ca-app-pub-XXXXXXXXXXXXXXXX~YYYYYYYYYY`
3. Pass the **ad unit IDs** at build time (see below). Without them the app
   shows Google's test ads, which earn nothing.
4. Check that `apps/mobile/web/app-ads.txt` has your AdMob publisher ID, and
   that the developer website in your Play listing serves it at `/app-ads.txt`.
5. In AdMob → Privacy & messaging, publish a GDPR consent message so the
   consent form shows to EEA/UK players.

Never tap your own live ads. Use the test IDs, or add your phone as a test device in AdMob.

## 4. Build

Bump `version:` in `apps/mobile/pubspec.yaml` (`1.0.1+2`: the number after `+`
must increase every upload). Then, from `apps/mobile`:

```powershell
flutter build appbundle --release --dart-define=ADMOB_INTERSTITIAL_ID=ca-app-pub-xxx/zzz --dart-define=ADMOB_REWARDED_ID=ca-app-pub-xxx/www
```

Upload `build/app/outputs/bundle/release/app-release.aab`.

## 5. Web pages and backend

```powershell
cd apps/mobile; flutter build web --release; cd ../..; firebase deploy --only hosting,functions
```

This publishes `privacy.html`, `delete-account.html` and `app-ads.txt`, and
deploys the `deleteAccount` function. Replace `[CONTACT EMAIL]` in both HTML
pages first.

## 6. Play Console checklist

- Privacy policy URL: `https://mayarummy.cwards.com/privacy.html`
- Account deletion URL (Data safety): `https://mayarummy.cwards.com/delete-account.html`
- Data safety: declare name, email, photo, date of birth, country, game
  activity, and the advertising ID / device identifiers collected by AdMob.
- Content rating questionnaire: answer **yes** to simulated gambling.
- Target audience: 18+ only.
- Ads: declare that the app contains ads.
- New personal developer accounts must run a closed test with at least 12
  testers for 14 days before production access.
