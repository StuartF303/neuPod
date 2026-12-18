# Inviting testers

The owner runs `scripts/app/release/invite ios|android`. It reads `~/.neupod-signing/testers.csv`, checks it, shows
the list with addresses masked, and waits for `invite <count>` typed back. It writes one filled-in letter per tester
to `~/.neupod-signing/outbox/<date>/`, for the owner to send from the feedback mailbox. Full addresses are never
logged. An agent may run `invite ... --dry-run` (checks the list, shows one letter with no address).

```csv
platform,track,first_name,last_name,email
ios,internal,Ann,Example,ann@example.com
android,closed,Bob,Example,bob@example.com
```

## Who goes where

| Group | Who | Limit | Notes |
| --- | --- | --- | --- |
| TestFlight internal | the owner, close collaborators | 100 | must be users on the App Store Connect account; no review; every build if the group has automatic distribution on |
| TestFlight external (later) | wider testers | 10,000, by email or public link | first build needs Beta App Review; later ones may not need a full one |
| Play internal | the owner, close collaborators | 100 | live within minutes; no review |
| Play closed | the 12-for-14-days testers, and everyone else on Android | lists set in Play Console | a personal account made after 13 Nov 2023 needs 12+ opted in for 14 continuous days before production |

**Plan Android people once.** Someone opted in to the internal test cannot receive the closed test until they leave
the internal one. `invite` refuses a tester listed on both. Keep the internal track to people who need every build
first (the owner); put everyone counted for the 14 days on closed.

**Recruit 15 to 20 for the closed test**, not 12: one drop-out under 12 restarts the 14 days. Log the opted-in count
from Play Console daily: `scripts/app/release/status android --log-closed <count>`; `status` shows the run.

## iPhone

- **Internal**: invite each person in App Store Connect > Users and Access (a role with access to neuPod only;
  Developer or Marketing is enough to test), then add them to the internal group in TestFlight. TestFlight emails
  them. `invite ios` prints these steps and writes the letters.
- **External** (when the owner turns it on): set `ASC_EXTERNAL_GROUP` in `release.env`. `invite ios` creates each
  tester in that group with `POST /v1/betaTesters` (which sends TestFlight's invitation); `--resend EMAIL` sends one
  again with `POST /v1/betaTesterInvitations`.
- **Beta App Review** for the first external build needs: a review contact (name, phone, email: the owner's
  choice, not committed), "What to Test" notes, a beta app description, and sign-in details (none: no account).
  Draft for the description: *"neuPod plays the music files you already have, from a folder you choose on the
  phone or in Files. It has a click-wheel interface, makes no network connection and collects no data."*
- **Warning, decision R-1:** the name ("Pod") and the click wheel could be questioned under guideline 5.2.5 at Beta
  App Review. RELEASE.md R-1 proposes an external build exactly to see how review reacts. Keep "iPod" and Apple marks
  out of every field.
- **Expiry:** a build stops opening 90 days after upload. `status` warns 14 days ahead; ship a newer build before.

## Android

- Play's API (`edits.testers`) manages **Google Groups only**, not email lists. Email lists are edited in Play
  Console (Testing > the track > Testers). To script it, make one Google Group per track and add the group to the
  track; then membership is managed in Google Groups.
- Testers must open the **opt-in link** and accept; they can't find a test by searching the Play Store. The link
  appears in Play Console only once a release on that track is published. Put it in `release.env`
  (`PLAY_INTERNAL_OPTIN_URL`, `PLAY_CLOSED_OPTIN_URL`).
- Set the track's feedback email to `FEEDBACK_EMAIL`: the internal track has no other feedback channel.

## The letters

Templates: [`scripts/app/release/templates/invite-ios.txt`](../../../../scripts/app/release/templates/invite-ios.txt)
and [`invite-android.txt`](../../../../scripts/app/release/templates/invite-android.txt). They cover what neuPod
is, how to join, which account to use, what to try, how to send feedback, how to leave, the warning **not to delete
the app before updating** (that can erase its library and settings), and what to do when a build has been removed.
`invite` fills `{{FIRST_NAME}}`, `{{VERSION}}`, `{{FEEDBACK_EMAIL}}`, the opt-in link and the track notes.

## "The build has been removed" (send to a tester who reports it)

1. Open TestFlight from its own icon (not from an old email or link).
2. Pull down on the list to refresh; a newer build may be waiting: tap Update.
3. Check TestFlight is signed in with the Apple ID that was invited.
4. Still nothing: write to the feedback address. (The build may have expired after 90 days or been expired on
   purpose; `status` shows which.)

On Android the equivalent is: check the Play Store account, open the opt-in link again, wait a few minutes.
