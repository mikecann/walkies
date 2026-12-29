# Walkies

An iPhone app that turns your walks into exploring. Open it and your suburb disappears under clouds on a satellite map. Go for a walk and the clouds clear off the hex tiles you walk through. The goal is to get your suburb to 100%.

Based on an idea from James.

## How it works

- **Places add themselves.** When the app opens or comes back with a good location fix (within 50 m, at walking pace, and not one the motion chip thinks is in a car) and you're well outside your places, the suburb you're in is added, the same way Add a place does it: its boundary, its streets from the shared cache and your past walks replayed. Well outside means more than 50 m (or the fix's accuracy, if that's more) from the edge of any of your places, so opening the app at home near the border never adds the suburb over the road. It only looks while the app's on screen, and going to the background clears it, so a fix from later (in a car on the way somewhere, say) can't count. Your first place is selected and the map flies to it, with the place chip saying "Finding your suburb…" meanwhile; after that it's a note on the map ("Added Dunsborough to your places"), which goes after a few seconds of the map being in view (not behind the walk summary or a sheet), and the map stays where it was. Walks do the same: when one ends, or next time the app opens or syncs, any suburb a walk went properly into is added. That's at least 50 m of it in a row more than 30 m inside the suburb, and only spots more than 30 m out of your places are looked up, so walking along a street that's the border, with the GPS wobbling either side, adds nothing. Adding a place replays your walks, including the one you're on and any that end while it's being built, so those tiles still count. On those walks, and on any the auto-add hadn't finished with yet (the one that's just ended, say), the tiles are new on that walk, so they count for its quests too, once. Older walks just uncover the tiles, so a place added by hand doesn't change quests from weeks ago. Moving the map never adds anything. Until your first tile clears, the map says "Go for a walk to clear the clouds". It waits for a sync that pulls every place in the account (one that didn't download, or won't read on this version, keeps it waiting for the next), so a new phone doesn't add a second copy of one you've got. A place you delete never adds itself again on that phone, even if it was still being built when you deleted it (you can still add it by hand). One saved before places kept their OpenStreetMap id is remembered by its name and a spot inside it; the list of deleted ones is kept on each phone, not in the account. Only walks recorded after updating are looked at, so old walks don't suddenly add places, and each walk from the last 30 days is looked at once by its id, so an older walk that downloads after a newer one still gets a look. The decisions are in `Walkies/Model/AutoPlaces.swift` (`AutoPlaces.kt` on Android) and what's been looked up is kept in `auto-places.json`.
- **Which boundary is the suburb**: Overpass says which administrative boundaries the spot is in (`is_in`), and it's the smallest one at admin_level 6 to 10 that's between 0.1 and 750 km² (with a bounding box at most 5,000 km²). In Australia it's only the locality the neighbours use (9 in WA, 10 elsewhere), so a walk out along a jetty never adds a whole city council. In England it's the parish (10), or where there isn't one the district or London borough (8), or for a city with neither, like Bristol, the city (6); counties are too big to count. Regions, states, countries and the neighbourhoods some countries map at 11 never do. One Nominatim lookup brings the outline. If Overpass is down, Nominatim's reverse lookup answers instead, as for the neighbours, and what it finds has to pass the same rule (its admin_level, its country and its size), so in Australia it's never the council. It asks at suburb zoom (12) first, which is the locality in Australia. In England that's the county or a town's name pin, so it asks again at 14, where the parish answers, and if that isn't a parish either, at 10, which gives the district or London borough (in Camden, 12 to 14 only ever give name pins). That's at most two more requests, then one lookup brings the outlines of what it found and the smallest that fits wins (`AutoPlaces.fallbackCandidates`). If the fallback finds nothing, that only rules the spot out for a day, since Overpass never answered. To go easy on OpenStreetMap, every request to it (the neighbours, places adding themselves, adding one by hand) waits its turn in one queue for Nominatim and one for Overpass (`OSMLane`), one request at a time, with Nominatim's at least 1.1 s apart. The neighbours' outlines are checked first, there are at most ten lookups in a go, and a spot with no suburb at all (the sea, a national park) is remembered by its 0.002° square (about 200 m) for a month. A failed lookup waits five minutes before the next, and a suburb whose streets won't download waits 5 minutes, then 10, 20 and so on up to a day, so a broken one doesn't run the heavy streets query over and over. Both waits are saved, so iOS relaunching the app in the background doesn't skip them. A place with an OSM relation gets its id from it (a name-based UUID), so the same suburb added on two phones is one place in the account. If two copies with different ids ever turn up (one from an older version, say), both stay: nothing's deleted from the account that you didn't delete. The cases both phones test against are in `shared/fixtures/places/suburb-rule.json`, and what Nominatim's fallback really answered at Porlock, Camden, Geographe, Fremantle and out in the bay is in `reverse-fallback.json`.
- **Adding a place by hand** suggests suburbs and towns as you type, from Apple's `MKLocalSearchCompleter` (Nominatim's rules don't allow search-as-you-type). Picking one looks up its boundary on OpenStreetMap (Nominatim) and adds it straight away if there's one clear match; pressing Search asks Nominatim directly. Signed-in adds download the suburb’s streets and paths from a shared Convex cache, warmed in the background for neighbouring suburbs. A first fetch still asks Overpass and can take a minute or more; if the cache fails, the phone asks Overpass directly. Adding one you've already got just goes to it.
- **Tiles** use one world grid for every place and user. They are 50 m from centre to corner around Busselton (about 87 m across), with ground size varying by latitude. [Grid formulas and reset/deployment notes](design/grid.md). Only tiles with a street or path through them count towards the total, so canals, the estuary and the middle of the bay don't stop you finishing. If you walk through a tile that wasn't counted (a beach, or a park with no mapped paths) it gets added and counts.
- **The whole world starts under cloud.** Outside your places it's a blanket of the same puffs (`Walkies/Views/WorldClouds.swift`, a map overlay MapKit draws a tile at a time), spaced further apart as you zoom out so a tile never has more than a few hundred to draw. Your places are cut out of it, since they have their own clouds, streets and progress on top, and every world tile any walk has been through is cleared, even ones that never become a place (a beach, a national park). On Android it's a Mapbox raster source drawn the same way (`CloudBlanketSource.kt`). There's nothing to tap to add a suburb: walk into one and it adds itself.
- **The map** is Apple's satellite view with labels. The whole suburb starts under cloud, and the streets underneath are drawn across the clouds as dotted lines so you can plan where to go. Bits with no street or path (bush, wetland, canals) don't count towards 100%, so each one clears when you walk the street nearest to it. The look came from a round of concept art in `design/concepts/`, and `design/compare/` shows why the no-path bits are clouded too.
- **Walks** keep tracking with the phone locked in your pocket, using "While Using the App" location permission plus the background location mode. Tiles turn orange as you uncover them, and the phone buzzes if the app's open.
- **Steps** are counted by the phone's motion chip, with no extra battery use. Each walk keeps its steps, and Walks shows your steps today. Count steps in Settings turns it off.
- **Always on** is switched on by the first-run setup (`SetupView`), which asks for location, motion and notifications one at a time. With "Always" location permission, walks start by themselves when you're moving on foot and end after 10 minutes without moving. GPS pauses while you're still, and iOS relaunches the app after a few hundred metres if it was closed. Only on-foot points are saved. It can be turned off in Settings, and then you press Start walk.
- **Neighbours**: the suburbs within about 5 km of your places are looked up in the background, so walking into one adds it straight away, its streets are already in the shared cache, and its secrets can be researched before you get there. Overpass finds the localities (admin_level 9 in WA, 10 elsewhere in Australia) and one Nominatim lookup fetches their outlines. Overpass is often slow or down, so if it fails the app asks Nominatim which suburb each point on a 2.5 km grid is in instead, and retries a few times if that fails too. The list is kept in `nearby.json` for a month, and walking into one of these suburbs adds it without asking OpenStreetMap again. If your places are spread more than 60 km apart (a holiday suburb that added itself, say), the list is just for the ones within 30 km of the selected place, so it isn't fetched for everywhere in between. Every place uses the world hex grid, so tiles line up along the borders, and the map draws every place's clouds at once.
- **The map** starts tilted at an isometric angle with Apple's 3D buildings (Settings > 3D view to flatten it). Your position is drawn on top of the clouds, since MapKit's own dot would be under them.
- **Walking only**: fixes worse than 30 m accuracy are ignored, anything faster than about 12 km/h (by the GPS's own speed reading) doesn't count, and the phone's motion chip vetoes anything it thinks is cycling or driving, however slow. A spot only counts once two on-foot fixes in a row agree, and gaps over 150 m aren't joined up.
- **Secrets**: 136 bits of local history, Wardandi Noongar heritage and nature across about 30 suburbs of the Busselton area, in `Walkies/Lore/geographe.json` and `busselton-area.json` (research notes and sources in `design/lore/`). Each is hidden under a tile, with nothing on the map to give it away: stories about a spot go under the nearest street tile to it, the rest are spread out. Walk over one and you get a pop-up, or a notification if the phone's in your pocket. Found secrets are pinned on the map and kept in the Secrets book, each with its own sticker. In the code they're `LoreEntry` and "stickers". The art is made by `scripts/make-stickers.mjs` (Gemini 3 Pro Image, then cut out with Vision by `scripts/cutout.swift`).
- **Secrets for new suburbs** are researched by the server, once someone has added a suburb and walked at least three of its tiles, or once someone's next to it, and only if nobody has yet. The phones ask for the suburb you're in and the ones next to it with `lore:prepare` while the app's open (at most once every 30 minutes for the same ones), and the server checks each the same way, except the walk only has to have come within 5 km; up to ten a day and thirty a month per person, behind the suburbs people have walked. The phone's word isn't taken for it: the server checks the OpenStreetMap relation is an admin boundary between 0.1 and 750 km² (with a bounding box at most 5,000 km²), and that one of the person's own saved walks has GPS fixes inside it. Three research agents (Claude Sonnet 5.5 through OpenRouter, with web search, a page reader and Nominatim) save facts with exact quotes, Claude Opus 5.5 writes up to eight secrets, and each has to get past four checks: its quotes really are on the pages (checked in code), GPT-5.6 Terra finds every sentence supported by them (one it has doubts about goes back to the writer once to cut the words at fault, and is checked again), the rules (First Nations stories only in WA and only from approved sources), and its pin goes onto the nearest walkable street inside the suburb. Stickers are drawn by Gemini 3 Pro Image with two bundled ones as style references, and cut out with a flood fill. Every secret that passes the checks goes live. Stories about First Nations heritage, deaths or crime, or living people are still tagged, and used to wait for Mike's OK until he switched that off on 8 Nov 2026 (`reviewSensitive` in `convex/loreConfig.ts` turns it back on). It's a `@convex-dev/workflow` run of `@convex-dev/agent` steps in `convex/lorePipeline.ts`, and costs about $3 a suburb, most of it the research and the stickers (14 cents each). Before every paid call the server books a hold for the most it could cost, and doesn't make a call that could take the run past $6, or the UTC day past $30 or the month past $100; a call whose cost never comes back keeps its hold as spent. Runs also wait rather than start if they could take the day or month over. One person's walks can start three suburbs a day and six a month, and the queue takes turns between people. It only starts from walks when `LORE_AUTO` is `1` on the deployment. A suburb's research and each secret it writes are state machines on Mike's `@convex-dev/state-machines` (vendored in `vendor/`): `convex/loreMachines.ts` has their rules, the retries and the queue's 30-day expiry are their timers, and [docs/machines.md](docs/machines.md) is drawn from the same rules by `npm run diagrams` (`npm test` fails if it's out of date). Both apps ask `lore:forPlace` about each of your places that has an OpenStreetMap relation and isn't covered by the bundled secrets (`Walkies/Lore/bundled-places.json`, the server's list, which a server test keeps the same), so Busselton and Geographe never ask, and a phone with only those makes no calls for secrets at all. They ask when the app opens and after each sync, but no more than every ten minutes for a place nobody's researched yet, every couple of minutes while it's queued or being researched, and once an hour when it's done, and keep the answer and the sticker PNGs in `server-lore.json` and `server-stickers/` so they work offline (the art is only downloaded again when it changes). The secrets join the bundled ones, given to a place by its OSM relation rather than its name, and `placeStickers()` hides them without moving any sticker that's already placed. While a place is being looked into, the map says "Looking for secrets in Porlock…" under the place chip, then "5 secrets hidden in Porlock" when they arrive (or "Not many stories in Porlock yet" for a quiet one). If Mike hides one later it loses its pin if you hadn't found it yet, and stays in your book if you had. On the iPhone, ones waiting for his OK show in Settings under "Secrets waiting for you", with Approve and Hide, for Chef's admin only (`lore:adminPending`, `lore:adminApprove` and `lore:adminHide` check). The contract is in [shared/lore-api.md](shared/lore-api.md), the models and caps are in `convex/loreConfig.ts`, and the apps' side is `Walkies/Model/ServerLore.swift` (`ServerLore.kt` on Android).
- **Pushes**: when a suburb's research finishes with new secrets live, everyone who has it as a place gets a push ("5 secrets are hidden in Porlock"). Chef's admin (Mike) gets one for every run that finishes or fails, with how many secrets wait for his OK, and whenever someone else adds a place. Tapping one with secrets waiting opens Settings at "Secrets waiting for you", and it shows even with the app open. The iPhone hands its APNs token to the server after each sync (`devices:register`, `PushTokens` in `Walkies/Services/Notifier.swift`), signing out takes it off, and `convex/apns.ts` sends with the team's APNs key, the same one Poddle uses (`APNS_KEY_P8`, `APNS_KEY_ID`, `APNS_TEAM_ID`, `APNS_ENV` on the deployment). Android doesn't get pushes yet. Working out a push never fails the sync or publish it comes from (`convex/devices.ts`).
- **History**: every GPS fix from every walk is kept. A new city is built by replaying all past walks, so if you add a city later, the walks you've already done there count.
- **Storage** is local-first: everything is JSON in the app's Application Support folder, and the app works fully offline. Whenever there's signal it syncs with your account on Convex, so a lost phone loses nothing and a new phone gets everything back when you sign in.
- **Accounts** use Convex Auth v2 (`@convex-dev/auth` 2.0 beta) with Sign in with Apple and Google. Signing in is optional (App Store Guideline 5.1.1(v), which rejected 1.0.0 on 7 Nov 2026 for making people sign up): "Continue without an account" makes a guest account with Convex Auth's anonymous method (`users.guest`, named "Walker 3F7A", no email), so syncing and everything else work the same. At most 30 guest accounts are made a minute across everyone (`guestSignupsPerMinute`), since `auth:signInAnonymously` is public. A guest signing in with Apple or Google later keeps everything on the phone: the phone marks its data as a guest's (`owner.json` holds the owner and whether they're a guest, written in one go), and `SyncEngine.claimLocalData` hands a guest's data to whoever syncs next instead of wiping it, so it all goes up to the new account (this also covers a guest whose session ran out starting a fresh guest account). The guest account is then deleted with `users:deleteGuest`, which refuses anything but a guest, but only once everything in it has come down to the phone: after a reinstall the phone starts as the guest with nothing on it and pulls the guest's walks down, and signing in partway through leaves the guest account where it is rather than deleting walks that never arrived. Teams and Chef requests made as a guest don't come across. Since anyone can now get an account, `sync:saveWalk` and `sync:savePlace` refuse a file another row already uses (`requireOwnFile`), so nobody can take over and delete a shared street file or secret picture. Settings shows guests the sign-in buttons instead of Sign out. Each person only sees their own data.

## Running it

Open `Walkies.xcodeproj` in Xcode 27, pick your iPhone and hit Run. It needs iOS 18 or later, and uses the iOS 26 glass look where it can. Signing is set to the same team as Lets Build It (`4DTAZSZL6B`).

The project uses Xcode's synced folders, so any Swift file you drop into `Walkies/` is picked up without touching the project file.

Tests:

```bash
xcodebuild -project Walkies.xcodeproj -scheme Walkies -destination 'platform=iOS Simulator,name=iPhone 17 Pro' test
```

To fake a walk in the simulator, start a walk in the app and then:

```bash
scripts/sim-walk.sh scripts/routes/navigation-way.txt
```

Debug builds can show a sample step count in the simulator with `-fakeSteps YES`. The argument and sample counts are compiled out of Release.

To test always-on without waiting 10 minutes for a walk to end, launch with a shorter gap: `xcrun simctl launch booted com.mikecann.walkies -autoWalkGap 20`.

### Simulator test accounts

Debug simulator builds have a small **Test sign-in (simulator only)** button. It uses Convex Auth v2's anonymous method to create a fresh account without Apple or Google, then names it and marks it as not a guest. The server refuses the test wrapper unless `WALKIES_TEST_SIGNIN` is exactly `1`; plain anonymous sign-in is how guests start, so it works everywhere. Enable that variable only on dev (`resolute-pig-177`), never production. It is optional and disabled when unset. No user schema changes are needed.

For two installed Debug simulators, launch each with its device UUID and a different name:

```bash
xcrun simctl launch <simulator-A-UUID> com.mikecann.walkies -testSignIn -testUserName 'Sim A'
xcrun simctl launch <simulator-B-UUID> com.mikecann.walkies -testSignIn -testUserName 'Sim B'
```

`-testSignIn` runs once at launch only if signed out. It saves and refreshes the session in the usual Keychain, so relaunching keeps the same user. Sign out before launching again to create a new account. `-testUserName` also applies to the button; without it the server chooses a name like `Test walker 3F7A`. Test accounts have no email and never merge by email. The button, launch arguments and test sign-in code are compiled out of Release and physical-device builds. Create a team on one simulator and join it with its invite code on the other.

## Backend

Convex, in Sydney (`aws-ap-southeast-2`), team `mikec`, project `walkies`:

- **dev** `resolute-pig-177`: the simulator talks to this one.
- **production** `savory-bee-296`: real phones talk to this one.

```bash
npm install
npx convex dev
```

Deploy with `npx convex deploy`. The auth signing keys were set with `npx @convex-dev/auth` (dev) and `node scripts/set-prod-auth-keys.mjs` (prod).

How sync works: walks never change once finished, tiles only get uncovered and secrets only get found, so syncing is just adding. The phone uploads anything the server hasn't got (walk and city files go to Convex file storage), downloads anything it hasn't got, and merges cities by keeping every tile either copy uncovered. See `convex/sync.ts` and `Walkies/Services/Sync.swift`.

Teams in `convex/teams.ts` hold membership only: names, colours, photos and invite links, with creator controls and up to eight members. Your clouds and secrets stay yours. The place chip shows your own head and progress, then opens a Team section with members' heads and links to team settings. Start a team and Join with a code are available there; Change place opens your personal place list. Membership is cached in one `teams.json` file and refreshed by sync. Shared maps, team uploads and saved-walk replay onto team grids have been removed. See the [team design](design/coop.md) and [membership API](design/teams-api.md). Run backend tests with `npm test -- --configLoader runner`, check types with `npx tsc -p convex --noEmit`, and lint with `npm run lint` (the state machine library's rules).

