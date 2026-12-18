# ewowo voor Android TV: handleiding

ewowo is een aangepaste versie van [Nuvio TV](https://github.com/NuvioMedia/NuvioTV) (GPL-3.0),
voor eigen gebruik met vrienden en familie.

## Wat er anders is dan Nuvio

| Onderdeel | Aanpassing |
|---|---|
| Naam | "ewowo" in alle 37 talen, app-ID `com.ewowo.tv` (staat los naast Nuvio) |
| Icoon en TV-banner | EWOWO-logo in 6 kleuren, kiesbaar bij Instellingen > Uiterlijk |
| Opstartanimatie | Jouw EWOWO-animatie, omgezet naar Lottie (`app/src/main/res/raw/splash*.json`) |
| Thema's | Alle thema's, de volledige kleurkiezer, profielachtergronden en avatars voor iedereen. Geen Nuvio/Patreon-controle |
| Supportscherm | Nuvio's supporter-/Patreon-scherm staat uit |
| Updates | Nuvio-updater uit. Kan jouw eigen GitHub-releases gebruiken (stap 6) |
| Samen kijken | Serverkant zelf geschreven: `supabase/ewowo_watch_party.sql`. Uitnodigingen als `ewowo://party/CODE` |

De afbeeldingen en animatie maak je opnieuw met de scripts in de map `branding` naast deze repo
(`make_assets.py` en `make_splash.py`).

---

## 1. Supabase (gratis server, je pc hoeft niet aan te staan)

1. Maak een account op [supabase.com](https://supabase.com) en een **nieuw project**
   (regio bijv. *West EU*, gratis plan).
2. Ga naar **SQL Editor > New query**, plak de hele inhoud van
   `supabase/ewowo_supabase_setup.sql` en klik **Run**.
   Krijg je een fout? Kopieer de foutmelding en vraag om hulp: het schema komt uit
   Nuvio's self-host-pakket en is nog niet getest op Supabase Cloud.
3. **Authentication > Sign In / Providers > Email**: laat "Email" aan. Zet
   "Confirm email" eventueel uit, zodat familie meteen kan inloggen.
4. **Project Settings > API**: noteer de **Project URL** en de **anon public key**.

> Gratis projecten pauzeren na 7 dagen zonder gebruik. Herstarten kan met één klik in het dashboard.

## 2. TMDB-sleutel (filmgegevens)

Maak een gratis account op [themoviedb.org](https://www.themoviedb.org) >
Settings > API en vraag een sleutel aan voor persoonlijk gebruik.

## 3. Android Studio

1. Installeer [Android Studio](https://developer.android.com/studio). Daar zitten de juiste Java-versie en Android SDK al in.
2. **File > Open** en kies deze map (`NuvioTV`). Laat Gradle synchroniseren. De eerste keer duurt dat lang.

## 4. Instellingen invullen

1. Kopieer `local.ewowo.example.properties` naar `local.properties` en vul de Supabase-URL, de
   anon-sleutel en de TMDB-sleutel in.
2. Eigen handtekening (aanbevolen, zodat updates over elkaar heen kunnen):
   **Build > Generate Signed App Bundle / APK > APK > Create new...**. Sla de sleutel op als
   `ewowo.jks` in deze map en gebruik alias `ewowo`. Vul dezelfde wachtwoorden in `local.properties` in.
   **Bewaar dit bestand en de wachtwoorden goed.** Zonder dezelfde sleutel kan je familie later niet updaten.

## 5. Bouwen en op de TV zetten

- Kies links onderaan **Build Variants > app > fullRelease** (of `fullDebug` om te testen).
- **Build > Build App Bundle(s) / APK(s) > Build APK(s)**.
  De APK staat daarna in `app/build/outputs/apk/full/release/`.
- Op de TV: zet **Ontwikkelaarsopties > USB-foutopsporing / Onbekende apps** aan, en installeer via
  - de app **Downloader** (APK-link van GitHub openen), of
  - vanaf de pc: `adb connect <ip-van-tv>` en daarna `adb install app-full-release.apk`.

## 6. Delen met familie via GitHub

1. Maak een (openbare) GitHub-repo, bijvoorbeeld `ewowo-tv`, en zet deze code erin.
   **De GPL-3.0-licentie vraagt dat wie de app krijgt ook de broncode kan krijgen.** Een openbare repo regelt dat.
2. Maak een **Release** aan met de APK als bijlage (tag bijvoorbeeld `v1.0.0`).
3. Automatische updates in de app: zet in `local.properties`
   `UPDATES_GITHUB_OWNER=jouw-github-naam` en `UPDATES_GITHUB_REPO=ewowo-tv`. Zet daarna in
   `app/src/full/java/com/nuvio/tv/core/build/AppFeaturePolicy.kt` `inAppUpdatesEnabled` weer op `true`
   en in `app/build.gradle.kts` `FEATURE_IN_APP_UPDATES_ENABLED` op `"true"`.
   Verhoog voor elke nieuwe versie `versionCode` in `app/build.gradle.kts`.

## Samen kijken gebruiken

- Iedereen logt in met een account op **jouw** server (Instellingen > Account).
- Open een film of aflevering > **Party** > er verschijnt een code van 6 tekens.
  De anderen kiezen "Party joinen" en typen die code. Maximaal 8 personen
  (aan te passen in `max_members` in `supabase/ewowo_watch_party.sql`).
- Iedereen speelt de film zelf af. Alleen de afspeelpositie wordt gedeeld, dus iedereen moet de bron kunnen openen.

## Bekende beperkingen

- Niet getest: er is nog niet gebouwd en het Supabase-schema is nog niet op Supabase Cloud uitgevoerd.
- Avatars uit Nuvio's catalogus staan niet automatisch in je Supabase-opslag. Eigen kleuren en initialen werken wel.
- Inloggen via QR-code ("TV login") vraagt een extra webpagina en Supabase-functies. Inloggen met e-mail en wachtwoord werkt.
- Dolby Vision profiel 7-omzetting staat uit (`DOVI_NATIVE_ENABLED=false`); aanzetten vraagt de Android NDK.
