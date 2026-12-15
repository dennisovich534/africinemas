"""The scanner's copy on the device (plan 17.2b part 3; docs/specs/offline-scanner.md §7-§9).

Everything here runs in the browser, without the server:
  - the IndexedDB database `africinemas-door` (§8.1): the device, the grant, the door
    pack (showtimes and tickets by hash), the admissions made here, and the journal;
  - the pure offline decision (§9.4), in the order the online code checks;
  - one atomic transaction per offline scan (R9), and per page of changes (R8);
  - the clock offset (§7.6).

Nothing in it knows about screens; DoorApp.jac and doorsync.jac use it.
"""

glob DB_NAME: str = "africinemas-door",
     DB_VERSION: int = 2,
     TRIAL: str = "trial",
     META: str = "meta",
     SHOWTIMES: str = "showtimes",
     TICKETS: str = "tickets",
     ADMISSIONS: str = "admissions",
     JOURNAL: str = "journal",
     POLICY: str = "door-policy/1",
     # §7.2's test vector: a device whose hashing agrees with the server's gets this.
     VECTOR_SALT: str = "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8",
     VECTOR_REF: str = "7K2M9QXR4HJNP3WD",
     VECTOR_HASH: str = "4e73291af7471910ef674eb1656b2a4d644badae5e333a879ddefdd028cfd08c",
     ALPHABET: str = "23456789ABCDEFGHJKLMNPQRSTUVWXYZ",
     CLOCK_WRONG_MS: int = 300000;

# The one open database, and the clock the device keeps between syncs (§7.6).
glob _held: dict[str, any] = {},  # jac:ignore[W1037]
     _clock: dict[str, any] = {  # jac:ignore[W1037]
         "offset_ms": 0,
         "uncertainty_ms": 0,
         "verified": False,
         "wall": 0,
         "mono": 0
     };

def:pub normalize(code: str) -> str {
    # The 16-character reference a QR ("TKT1.<ref>.<sig>") or typed code names; "" if
    # it doesn't name one (§7.2, R6).
    text = code.strip();
    if text.startswith("TKT1.") {
        parts = text.split(".");
        text = parts[1] if len(parts) == 3 else "";
    }
    found = text.upper().replace("-", "").replace(" ", "");
    if len(found) != 16 {
        return "";
    }
    for ch in found {
        if ch not in ALPHABET {
            return "";
        }
    }
    return found;
}

async def:pub door_hash(salt: str, reference: str) -> str {
    # §7.2: lowercase hex SHA-256 of "door1|<salt>|<reference>".
    win: any = window;  # jac:ignore[W1037,W2001]
    data: any = new(win.TextEncoder).encode(f"door1|{salt}|{reference}");  # jac:ignore[W1037]
    digest: any = await win.crypto.subtle.digest("SHA-256", data);  # jac:ignore[W1037]
    out: list[str] = [];
    for b in win.Array.from(new(win.Uint8Array, digest)) {  # jac:ignore[W6001,W6002] client-only bytes to hex
        out.append(b.toString(16).padStart(2, "0"));  # jac:ignore[W6002]
    }
    return "".join(out);
}

def:pub new_id -> str {
    # A random UUID, for scan ids and the device's id.
    win: any = window;  # jac:ignore[W1037,W2001]
    return win.crypto.randomUUID();
}

# ---- the clock (§7.6) --------------------------------------------------------------

def:pub now_ms -> float {
    # The device's best estimate of the server's time, in milliseconds.
    win: any = window;  # jac:ignore[W1037,W2001]
    return win.Date.now() + _clock["offset_ms"];
}

def:pub now_iso -> str {
    win: any = window;  # jac:ignore[W1037,W2001]
    return new(win.Date, now_ms()).toISOString();  # jac:ignore[W2001]
}

