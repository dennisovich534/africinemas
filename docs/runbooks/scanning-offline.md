# Runbook: scanning when we're offline (plan 17.2b, part 7)

For the person running the door, and for the manager who follows up afterwards. The design is in `docs/specs/offline-scanner.md`; this is what to do.

**The rule in one line:** open the scanner online before doors open, see **Ready for offline**, and then keep scanning whatever happens to the internet. Afterwards, look at **Door exceptions**.

## Before doors open (every day, 10 minutes)

1. On each scanning phone, open the installed **AfriCinemas Door** app **with internet**. (Android 10+ with current Chrome, or iPhone with iOS 16.4+, both installed to the home screen. Not a browser tab.)
2. Sign in and start your shift. The first time on a phone, give it a name, such as "Main door".
3. Wait for **Ready for offline**. It lists the showtimes and how many tickets the phone has. If it says **Not ready**, read what's missing:
   - Each line of the checklist says what's missing. *The app's files aren't kept* or *the page isn't opened from the scanner's worker*: close and reopen the scanner once online. *No copy of the tickets yet*: wait, or check the signal and reload.
   - *Offline scanning is off*: a manager turns it on in Back office > **Door exceptions** > **Scanning offline** > **Turn on**. Each phone gets its permission when it opens online during its shift.
   - Storage unavailable or not kept: the phone isn't set up properly. Use another phone, or the printed door list.
4. Choose the showtime. Scan one test ticket online if you have one.
5. **Use one phone per showtime while offline.** Two phones can't see each other's scans until they reconnect, so the same ticket could get in twice.
6. Keep each phone charged, and **don't clear the browser's data or sign out**.

## During the show

- **Online:** nothing changes. The banner says "Online · tickets as of …".
- **The internet drops:** the banner turns to "Offline: checking against tickets as of …". Keep scanning. Answers are the same wording as online: let in, already used, wrong showtime, not a ticket.
- **Offline for over 30 minutes:** for someone not on the list, ask for their M-Pesa message and check it matches a payment for that showtime, as the banner says.
- **The app was closed:** open it from the home screen. It starts without internet, and keeps working until its permission ends. The banner says when.
- **"Sign in again within 15 minutes":** the server said the session ended while the internet works. This is **not** an outage. Sign in again, or tell a manager.

### Letting someone in anyway

Only when someone shows a valid M-Pesa payment message but the ticket won't scan, and you can't check online. Press **Let in anyway**, type the **M-Pesa code** and the number of people, and save. The server checks the code against the cinema's payments after you reconnect. Never use this for someone with no payment.

## After reconnecting

The phone uploads its scans by itself ("Back online: uploading 37 scans…", then "Uploaded"). **Keep the app open until "N scans waiting to upload" is gone.** If "Uploaded. N door exceptions for your manager" appears, tell the manager.

If a phone is lost, broken or flat, scan with another phone that shows **Ready for offline**, or use the printed door list. A manager presses **Stop scanning offline** beside that phone in Back office > **Door exceptions** > **Scanning offline**, so it can't admit anyone more.

## The manager: Door exceptions

Back office > **Door exceptions** (owners, general managers and box office managers). Each line is a showtime, an event, the phone and the times. The kinds:

| What it says | What happened | What to do |
|---|---|---|
| Double entry | The same ticket was admitted on two phones while offline | Usually nothing, unless it keeps happening. Mark handled |
| Admitted after a refund / revoked | A ticket was refunded or revoked, and the offline phone didn't know yet | Check the booking and the refund. Mark handled with a note |
| Let in, matched | A let-in matched a payment and used the booking's tickets | Nothing is shown here; it's settled |
| Over-admitted | More people were let in than the booking has seats | Decide whether to charge the difference. Note it |
| Payment is a refund task | The M-Pesa payment arrived late and is being refunded | Don't refund it; the person was admitted. Ask the owner to cancel the refund |
| Unmatched | 48 hours after, no payment matched the M-Pesa code | Follow up with the usher who let them in. Mark handled with a note |

Press **Mark handled** and write what you did (1 to 500 characters). It's audited. Records are deleted **a year** after we received them.

## When it goes wrong

| Problem | Do |
|---|---|
| "Not ready" at 18:30 and the shift starts at 19:00 | Reload online once. If still not ready, use the printed door list for that phone |
| A phone says "This device's clock is wrong" | Fix the phone's date and time (set automatic), then reload. Until then its time is shown as uncertain in Door exceptions |
| "scans waiting to upload" doesn't go down | Check the signal. If the internet is fine but it's stuck, **don't sign out or clear data**; tell the owner and keep the phone |
| The usher signed out with scans waiting | The scans stay on the phone. The same member signing in again on that phone uploads them. Another member can't |
| The phone's data was cleared | The scans on it are lost. Compare with the door list and note it for the manager |

## Training notes (10 minutes at the door)

1. **Show Ready for offline** and say what it means: the phone has a copy of today's tickets.
2. **Turn on aeroplane mode** and scan a good ticket, the same ticket again, a ticket for another showtime, and a made-up code. The four answers come out as they do online.
3. **Turn the internet back on** and watch "Uploading…". Then show the same ticket scanned online: "Already used".
4. **Practise Let in anyway** with a test payment code, then show the manager's Door exceptions line.
5. **Three don'ts:** don't sign out with scans waiting, don't clear the browser's data, and don't share one showtime between two phones while offline.

## The rehearsal (before the pilot)

Spec section 20, with **an Android phone and an iPhone**, 200 printed tickets, 3 hours. Pass only if **all** are met, and write each result and the date in `docs/failure-modes.md` rows 1.7, 1.9 and 1.10 before marking them done:

| Measure | Target |
|---|---|
| Offline scan to answer, 95th percentile | 300 ms or less |
| Age of applied sync while active and online, 95th percentile | 60 s or less |
| Cold launch offline from the home screen | 10 out of 10 |
| Uploading 500 queued scans after reconnecting | 30 s or less |
| Battery over 3 hours of scanning | 20% or less |
| Admissions lost | 0 |

Someone who didn't write this page should follow it start to finish, with the server stopped for part of it, and note where they got stuck.