Suburb street data is shared across accounts in `placeData`, keyed by OSM relation id. `places:get` requires sign-in and returns a storage URL for compact JSON (GeoJSON boundary rings and tagged street lines), refreshing after 60 days. An expired copy is still handed over straight away while the warm queue fetches a new one (or, if it gave up on that place in the last day, leaves it till later), so nobody waits on Overpass for a place it already has. `places:warm` schedules missing or stale neighbours without waiting for OSM. Fetch markers deduplicate work; `osmId: 0` is a shared Nominatim throttle, keeping requests at least 1.1 seconds apart. A marker has no file until its first fetch finishes. Overpass's answer is parsed and stored in a Node action (`convex/placeStreets.ts`), since a big suburb's is more than the default runtime's 64 MB of memory. A place stays on the warm queue until its fetch finishes, a fetch whose action died counts as a failed try, and one that fails is tried again for about a day. A place that fails while someone's adding it joins the queue too, so it's there when they try again. The queue takes turns between people (`placeTurns`), so one person's long list of neighbours doesn't hold up everyone else, and each can have at most 1,000 places on it and be fetching three at once by opening them. Places OpenStreetMap has no outline for, or with too many streets to cache, aren't retried. A cron starts the queue's worker again if it died with places still queued. These files contain public OSM data, not anyone's walks.