def:pub clock_note -> dict[str, any] {  # jac:ignore[W1037]
    # Called on every tick: has the device's clock jumped (against performance.now())?
    # If so its time is unverified until the next sync.
    win: any = window;  # jac:ignore[W1037,W2001]
    wall: float = win.Date.now();
    mono: float = win.performance.now();
    if _clock["wall"]
        and abs((wall - _clock["wall"]) - (mono - _clock["mono"])) > 5000 {
        _clock["verified"] = False;
    }
    _clock["wall"] = wall;
    _clock["mono"] = mono;
    return {
        "offset_ms": _clock["offset_ms"],
        "uncertainty_ms": _clock["uncertainty_ms"],
        "verified": _clock["verified"],
        "wrong": abs(_clock["offset_ms"]) > CLOCK_WRONG_MS
    };
}

def:pub clock_from_sync(sent_ms: float, received_ms: float, server_iso: str) {
    # offset = server_time - (sent + received) / 2; uncertainty = round trip / 2.
    win: any = window;  # jac:ignore[W1037,W2001]
    server: float = new(win.Date, server_iso).getTime();  # jac:ignore[W2001]
    _clock["offset_ms"] = server - (sent_ms + received_ms) / 2;
    _clock["uncertainty_ms"] = abs(received_ms - sent_ms) / 2;
    _clock["verified"] = True;
    _clock["wall"] = win.Date.now();
    _clock["mono"] = win.performance.now();
}

def:pub clock_restore(saved: any) {  # jac:ignore[W1037]
    # After a restart: the last offset, unverified (the clock may have moved).
    if saved {
        _clock["offset_ms"] = saved["offset_ms"];
        _clock["uncertainty_ms"] = saved["uncertainty_ms"];
    }
    _clock["verified"] = False;
}

def:pub clock_saved -> dict[str, any] {  # jac:ignore[W1037]
    return {
        "offset_ms": _clock["offset_ms"],
        "uncertainty_ms": _clock["uncertainty_ms"]
    };
}

# ---- IndexedDB ---------------------------------------------------------------------

def:pub req(request: any) -> any {  # jac:ignore[W1037]
    # An IndexedDB request as a Promise.
    win: any = window;  # jac:ignore[W1037,W2001]
    def waiter(resolve: any, reject: any) {  # jac:ignore[W1037]
        request.onsuccess = lambda { resolve(request.result); };
        request.onerror = lambda { reject(request.error); };
    }
    return new(win.Promise, waiter);  # jac:ignore[W2001,W6001] IndexedDB has no async API
}

def:pub finished(tx: any) -> any {  # jac:ignore[W1037]
    # A transaction's end as a Promise: resolves only when it has committed.
    win: any = window;  # jac:ignore[W1037,W2001]
    def waiter(resolve: any, reject: any) {  # jac:ignore[W1037]
        tx.oncomplete = lambda { resolve(True); };
        tx.onerror = lambda { reject(tx.error); };
        tx.onabort = lambda { reject(tx.error); };
    }
    return new(win.Promise, waiter);  # jac:ignore[W2001,W6001]
}

def _upgrade(db: any, old: int) {  # jac:ignore[W1037]
    # Forward-only migrations (§13). Version 1 had only the trial store.
    if not db.objectStoreNames.contains(TRIAL) {
        db.createObjectStore(TRIAL);
    }
    if old < 2 {
        db.createObjectStore(META);
        db.createObjectStore(SHOWTIMES, {"keyPath": "screening_id"});
        tickets: any = db.createObjectStore(TICKETS, {"keyPath": "tid"});  # jac:ignore[W1037]
        tickets.createIndex("h", "h", {"unique": False});
        db.createObjectStore(ADMISSIONS, {"keyPath": "tid"});
        journal: any = db.createObjectStore(  # jac:ignore[W1037]
            JOURNAL, {"keyPath": "seq", "autoIncrement": True}
        );
        journal.createIndex("scan_id", "scan_id", {"unique": True});
    }
}

