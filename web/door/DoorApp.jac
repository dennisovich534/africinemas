"""The installed scanner at /door/<cinema> (plan 17.2b; docs/specs/offline-scanner.md).

It opens with no connection (§13): it registers the scanner's service worker
(core/door/shell.jac), reads the grant and the door copy from IndexedDB first, then
tries the network. Online it asks the server (redeem_ticket with a scan id); when the
connection is lost it decides from the copy, in the order of §9.4, and keeps what it did
in the journal to upload when we're back (doorsync.jac, doorstore.jac).

It runs outside the back office (no sign-in check, no site lookup), so nothing here
asks the server for anything it can't do without.
"""

import from react { useState, useEffect }
import from ..theme.ThemeProvider { ThemeProvider }
import from ...components.ui.button { Button }
import from ...components.ui.input { Input }
import from ..backoffice.ScannerSection { Camera, ResultCard, describe }
import from .doorstore {
    normalize,
    door_hash,
    now_ms,
    clock_note,
    clock_restore,
    clock_saved,
    get_meta,
    put_meta,
    device,
    name_device,
    new_id,
    readiness,
    let_in_anyway,
    earlier_let_ins,
    count_of,
    VECTOR_SALT,
    VECTOR_REF,
    VECTOR_HASH
}
import from .doorsync { sync, scan_online }

glob TICK_MS: int = 5000,
     SYNC_MS: int = 30000,
     REPEAT_MS: int = 4000,
     TITLES: dict[str, str] = {
         "snack_code": "Snack code",
         "invalid_code": "Not a ticket",
         "offline_not_allowed": "Offline scanning ended",
         "not_on_list": "Not on the list",
         "wrong_showtime": "Wrong showtime",
         "showtime_closed": "Showtime closed",
         "too_early": "Too early",
         "showtime_over": "Showtime over",
         "ticket_voided": "Cancelled ticket",
         "ticket_refunded": "Refunded ticket",
         "already_redeemed": "Already used"
     };

def _head_links {
    # The scanner's manifest and icon, so it installs as its own app.
    doc: any = document;  # jac:ignore[W1037,W2001]
    if doc.querySelector('link[rel="manifest"]') {
        return;
    }
    for (rel, href) in [
        ("manifest", "/door/manifest.webmanifest"),
        ("apple-touch-icon", "/static/assets/door/icon-192.png"),
        ("icon", "/static/assets/door/icon-192.png")
    ] {
        link: any = doc.createElement("link");  # jac:ignore[W1037,W6001]
        link.rel = rel;
        link.href = href;
        doc.head.appendChild(link);
    }
}

def _loaded_files -> list[str] {
    # The /static/ files this page has loaded: the bundle, styles, fonts, the QR worker.
    win: any = window;  # jac:ignore[W1037,W2001]
    found: list[str] = [];
    for res in win.performance.getEntriesByType("resource") {
        url: any = new(win.URL, res.name);  # jac:ignore[W1037]
        if url.origin == win.location.origin and url.pathname.startsWith("/static/") {
            found.append(url.pathname + url.search);
        }
    }
    return found;
}

def _bundle_version(files: list[str]) -> str {
    # The client bundle's hash, from /static/client.js?hash=…: this version of the app.
    for f in files {
        if f.startswith("/static/client.js?hash=") {
            return f.split("hash=")[1];
        }
    }
    return "";
}