Offline cache checks: `node scripts/test-places.mjs` and `bash scripts/test-places-model.sh`. The latter runs the real Swift builder and HTTP fallback tests on macOS when Simulator is unavailable.

Sign in with Apple uses the iPhone's own sheet (`ASAuthorizationAppleIDProvider`, `Walkies/Services/AppleSignIn.swift`, with the `com.apple.developer.applesignin` entitlement). It hands the app an identity token, which `auth:signInWithAppleNative` checks against Apple's keys (issuer, the `com.mikecann.walkies` audience, expiry and the sign-in's nonce, in `convex/appleIdentityToken.ts`) before signing in on the same "apple" provider as the web page, so one Apple ID is one account either way. Mike wants the system sheet in all his apps rather than Apple's web page. If the native sheet itself fails, it falls back to Apple's web page. It may not get Apple's own test devices in either: Poddle's Sentry showed Apple's test devices failing every way of signing in (the web sheet, the native sheet with error 1000, and Safari) shortly after each App Store submission on 1.0.7 to 1.0.9, which looks like an automated check, and those builds were approved anyway.

Google (and Apple's fallback) runs the provider's page in an `ASWebAuthenticationSession`. Convex Auth's callback (`/oauth/apple/callback`, `/oauth/google/callback`) sends the browser on to `/app/signed-in?convexAuthCode=…` on the same deployment, which bounces to `walkies://signed-in?…` for the sheet to catch. The app then calls `completeSignInWith…` with the code. When iOS won't open the sheet at all, the page opens in Safari instead and comes back on the same `walkies://signed-in` link.

### Setting up Apple and Google sign-in

Each deployment needs its own return URLs registered:

- dev: `https://resolute-pig-177.ap-southeast-2.convex.site`
- prod: `https://savory-bee-296.ap-southeast-2.convex.site`

**Apple** (developer.apple.com > Certificates, IDs & Profiles):
1. Identifiers > App IDs > `com.mikecann.walkies`: tick Sign in with Apple.
2. Identifiers > + > Services IDs: make one, e.g. `com.mikecann.walkies.signin`. Tick Sign in with Apple > Configure: primary App ID `com.mikecann.walkies`, domains `resolute-pig-177.ap-southeast-2.convex.site` and `savory-bee-296.ap-southeast-2.convex.site`, return URLs `<site>/oauth/apple/callback` for both.
3. Keys > +: tick Sign in with Apple (configure it for `com.mikecann.walkies`), download the `AuthKey_<ID>.p8` and note the key ID.

**Google** (console.cloud.google.com, a project for Walkies):
1. APIs & Services > OAuth consent screen: External, add yourself and your dad as test users.
2. Credentials > Create credentials > OAuth client ID > Web application. Authorised redirect URIs: `<site>/oauth/google/callback` for both sites. Copy the client ID and secret.

Then put them in a JSON file (see the top of `scripts/set-oauth-keys.mjs`) and run it for each deployment:

```bash
node scripts/set-oauth-keys.mjs dev ~/Downloads/walkies-oauth.json
```

```bash
node scripts/set-oauth-keys.mjs prod ~/Downloads/walkies-oauth.json
```

What's set up now (2026-10-19): Services ID `com.mikecann.walkies.signin` (shown to people as "Walkies"), Sign in with Apple key `PSB7VX6ZD6` (it replaced `CYUWDZYQ3R` on 29 Oct 2026, after the old key turned up in agent transcripts), and Google project `walkies-512104` on mike.cann@gmail.com with the "Walkies (Convex)" web client. Google's consent screen is in Testing, so only listed test users can sign in. To swap the Apple key, make a new one, then run the script with a JSON holding just `appleKeyId` and `appleKeyFile`; it skips anything missing.

Signing in with Apple and Google gives the same account when both vouch for the same email (`existingUser` in `convex/users.ts`). Users made twice before that was in place are folded together by `users:mergeDuplicateUsers`, which points the newer one at the older with `mergedInto`; every function finds who's signed in with `currentUserId`, which follows it.

### Chef (feature requests)

Settings has "Suggest a feature", which opens Chef, Seth Raphael's feedback board (`@convex-dev/feedback`, private and pre-release, from `convex/chef-cloud`, formerly `sethconvex/feedback-chef`). People type a request or send a screenshot with a voice note and follow it through; the admin (Mike's prod account) sees the approval queue in the same sheet. Cloud builds aren't set up.

- Backend: the component in `convex/convex.config.ts`, the API in `convex/chef.ts` (written by `npx chef init --no-cloud`, then pointed at `currentUserId` so merged accounts are one person). The package is vendored in `vendor/` from a pinned commit of `convex/chef-cloud` (was `sethconvex/feedback-chef`).
- App: the `ChefKit` Swift package, pinned to the same commit. `Walkies/Services/ChefConnection.swift` lets it use Walkies' own HTTP client and sign-in, polling where ChefKit expects live subscriptions. Its floating button is hidden; Settings opens it with `ChefKit.present()`.
- Admin: `npx convex run chef:chefSetAdmin '{"userId":"<users _id>"}' --prod`.

## Website

`web/` is the website, [walkies.mikecann.app](https://walkies.mikecann.app): the home page, `/privacy` and `/support`, which the App Store listing and Google's sign-in screen link to. It's plain HTML with no bundler: `scripts/build-web.mjs` wraps each page in `web/src/layout.html` and copies `web/public` alongside into `web/dist`. The few things that change (the App Store link and `APP_STORE_LIVE`, the support email, the GitHub link, the privacy policy's date, the promo video on YouTube) are in `web/site.mjs`. It's served by Convex static hosting on the same deployment as the backend, so `convex/http.ts` keeps the app's own routes (sign-in, the association file, `/join/<code>`) and has built-in `/privacy` and `/support` pages for until the site's uploaded.

| Script | What it does |
|---|---|
| `npm run web:build` | Build into `web/dist` |
| `npm run web:serve` | Build and serve it on http://localhost:5175, the way prod does |
| `npm run web:shots` | Phone and desktop screenshots of every page into `web-shots/` |
| `npm run web:screens -- <folder>` | Make `web/public/screens/*.webp` from full-size iPhone screenshots (needs ffmpeg) |
| `npm run web:images` | Remake the icons, stickers and the link preview (`og.jpg`) in `web/public/img` |
| `npm run web:upload:dev` | Build and upload to dev's static hosting |
| `npm run web:upload:prod` | Build and upload to prod's |

Deploy the backend first (it adds the static hosting component), then upload. Once Walkies is on the App Store, set `APP_STORE_LIVE` to `true` in `web/site.mjs` and upload again, so the badges link to it.

Pointing `walkies.mikecann.app` at prod takes two things. In the Convex dashboard, open the prod deployment (`savory-bee-296`), go to Settings > Custom Domains and add `walkies.mikecann.app` for HTTP actions. Then in Cloudflare, add the two records the dashboard asks for on `mikecann.app`: a CNAME `walkies` to `convex.domains`, proxied (the orange cloud, the same as `poddle`), and a TXT `_convex_domains.walkies` set to `savory-bee-296`. Both were added on 23 Oct 2026. If the dashboard offers to make it the deployment's `CONVEX_SITE_URL`, leave that off for now: Convex Auth builds the Apple and Google return URLs from it, and those are registered on the `convex.site` address.

### Admin page

[walkies.mikecann.app/admin/machines](https://walkies.mikecann.app/admin/machines) is the state machines viewer (`@convex-dev/state-machines/viewer`) on prod's live data, read-only. It's a small React page in `web/admin`, which `scripts/build-web.mjs` builds with Vite into `web/dist/admin`, so the usual upload deploys it with the site. People sign in with Google or Apple through the same Convex Auth web flows as the app's sheet; `https://walkies.mikecann.app` is in `allowedRedirectOrigins` (`convex/auth.ts`) because it isn't `CONVEX_SITE_URL`. Only Chef's admin sees anything: `convex/viewer.ts` answers null to everyone else, by `lore.ts`'s `isAdmin`. `convex/http.ts` serves the page with its own CSP and `no-store`. To try it on dev, `npx convex dev --once`, `npm run web:upload:dev`, then open `https://resolute-pig-177.ap-southeast-2.convex.site/admin/machines` (make your dev account admin with `chef:chefSetAdmin`).

## App Store

Walkies is "Walkies: Explore Your Suburb" in App Store Connect (Apple ID `6826001880`): free, iPhone only, worldwide, released by hand. Every step from deploying to submitting is in [the release runbook](docs/runbooks/appstore-release.md), and the App Privacy answers are in [app-privacy-answers.md](docs/runbooks/app-privacy-answers.md). The listing copy, categories, age rating and review notes are in `appstore/metadata.json`, which `node scripts/appstore-metadata.mjs` sets (`--dry-run` first).

| Script | What it does |
|---|---|
| `scripts/screenshots.sh` | The 6.9" screenshots into `appstore/screenshots/`, from sample data only |
| `node scripts/appstore-metadata.mjs --dry-run` | What the listing script would change |
| `node scripts/appstore-screenshots.mjs <pngs>` | Upload screenshots to the version being prepared |
| `scripts/appstore-upload.sh` | Archive, export and validate a build; `UPLOAD=1` uploads it |
| `node scripts/appstore-submit.mjs <build>` | Attach a processed build; `--submit` sends it to App Review |

**Ratings.** Apple's rating popup is asked for after you tap Done on a walk's celebration and it's gone, once you've done at least 3 walks on at least 2 different days, and at most once every 90 days (iOS decides whether it really shows). The map also gets a review card from Mike (his face, "Hi, I'm Mike. I make Walkies on my own. A quick review really helps.", Write a review and Send feedback, which opens Chef) once those walks are in and Walkies has been on the phone a week, never in the same run of the app as the popup, and never during a walk. ✕ or either button puts it away for good. Nothing asks how you feel first, and both buttons always show: guideline 5.6.1 doesn't allow review gating. The rules and the card's states are in `Walkies/Services/ReviewPrompt.swift`; Settings has Rate Walkies too. Debug builds show the card with `-forceReviewCard`, or `scripts/screenshots.sh review` for a screenshot of it.

The screenshots come from a Debug-only screenshot mode (`-WalkiesScreen <screen>`, in `Walkies/Services/ScreenshotMode.swift`): a made-up explorer a few weeks into Fremantle, with a long weekend in Busselton for the secrets, built from the OpenStreetMap streets in `appstore/sample/` by `Walkies/Model/SampleExplorer.swift`. Release builds have none of it, and only know about the prod deployment.

## What's new

After an update, the map gets a What's new tour once: a cream sheet up from the bottom with a page per change, each with a little animated picture over the treasure map, "1 of 4", ‹, Skip, and Next (Done on the last). Swipe sideways to turn pages and down to close. Feature requests that shipped on Chef since you last looked are added as extra pages ("You asked for this: …"), so ChefKit's own What's new sheet is switched off (`ChefKit.showsWhatsNew = false` in `WalkiesApp.swift`) and there's one popup, not two. Its seen time carries over from ChefKit's (`ChefKit.whatsNewSeen.chef`).

It never shows on a fresh install or with nothing new, and only once the map's been idle a moment: not during setup, a walk (or one starting), the celebration, a secret or any sheet or alert. If it can't show this launch, it's next launch. Closing it any way marks it seen. Settings > What's new plays the latest release's pages again. The rules are in `Walkies/Services/WhatsNewPrompt.swift` and `Walkies/Model/WhatsNew.swift` (`WhatsNewTests`), the sheet in `Walkies/Views/WhatsNewSheet.swift` and the pictures in `WhatsNewArt.swift`. Android does the same (`model/WhatsNew.kt`, `ui/WhatsNewSheet.kt`), without Chef.

**Adding the next release** is one entry at the top of `releases` in `shared/whats-new.json`, which both apps bundle, alongside the version bump that release needs anyway (iOS `MARKETING_VERSION`, Android `versionName` and `versionCode`). Neither app shows an entry newer than its own version:

```json
{ "version": "1.0.6", "detailsUrl": null, "pages": [
  { "art": "trailToMap", "text": "What changed, in a sentence or two." }
] }
```

`version` is the app version it's for: the tour shows the newest entry at or below the running version that's newer than the last one seen. The pictures are `trailToMap`, `hexGrid`, `cloudsClearing`, `twoPhones` and `request` (a trail to the lightbulb, also used for Chef's pages); a new one means drawing it in `WhatsNewArt.swift` and `WhatsNewArt.kt`. A `detailsUrl` adds a "Full release notes ↗" link.

On iOS, Debug builds show the tour whatever's been seen with `-forceWhatsNew` (`-whatsNewPage 3` to open on a page, `-fakeChefShipped` to use one made-up Chef request instead of Chef's), and `scripts/screenshots.sh whats-new-1` takes a screenshot of a page. On Android, debug builds take the intent extras `--ez forceWhatsNew true --ei whatsNewPage 3` on a fresh launch (`adb shell am start -S -n com.mikecann.walkies/.MainActivity …`), since the tour has already looked once in a running app. Android has no Chef flag.

## Code map

- `Walkies/Model/` is the maths: world and local projections (`Geo`), the world hex grid, boundaries and point-in-polygon, cities, walks, and the GPS filter (`CoverageTracer`).
- `Walkies/Services/` talks to OpenStreetMap (`OSMClient`), builds a city's tiles (`CityBuilder`), runs GPS (`LocationTracker`) and saves files (`Store`).
- `Walkies/Services/Account.swift` is Apple and Google sign-in and the session (Keychain, token refresh), `Sync.swift` is the sync engine, and `Convex.swift` calls Convex over its HTTP API.
- `convex/` is the backend: auth, schema and sync functions.
- `Walkies/Services/CrashReporting.swift` (`CrashReporting.kt` on Android) sends crashes and errors to Sentry (org `mikec`, project `walkies`, tagged `component: ios` or `android`). Only Release builds on a real phone start it, never Debug, the simulator, the emulator or tests, and reports carry no location, user or device ID.
- `Walkies/AppModel.swift` ties it together: GPS fixes in, tiles uncovered, saved every 30 seconds.
- `Walkies/Views/` is SwiftUI, apart from `FogMapView`, which wraps `MKMapView`, and `Clouds.swift`, a custom MapKit overlay renderer. It draws a soft cloud sprite over every unwalked hex (all the grey undersides first, then all the white tops, so they merge into one blanket), cuts soft holes over walked hexes, and dots the hidden streets on top. The sprites are drawn in code at launch.
- The app icon and the Start walk and Secrets icons were drawn by Gemini 3 Pro Image. The concepts and their prompts are in `design/app-icon/`; the icon is `icon-badge`.

## Ideas for later

- Pull past walks out of Apple Health, so a new city starts with everywhere you've already been.
- Point you at the nearest patch of fog.
- A Live Activity on the lock screen showing new tiles this walk.
- Sync to Convex so a few people can race on the same suburb.
- A choice of tile size.