def:pub db -> any {  # jac:ignore[W1037]
    # The scanner's IndexedDB, opened once (a Promise).
    if _held.get("promise") {  # jac:ignore[W1037]
        return _held["promise"];
    }
    win: any = window;  # jac:ignore[W1037,W2001]
    def opener(resolve: any, reject: any) {  # jac:ignore[W1037]
        asked: any = win.indexedDB.open(DB_NAME, DB_VERSION);  # jac:ignore[W1037]
        def upgrade(e: any) {  # jac:ignore[W1037]
            _upgrade(asked.result, e.oldVersion);
        }
        asked.onupgradeneeded = upgrade;
        asked.onsuccess = lambda { resolve(asked.result); };
        asked.onerror = lambda { reject(asked.error); };
    }
    _held["promise"] = new(win.Promise, opener);  # jac:ignore[W2001,W6001]
    return _held["promise"];
}

async def:pub get_meta(key: str) -> any {  # jac:ignore[W1037]
    d: any = await db();  # jac:ignore[W1037]
    return await req(d.transaction(META, "readonly").objectStore(META).get(key));
}

async def:pub put_meta(key: str, value: any) {  # jac:ignore[W1037]
    d: any = await db();  # jac:ignore[W1037]
    tx: any = d.transaction(META, "readwrite");  # jac:ignore[W1037]
    tx.objectStore(META).put(value, key);
    await finished(tx);
}

async def:pub del_meta(key: str) {
    d: any = await db();  # jac:ignore[W1037]
    tx: any = d.transaction(META, "readwrite");  # jac:ignore[W1037]
    tx.objectStore(META).delete(key);
    await finished(tx);
}

async def:pub count_of(store: str) -> int {
    d: any = await db();  # jac:ignore[W1037]
    return await req(d.transaction(store, "readonly").objectStore(store).count());
}

async def:pub device -> dict[str, any] {  # jac:ignore[W1037]
    # This device: made on first use (§14.3); a cleared browser makes a new one.
    found: any = await get_meta("device");  # jac:ignore[W1037]
    if found {
        return found;
    }
    made: dict[str, any] = {"device_id": new_id(), "name": ""};  # jac:ignore[W1037]
    await put_meta("device", made);
    return made;
}

async def:pub name_device(name: str) {
    mine: dict[str, any] = await device();  # jac:ignore[W1037]
    mine["name"] = name.strip()[:40];
    await put_meta("device", mine);
}

# ---- applying the pack and its changes (§7.3, R8) ----------------------------------

async def:pub save_pack(pack: dict[str, any], applied_ms: float) {  # jac:ignore[W1037]
    # A whole pack replaces the old one in ONE transaction. Admissions and the journal
    # aren't touched: they're keyed by tid, not by the salt (§7.4).
    d: any = await db();  # jac:ignore[W1037]
    tx: any = d.transaction([META, SHOWTIMES, TICKETS], "readwrite");  # jac:ignore[W1037]
    tx.objectStore(SHOWTIMES).clear();
    tx.objectStore(TICKETS).clear();
    for s in pack["showtimes"] {
        tx.objectStore(SHOWTIMES).put(s);
    }
    for t in pack["tickets"] {
        tx.objectStore(TICKETS).put(t);
    }
    tx.objectStore(META).put(
        {
            "pack_id": pack["pack_id"],
            "grant_id": pack["grant_id"],
            "salt": pack["salt"],
            "cinema": pack["cinema"],
            "tickets": len(pack["tickets"]),
            "showtimes": len(pack["showtimes"]),
            "server_time": pack["server_time"],
            "applied_at": applied_ms,
            "built_at": applied_ms
        },
        "pack"
    );
    tx.objectStore(META).put(pack["cursor"], "cursor");
    await finished(tx);
}