async def _keep_shell -> dict[str, any] {  # jac:ignore[W1037]
    # Registers the worker and asks it to keep this version's files.
    win: any = window;  # jac:ignore[W1037,W2001]
    nav: any = win.navigator;  # jac:ignore[W1037]
    if not nav.serviceWorker {
        return {"ok": False, "error": "This browser has no service workers."};
    }
    await nav.serviceWorker.register("/door/sw.js", {"scope": "/door/"});
    ready: any = await nav.serviceWorker.ready;  # jac:ignore[W1037]
    files = _loaded_files();
    version = _bundle_version(files);
    if not version {
        return {"ok": False, "error": "Couldn't tell this version of the app."};
    }
    channel: any = new(win.MessageChannel);  # jac:ignore[W1037]
    def waiter(resolve: any) {  # jac:ignore[W1037]
        channel.port1.onmessage = lambda (e: any) { resolve(e.data); };  # jac:ignore[W1037]
    }
    answer: any = new(win.Promise, waiter);  # jac:ignore[W1037,W2001,W6001]
    ready.active.postMessage(
        {
            "type": "keep",
            "version": version,
            "urls": files,
            "shell": win.location.pathname
        },
        [channel.port2]
    );
    return await answer;
}

def _hm(iso: str, tz: str) -> str {
    win: any = window;  # jac:ignore[W1037,W2001]
    return new(win.Date, iso).toLocaleTimeString(  # jac:ignore[W2001]
        "en-GB", {"hour": "2-digit", "minute": "2-digit", "timeZone": tz}
    );
}

def Check(label: str, state: str, detail: str = "") -> JsxElement {
    # One line of the readiness list: "yes", "no", or "…" while it's being checked.
    mark = {"yes": "✓", "no": "✗"}.get(state, "…");
    return
        <li
            className="flex items-baseline gap-3 py-1.5"
            data-testid="door-check"
            data-state={state}
        >
            <span aria-hidden="true" className="w-4 font-semibold">{mark}</span>
            <span className="flex flex-col">
                <span>
                    {label}
                    <span className="sr-only">{f": {state}"}</span>
                </span>
                {detail
                    and <span className="text-xs text-muted-foreground">{detail}</span>}
            </span>
        </li>;
}

def:pub shown_answer(source: str, answer: any, tz: str) -> dict[str, str] {  # jac:ignore[W1037]
    # What the result card says, for an answer from the server or from this device.
    if source == "online" {
        return describe(answer, tz);
    }
    if answer["admit"] {
        return {
            "kind": "admit",
            "title": "Admit",
            "detail": answer["words"] + " · checked on this device"
        };
    }
    return {
        "kind": "refuse",
        "title": TITLES.get(answer["code"], "Not admitted"),
        "detail": answer["words"]
    };
}

def Banner(note: str, tone: str = "info") -> JsxElement {
    return
        <p
            role="status"
            data-testid="door-banner"
            data-tone={tone}
            className={"rounded-md px-3 py-2 text-sm "
                + (
                    "bg-amber-500/20"
                        if tone == "warn"
                        else (
                            "bg-destructive/10"
                                if tone == "bad"
                                else "bg-emerald-500/15"
                        )
                )}
        >
            {note}
        </p>;
}

def _only(text: str, allowed: str) -> bool {
    # True if `text` is made only of characters of `allowed` (and isn't empty).
    if not text {
        return False;
    }
    for ch in text {
        if ch not in allowed {
            return False;
        }
    }
    return True;
}