async def:pub save_changes(
    changes: dict[str, any],  # jac:ignore[W1037]
    applied_ms: float  # jac:ignore[W1037]
) {
    # A page of changes and the new cursor in ONE transaction (R8). A record applies
    # only if its version is higher than the one held, so applying twice is harmless.
    d: any = await db();  # jac:ignore[W1037]
    tx: any = d.transaction([META, SHOWTIMES, TICKETS], "readwrite");  # jac:ignore[W1037]
    shows: any = tx.objectStore(SHOWTIMES);  # jac:ignore[W1037]
    tickets: any = tx.objectStore(TICKETS);  # jac:ignore[W1037]
    for s in changes["showtimes"] {
        if s.get("removed") {
            shows.delete(s["screening_id"]);
        } else {
            have: any = await req(shows.get(s["screening_id"]));  # jac:ignore[W1037]
            if not have or s["version"] >= have["version"] {
                shows.put(s);
            }
        }
    }
    for t in changes["tickets"] {
        if t.get("removed") {
            tickets.delete(t["tid"]);
        } else {
            have: any = await req(tickets.get(t["tid"]));  # jac:ignore[W1037]
            if not have or t["version"] > have["version"] {
                tickets.put(t);
            }
        }
    }
    meta: any = tx.objectStore(META);  # jac:ignore[W1037]
    pack: any = await req(meta.get("pack"));  # jac:ignore[W1037]
    if pack {
        pack["cinema"] = changes["cinema"];
        pack["applied_at"] = applied_ms;
        pack["server_time"] = changes["server_time"];
        pack["tickets"] = await req(tickets.count());
        pack["showtimes"] = await req(shows.count());
        meta.put(pack, "pack");
    }
    meta.put(changes["cursor"], "cursor");
    await finished(tx);
}

async def:pub drop_pack {
    # Revoked, expired or signed out (§6.3, §14.4): the copy and the grant go; the
    # admissions and the journal stay until they're uploaded.
    d: any = await db();  # jac:ignore[W1037]
    tx: any = d.transaction([META, SHOWTIMES, TICKETS], "readwrite");  # jac:ignore[W1037]
    tx.objectStore(SHOWTIMES).clear();
    tx.objectStore(TICKETS).clear();
    for key in ["pack", "cursor", "grant"] {
        tx.objectStore(META).delete(key);
    }
    await finished(tx);
}

# ---- the offline decision (§9.4) ---------------------------------------------------

def:pub kind_of(code: str) -> str {
    # What was scanned: a snack code, a ticket code (or typed reference), or neither.
    text = code.strip();
    if text.startswith("SNK1.") {
        return "snack";
    }
    return "ticket" if normalize(text) else "invalid";
}

def _hm(iso: str, tz: str) -> str {
    # "19:12" in the cinema's time zone.
    win: any = window;  # jac:ignore[W1037,W2001]
    return new(win.Date, iso).toLocaleTimeString(  # jac:ignore[W2001]
        "en-GB", {"hour": "2-digit", "minute": "2-digit", "timeZone": tz}
    );
}

def:pub decide(
    code: str,
    screening_id: str,
    found: any,  # jac:ignore[W1037]
    admitted: any,  # jac:ignore[W1037]
    ctx: dict[str, any]  # jac:ignore[W1037]
) -> dict[str, any] {  # jac:ignore[W1037]
    # §9.4 in its order. `found` is the pack's ticket for the code's hash (or None),
    # `admitted` this device's own admission of it (or None), `shows` the pack's
    # showtimes by id. `ctx` has shows, grant, cinema, at_ms and as_of. Returns
    # {"admit": bool, "code", "words", "ticket"?}.
    win: any = window;  # jac:ignore[W1037,W2001]
    shows: dict[str, any] = ctx["shows"];  # jac:ignore[W1037]
    grant: any = ctx["grant"];  # jac:ignore[W1037]
    cinema: dict[str, any] = ctx["cinema"];  # jac:ignore[W1037]
    at_ms: float = ctx["at_ms"];
    as_of: str = ctx["as_of"];
    tz: str = cinema.get("timezone", "UTC");
    kind = kind_of(code);
    if kind == "snack" {
        return {
            "admit": False,
            "code": "snack_code",
            "words": "This is a snack pickup code. It's collected at the snack counter."
        };
    }
    if kind == "invalid" {
        return {
            "admit": False,
            "code": "invalid_code",
            "words": "This isn't a ticket code from this cinema."
        };
    }
    here: any = shows.get(screening_id);  # jac:ignore[W1037]
    if not grant
        or here is None
        or here["venue_id"] not in grant["venue_ids"]
        or new(win.Date, grant["expires_at"]).getTime() <= at_ms {  # jac:ignore[W2001]
        return {
            "admit": False,
            "code": "offline_not_allowed",
            "words": "Offline scanning has ended for this device: use the door list or go online."
        };
    }
    if not found {
        return {
            "admit": False,
            "code": "not_on_list",
            "words": f"Not on this device's list (tickets as of {as_of})."
        };
    }
    if found["screening_id"] != screening_id {
        other: any = shows.get(found["screening_id"]);  # jac:ignore[W1037]
        if other is not None {
            return {
                "admit": False,
                "code": "wrong_showtime",
                "words": f"This ticket is for {other['movie_title']} at {_hm(
                    other['starts_at'], tz
                )}."
            };
        }
        return {
            "admit": False,
            "code": "not_on_list",
            "words": f"Not on this device's list (tickets as of {as_of})."
        };
    }
    if here["state"] != "published" and here["state"] != "sales_closed" {
        return {
            "admit": False,
            "code": "showtime_closed",
            "words": "This showtime was cancelled or isn't open."
        };
    }
    opens: float = new(win.Date, here["starts_at"]).getTime()  # jac:ignore[W2001]
        - cinema.get("doors_open_minutes", 45) * 60000;
    if at_ms < opens {
        return {
            "admit": False,
            "code": "too_early",
            "words": f"Doors open at {_hm(new(win.Date, opens).toISOString(), tz)}."  # jac:ignore[W2001]
        };
    }
    if at_ms >= new(win.Date, here["ends_at"]).getTime() {  # jac:ignore[W2001]
        return {
            "admit": False,
            "code": "showtime_over",
            "words": "This showtime is over."
        };
    }
    if found["status"] == "voided" {
        return {
            "admit": False,
            "code": "ticket_voided",
            "words": "This ticket was cancelled."
        };
    }
    if found["status"] == "refunded" {
        return {
            "admit": False,
            "code": "ticket_refunded",
            "words": "This ticket was refunded."
        };
    }
    if found["status"] == "used" {
        where = f" at {found['used_where']}" if found.get("used_where") else "";
        return {
            "admit": False,
            "code": "already_redeemed",
            "words": f"Already used at {_hm(found['used_at'], tz)}{where}."
        };
    }
    if admitted {
        return {
            "admit": False,
            "code": "already_redeemed",
            "words": f"Already used at {_hm(admitted['at'], tz)}, on this device."
        };
    }
    return {
        "admit": True,
        "code": "admit",
        "words": f"Seat {found['seat']} · {found['ticket_name']} · {found.get(
            'format', '2D'
        )}"
            + (" · Hand over 3D glasses" if found.get("glasses") else ""),
        "ticket": found
    };
}