def LetIn(
    screening_id: str,
    grant: any,  # jac:ignore[W1037]
    done: any  # jac:ignore[W1037]
) -> JsxElement {
    # §10: let a person in who isn't on the list, with their M-Pesa message.
    [mpesa, set_mpesa] = useState("");
    [people, set_people] = useState("1");
    [seats, set_seats] = useState("");
    [problem, set_problem] = useState("");
    [asking, set_asking] = useState(0);

    async def record {
        code = mpesa.strip().upper();
        n = int(people) if _only(people, "0123456789") else 0;
        if len(code) < 8
            or len(code) > 12
            or not _only(code, "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789") {
            set_problem(
                "Type the M-Pesa code from their message (8 to 12 letters and numbers)."
            );
            return;
        }
        if n < 1 or n > 20 {
            set_problem("How many people? 1 to 20.");
            return;
        }
        before = await earlier_let_ins(code);
        if before > 0 and asking == 0 {
            set_asking(before);
            return;
        }
        mine: dict[str, any] = await device();  # jac:ignore[W1037]
        await let_in_anyway(
            screening_id,
            new_id(),
            {"member_id": "", "device_id": mine["device_id"], "grant": grant},
            {
                "mpesa_code": code,
                "people": n,
                "seats": [
                    s.strip()
                    for s in seats.split(",")
                    if s.strip()
                ]
            }
        );
        done(f"Let in: {n} on {code}. A manager will see it after we're back.");
    }

    return
        <form
            className="flex flex-col gap-2 rounded-lg border p-3"
            data-testid="let-in"
            onSubmit={lambda (e: any) {  # jac:ignore[W1037]
                e.preventDefault();
                record();
            }}
        >
            <h3 className="font-medium">Let in anyway</h3>
            <p className="text-sm text-muted-foreground">
                Only for someone who shows an M-Pesa message from this cinema.
            </p>
            <label htmlFor="let-mpesa" className="text-sm">M-Pesa code</label>
            <Input
                id="let-mpesa"
                value={mpesa}
                autoComplete="off"
                className="min-h-11"
                onChange={lambda (e: any) {
                    set_mpesa(e.target.value);
                    set_asking(0);
                }}  # jac:ignore[W1037]
            />
            <label htmlFor="let-people" className="text-sm">People</label>
            <Input
                id="let-people"
                value={people}
                inputMode="numeric"
                className="min-h-11"
                onChange={lambda (e: any) { set_people(e.target.value); }}  # jac:ignore[W1037]
            />
            <label htmlFor="let-seats" className="text-sm">
                Seats (optional, comma-separated)
            </label>
            <Input
                id="let-seats"
                value={seats}
                autoComplete="off"
                className="min-h-11"
                onChange={lambda (e: any) { set_seats(e.target.value); }}  # jac:ignore[W1037]
            />
            {problem
                and <p role="alert" className="text-sm text-destructive">{problem}</p>}
            {asking > 0
                and <p role="alert" data-testid="let-in-group" className="text-sm">
                    {f"This code already let {asking} in on this device. Is this person in the same booking? Press Let in again to record them."}
                </p>}
            <Button type="submit" className="min-h-11" data-testid="let-in-record">
                Let in
            </Button>
        </form>;
}

def:pub DoorApp -> JsxElement {
    win: any = window;  # jac:ignore[W1037,W2001]
    slug: str = win.location.pathname.split("/")[2] or "";
    [online, set_online] = useState(bool(win.navigator.onLine));
    [controlled, set_controlled] = useState(
        bool(win.navigator.serviceWorker and win.navigator.serviceWorker.controller)
    );
    [kept, set_kept] = useState("");
    [kept_detail, set_kept_detail] = useState("");
    [persisted, set_persisted] = useState("");
    [db_ok, set_db_ok] = useState("");
    [vector_ok, set_vector_ok] = useState("");
    [held, set_held] = useState(None);
    [name, set_name] = useState("");
    [named, set_named] = useState(True);
    [round, set_round] = useState(None);
    [clock, set_clock] = useState(None);
    [pending, set_pending] = useState(0);
    [chosen, set_chosen] = useState("");
    [code, set_code] = useState("");
    [result, set_result] = useState(None);
    [offered, set_offered] = useState(False);
    [note, set_note] = useState("");
    [busy, set_busy] = useState(False);
    has last: Ref[any] = Ref({"code": "", "at": 0});  # jac:ignore[W1037]

    async def refresh {
        set_held(await readiness());
        set_pending(await count_of("journal"));
    }

    async def run_sync(force: bool) {
        got: any = await sync(slug, force);  # jac:ignore[W1037]
        set_round(got);
        set_online(got["state"] != "offline");
        await refresh();
    }

    async def start {
        _head_links();
        try {
            got: any = await _keep_shell();  # jac:ignore[W1037]
            if got["ok"] {
                set_kept("yes");
                set_kept_detail(f"Version {got['version'][:8]}, {got['count']} files");
            } else {
                set_kept("no");
                set_kept_detail(got["error"] or "Not kept");
            }
        } except Exception as e {
            set_kept("no");
            set_kept_detail(
                "The app's files couldn't be kept (offline on first visit?)"
            );
            console.warn("door shell failed", e);
        }
        set_controlled(
            bool(win.navigator.serviceWorker and win.navigator.serviceWorker.controller)
        );
        try {
            storage: any = win.navigator.storage;  # jac:ignore[W1037]
            lasting: bool = bool(await storage.persist())
                if storage and storage.persist
                else False;
            set_persisted("yes" if lasting else "no");
        } except Exception {
            set_persisted("no");
        }
        try {
            clock_restore(await get_meta("clock"));
            await put_meta("write-test", now_ms());
            set_db_ok("yes" if (await get_meta("write-test")) else "no");
            mine: dict[str, any] = await device();  # jac:ignore[W1037]
            set_named(bool(mine["name"]));
            set_name(mine["name"]);
            await refresh();
        } except Exception as e {
            set_db_ok("no");
            console.warn("door storage failed", e);
        }
        try {
            set_vector_ok(
                "yes"
                    if (await door_hash(VECTOR_SALT, VECTOR_REF)) == VECTOR_HASH
                    else "no"
            );
        } except Exception {
            set_vector_ok("no");
        }
        await run_sync(False);
    }

    def first -> any {  # jac:ignore[W1037]
        start();
        on = lambda {
            set_online(True);
            run_sync(False);
        };
        off = lambda { set_online(False); };
        win.addEventListener("online", on);
        win.addEventListener("offline", off);
        ticking = win.setInterval(  # jac:ignore[W6001]
            lambda {
                set_clock(clock_note());
                put_meta("clock", clock_saved());
            },
            TICK_MS
        );
        syncing = win.setInterval(lambda { run_sync(False); }, SYNC_MS);  # jac:ignore[W6001]
        return lambda {
            win.removeEventListener("online", on);
            win.removeEventListener("offline", off);
            win.clearInterval(ticking);  # jac:ignore[W6001]
            win.clearInterval(syncing);  # jac:ignore[W6001]
        };
    }
    useEffect(first, []);

    pack: any = held["pack"] if held else None;  # jac:ignore[W1037,W1051]
    grant: any = held["grant"] if held else None;  # jac:ignore[W1037,W1051]
    tz: str = pack["cinema"]["timezone"] if pack else "UTC";
    as_of: str = _hm(pack["server_time"], tz) if pack else "";
    grant_left: float = (
        new(win.Date, grant["expires_at"]).getTime() - now_ms()  # jac:ignore[W2001]
    )
        if grant
        else 0;
    ready_all: bool = bool(
        controlled and pack and grant and grant_left > 0 and db_ok == "yes"
    );
    state: any = round["state"] if round else "";  # jac:ignore[W1037,W1051]
    offline: bool = (not online) or state == "offline";

    async def check(text: str, from_camera: bool) {
        found = text.strip();
        if not found or not chosen or busy {
            return;
        }
        stamp: float = win.Date.now();
        seen: any = last.current;  # jac:ignore[W1037]
        if from_camera and seen["code"] == found and stamp - seen["at"] < REPEAT_MS {
            return;
        }
        last.current = {"code": found, "at": stamp};
        set_busy(True);
        set_offered(False);
        mine: dict[str, any] = await device();  # jac:ignore[W1037]
        got: any = await scan_online(  # jac:ignore[W1037]
            slug, found, chosen, {"member_id": "", "device_id": mine["device_id"]}
        );
        set_busy(False);
        if got["source"] == "signin" {
            set_result(
                {
                    "kind": "refuse",
                    "title": "Sign in again",
                    "detail": "Sign in at the back office, then come back. You can keep scanning from this device's list for 15 minutes.",
                    "at": str(stamp)
                }
            );
            return;
        }
        set_online(got["source"] == "online");
        described = shown_answer(got["source"], got["answer"], tz);
        described["at"] = str(stamp);
        set_result(described);
        if got["source"] == "offline" and got["answer"]["code"] == "not_on_list" {
            set_offered(True);
        }
        if win.navigator.vibrate {
            win.navigator.vibrate(80 if described["kind"] == "admit" else [60, 40, 60]);
        }
        await refresh();
    }

    async def save_name(e: any) {  # jac:ignore[W1037]
        e.preventDefault();
        if name.strip() {
            await name_device(name);
            set_named(True);
            await run_sync(True);
        }
    }

    return
        <ThemeProvider surface="backoffice">
            <main
                className="mx-auto flex min-h-svh w-full max-w-md flex-col gap-4 p-4"
                data-testid="door-app"
            >
                <header className="flex items-center justify-between gap-3">
                    <h1 className="text-xl font-semibold">Scanner</h1>
                    <span
                        role="status"
                        data-testid="door-online"
                        data-online={"false" if offline else "true"}
                        className={"rounded-full px-3 py-1 text-sm font-medium "
                            + ("bg-amber-500/20" if offline else "bg-emerald-500/15")}
                    >
                        {"Offline" if offline else "Online"}
                    </span>
                </header>
                {pack
                    and not offline
                    and <Banner note={f"Online · tickets as of {as_of}"}/>}
                {pack
                    and offline
                    and <Banner
                        tone="warn"
                        note={f"Offline: checking against tickets as of {as_of}. Scans upload when we're back."}
                    />}
                {offline
                    and pack
                    and (now_ms() - pack["applied_at"]) > 1800000
                    and <Banner
                        tone="warn"
                        note="Check people not on the list against their M-Pesa message."
                    />}
                {grant
                    and grant_left > 0
                    and grant_left < 1800000
                    and <Banner
                        tone="warn"
                        note="Go online to keep scanning offline: this device's offline time ends soon."
                    />}
                {grant
                    and grant_left <= 0
                    and <Banner
                        tone="bad"
                        note="Offline scanning has ended for this device: use the door list or go online."
                    />}
                {state == "stopped"
                    and <Banner
                        tone="bad"
                        note="This device can no longer scan offline. Your manager can tell you why."
                    />}
                {state == "signin"
                    and <Banner
                        tone="warn"
                        note="Sign in again within 15 minutes to keep scanning."
                    />}
                {clock
                    and clock["wrong"]  # jac:ignore[W1051]
                    and <Banner tone="bad" note="This device's clock is wrong."/>}
                {clock
                    and not clock["wrong"]  # jac:ignore[W1051]
                    and not clock["verified"]  # jac:ignore[W1051]
                    and pack
                    and <Banner
                        tone="warn"
                        note="This device's time isn't verified until it syncs."
                    />}
                {pending > 0
                    and not offline
                    and <Banner note={f"Back online: uploading {pending} scans…"}/>}
                {round
                    and round["exceptions"] > 0  # jac:ignore[W1051]
                    and <Banner
                        tone="warn"
                        note={f"Uploaded. {round[
                            'exceptions'
                        ]} door exceptions for your manager."}  # jac:ignore[W1051]
                    />}
                {pending > 0
                    and offline
                    and <p className="text-sm" data-testid="door-pending">
                        {f"{pending} scans waiting to upload."}
                    </p>}
                {not named
                    and <form
                        className="flex flex-col gap-2 rounded-lg border p-3"
                        onSubmit={save_name}
                        data-testid="door-name"
                    >
                        <label htmlFor="door-name" className="font-medium">
                            Name this device
                        </label>
                        <Input
                            id="door-name"
                            value={name}
                            placeholder="Main door"
                            className="min-h-11"
                            onChange={lambda (e: any) { set_name(e.target.value); }}  # jac:ignore[W1037]
                        />
                        <Button type="submit" className="min-h-11">Save</Button>
                    </form>}
                <section
                    aria-labelledby="ready-title"
                    className="rounded-lg border bg-card p-3"
                >
                    <h2
                        id="ready-title"
                        className="mb-1 font-medium"
                        data-testid="door-ready"
                    >
                        {(
                            f"Ready for offline: {pack['showtimes']} showtimes, {pack[
                                'tickets'
                            ]} tickets, as of {as_of}"
                        )
                            if ready_all
                            else "Not ready for offline yet"}
                    </h2>
                    <ul className="text-sm">
                        <Check
                            label="The app's files are kept on this device"
                            state={kept}
                            detail={kept_detail}
                        />
                        <Check
                            label="This page opened from the scanner's worker"
                            state={"yes" if controlled else ("no" if kept else "")}
                            detail={""
                                if controlled
                                else "Close and reopen the scanner once."}
                        />
                        <Check
                            label="Storage that lasts"
                            state={persisted}
                            detail="Install the app if this says no."
                        />
                        <Check label="Saving and reading on this device" state={db_ok}/>
                        <Check
                            label="Ticket checks agree with the server"
                            state={vector_ok}
                        />
                        <Check
                            label="Today's tickets are on this device"
                            state={"yes" if pack else ("no" if round else "")}
                            detail={""
                                if pack
                                else "Open the scanner online once, signed in, with a shift started."}
                        />
                        <Check
                            label="Offline scanning is allowed"
                            state={"yes"
                                if grant and grant_left > 0
                                else ("no" if round else "")}
                            detail={(round or {}).get("code", "") if round else ""}
                        />
                    </ul>
                </section>
                {pack
                    and <section
                        className="flex flex-col gap-3 rounded-lg border bg-card p-3"
                    >
                        <h2 className="font-medium">Scan</h2>
                        <label htmlFor="door-showtime" className="text-sm">
                            Showtime
                        </label>
                        <select
                            id="door-showtime"
                            data-testid="door-showtime"
                            className="min-h-11 rounded-md border bg-background px-2"
                            value={chosen}
                            onChange={lambda (e: any) { set_chosen(e.target.value); }}  # jac:ignore[W1037]
                        >
                            <option value="">Choose a showtime</option>
                            {[
                                <option
                                    key={s["screening_id"]}
                                    value={s["screening_id"]}
                                >
                                    {f"{s['movie_title']} · {_hm(s['starts_at'], tz)} · {s[
                                        'screen'
                                    ]}"}
                                </option>
                                for s in (held["list"] or [])  # jac:ignore[W1051]
                            ]}
                        </select>
                        <form
                            className="flex gap-2"
                            onSubmit={lambda (e: any) {  # jac:ignore[W1037]
                                e.preventDefault();
                                check(code, False);
                            }}
                        >
                            <label htmlFor="door-code" className="sr-only">
                                Ticket reference
                            </label>
                            <Input
                                id="door-code"
                                value={code}
                                placeholder="Ticket reference"
                                autoComplete="off"
                                className="min-h-11"
                                onChange={lambda (e: any) { set_code(e.target.value); }}  # jac:ignore[W1037]
                            />
                            <Button
                                type="submit"
                                className="min-h-11"
                                data-testid="door-check-code"
                            >
                                Check
                            </Button>
                        </form>
                        <Camera
                            on_code={lambda (c: str) { check(c, True); }}
                            screening_id={chosen}
                        />
                        {result is not None and <ResultCard result={result}/>}
                        {offered
                            and <LetIn
                                screening_id={chosen}
                                grant={grant}
                                done={lambda (words: str) {
                                    set_note(words);
                                    set_offered(False);
                                    refresh();
                                }}
                            />}
                        {note
                            and <p
                                role="status"
                                data-testid="let-in-note"
                                className="text-sm"
                            >
                                {note}
                            </p>}
                    </section>}
            </main>
        </ThemeProvider>;
}