async def:pub scan_offline(
    code: str,
    screening_id: str,
    scan_id: str,
    member_id: str,
    device_id: str,
    grant: any  # jac:ignore[W1037]
) -> dict[str, any] {  # jac:ignore[W1037]
    # One offline scan, atomically (R9): in ONE readwrite transaction, look the ticket
    # up, check this device's admissions, decide, write the admission if admitting, and
    # write the journal entry. The caller shows ✓ only after this returns. A repeat of a
    # scan_id returns its first decision (the journal holds one entry per scan id).
    d: any = await db();  # jac:ignore[W1037]
    pack: any = await get_meta("pack");  # jac:ignore[W1037]
    cinema: dict[str, any] = pack["cinema"] if pack else {};  # jac:ignore[W1037]
    reference = normalize(code);
    h = await door_hash(pack["salt"], reference) if (pack and reference) else "";
    tx: any = d.transaction(  # jac:ignore[W1037]
        [SHOWTIMES, TICKETS, ADMISSIONS, JOURNAL], "readwrite"
    );
    earlier: any = await req(tx.objectStore(JOURNAL).index("scan_id").get(scan_id));  # jac:ignore[W1037]
    if earlier {
        await finished(tx);
        return earlier["answer"];
    }
    rows: any = await req(tx.objectStore(SHOWTIMES).getAll());  # jac:ignore[W1037]
    shows: dict[str, any] = {};  # jac:ignore[W1037]
    for s in rows {
        shows[s["screening_id"]] = s;
    }
    found: any = None;  # jac:ignore[W1037]
    if h {
        found = await req(tx.objectStore(TICKETS).index("h").get(h));
    }
    admitted: any = None;  # jac:ignore[W1037]
    if found {
        admitted = await req(tx.objectStore(ADMISSIONS).get(found["tid"]));
    }
    at: float = now_ms();
    answer = decide(
        code,
        screening_id,
        found,
        admitted,
        {
            "shows": shows,
            "grant": grant,
            "cinema": cinema,
            "at_ms": at,
            "as_of": _hm(pack["server_time"], cinema.get("timezone", "UTC"))
                if pack
                else ""
        }
    );
    stamp = now_iso();
    if answer["admit"] {
        tx.objectStore(ADMISSIONS).put(
            {"tid": found["tid"], "at": stamp, "scan_id": scan_id}
        );
    }
    tx.objectStore(JOURNAL).add(
        {
            "scan_id": scan_id,
            "kind": "scan",
            "decision": "admit" if answer["admit"] else "refuse",
            "code": answer["code"],
            "grant_id": grant["grant_id"] if grant else "",
            "member_id": member_id,
            "device_id": device_id,
            "screening_id": screening_id,
            "reference": code.strip(),
            "event_at": stamp,
            "uncertainty_ms": int(_clock["uncertainty_ms"]),
            "pack_id": pack["pack_id"] if pack else "",
            "data_age_s": int((at - pack["applied_at"]) / 1000) if pack else 0,
            "answer": {
                "admit": answer["admit"],
                "code": answer["code"],
                "words": answer["words"]
            },
            "outcome": ""
        }
    );
    await finished(tx);
    return answer;
}

async def:pub let_in_anyway(
    screening_id: str,
    scan_id: str,
    who: dict[str, any],  # jac:ignore[W1037]
    paid: dict[str, any]  # jac:ignore[W1037]
) -> dict[str, any] {  # jac:ignore[W1037]
    # §10: a person not on the list, with an M-Pesa message. Journalled as its own
    # kind of event and reconciled by the server. Returns how many people this M-Pesa
    # code has already let in on this device (so the caller can ask about a group).
    # `who` has member_id, device_id, grant; `paid` has mpesa_code, people, seats.
    d: any = await db();  # jac:ignore[W1037]
    pack: any = await get_meta("pack");  # jac:ignore[W1037]
    grant: any = who["grant"];  # jac:ignore[W1037]
    code = paid["mpesa_code"].strip().upper();
    tx: any = d.transaction([JOURNAL], "readwrite");  # jac:ignore[W1037]
    everything: any = await req(tx.objectStore(JOURNAL).getAll());  # jac:ignore[W1037]
    before = 0;
    for e in everything {
        if e["kind"] == "let_in" and e.get("mpesa_code") == code {
            before += e["people"];
        }
    }
    tx.objectStore(JOURNAL).add(
        {
            "scan_id": scan_id,
            "kind": "let_in",
            "decision": "let_in",
            "code": "let_in",
            "grant_id": grant["grant_id"] if grant else "",
            "member_id": who["member_id"],
            "device_id": who["device_id"],
            "screening_id": screening_id,
            "mpesa_code": code,
            "people": paid["people"],
            "seats": paid["seats"],
            "event_at": now_iso(),
            "uncertainty_ms": int(_clock["uncertainty_ms"]),
            "pack_id": pack["pack_id"] if pack else "",
            "data_age_s": int((now_ms() - pack["applied_at"]) / 1000) if pack else 0,
            "answer": {"admit": True, "code": "let_in", "words": "Let in."},
            "outcome": ""
        }
    );
    await finished(tx);
    return {"already": before};
}

async def:pub earlier_let_ins(mpesa_code: str) -> int {
    # People already let in on this M-Pesa code on this device (§10's group question).
    d: any = await db();  # jac:ignore[W1037]
    everything: any = await req(  # jac:ignore[W1037]
        d.transaction(JOURNAL, "readonly").objectStore(JOURNAL).getAll()
    );  # jac:ignore[W1037]
    code = mpesa_code.strip().upper();
    total = 0;
    for e in everything {
        if e["kind"] == "let_in" and e.get("mpesa_code") == code {
            total += e["people"];
        }
    }
    return total;
}

# ---- the journal (§8.2, R2) ---------------------------------------------------------

async def:pub journal_pending(limit: int) -> list[any] {  # jac:ignore[W1037]
    d: any = await db();  # jac:ignore[W1037]
    everything: any = await req(  # jac:ignore[W1037]
        d.transaction(JOURNAL, "readonly").objectStore(JOURNAL).getAll(None, limit)
    );  # jac:ignore[W1037]
    return list(everything);
}

async def:pub journal_forget(scan_ids: list[str]) {
    # R2: an entry goes only after a FINAL answer for it.
    d: any = await db();  # jac:ignore[W1037]
    tx: any = d.transaction(JOURNAL, "readwrite");  # jac:ignore[W1037]
    index: any = tx.objectStore(JOURNAL).index("scan_id");  # jac:ignore[W1037]
    for sid in scan_ids {
        found: any = await req(index.getKey(sid));  # jac:ignore[W1037]
        if found is not None {
            tx.objectStore(JOURNAL).delete(found);
        }
    }
    await finished(tx);
}

def:pub upload_form(item: dict[str, any]) -> dict[str, any] {  # jac:ignore[W1037]
    # The entry as door-upload/1 takes it (§11.1): without the device's own answer.
    sent = dict(item);
    sent.pop("answer", None);
    sent.pop("outcome", None);
    sent.pop("member_id", None);
    sent.pop("device_id", None);
    return sent;
}

async def:pub forget_admissions {
    # §8.1: an admission is kept until the server has acknowledged it AND the showtime
    # has ended. Called after an upload with the journal empty.
    d: any = await db();  # jac:ignore[W1037]
    if await count_of(JOURNAL) > 0 {
        return;
    }
    tx: any = d.transaction([SHOWTIMES, TICKETS, ADMISSIONS], "readwrite");  # jac:ignore[W1037]
    held: any = await req(tx.objectStore(ADMISSIONS).getAll());  # jac:ignore[W1037]
    for a in held {
        tick: any = await req(tx.objectStore(TICKETS).get(a["tid"]));  # jac:ignore[W1037]
        gone = tick is None;
        if not gone {
            show: any = await req(tx.objectStore(SHOWTIMES).get(tick["screening_id"]));  # jac:ignore[W1037]
            gone = show is None;
        }
        if gone {
            tx.objectStore(ADMISSIONS).delete(a["tid"]);
        }
    }
    await finished(tx);
}

# ---- readiness (§14.1) -----------------------------------------------------------

async def:pub readiness -> dict[str, any] {  # jac:ignore[W1037]
    # What the device holds, for the "Ready for offline" screen.
    pack: any = await get_meta("pack");  # jac:ignore[W1037]
    grant: any = await get_meta("grant");  # jac:ignore[W1037]
    return {
        "pack": pack,
        "grant": grant,
        "pending": await count_of(JOURNAL),
        "list": await req(
            (await db()).transaction(SHOWTIMES, "readonly").objectStore(
                SHOWTIMES
            ).getAll()  # jac:ignore[W1037]
        )
    };
}
