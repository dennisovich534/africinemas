"""The scanner's talking to the server (plan 17.2b part 3; docs/specs/offline-scanner.md
§6.4, §7.3, §9.2, §11.1).

  - probe(): is the server reachable at all? Only a network error or a timeout (or a
    gateway answer) means "offline" (R5); a 401 or 403 never does.
  - sync(): renew the grant, take the pack or its changes, upload the journal. Each
    step stands alone: a failure leaves what the device holds as it was.
  - scan_online(): redeem_ticket with a scan id, falling back to the offline decision
    under the SAME scan id when the connection is lost (so a lost answer can't count
    twice).

The functions return plain dicts; DoorApp.jac turns them into screens.
"""

import from .doorstore {
    now_ms,
    new_id,
    device,
    get_meta,
    put_meta,
    del_meta,
    save_pack,
    save_changes,
    drop_pack,
    scan_offline,
    journal_pending,
    journal_forget,
    upload_form,
    forget_admissions,
    clock_from_sync
}
import from core.door.grants { door_grant }  # jac:ignore[W2037] authenticated endpoints
import from core.door.pack { door_pack, door_pack_changes }  # jac:ignore[W2037]
import from core.door.uploads { upload_door_scans }  # jac:ignore[W2037]
import from core.booking.redeem_api { redeem_ticket }  # jac:ignore[W2037]

glob PROBE_MS: int = 4000,
     SCAN_MS: int = 4000,
     BATCH: int = 100,
     PROTOCOL: str = "door-upload/1",
     # Answers that stop offline admissions at once (§6.4): the grant is gone.
     STOP_CODES: list[str] = [
         "forbidden",
         "no_shift",
         "grant_revoked",
         "grant_expired",
         "device_revoked",
         "offline_scanning_off"
     ];

async def:pub probe -> bool {
    # Is AfriCinemas reachable? (/healthz, with a timeout.)
    win: any = window;  # jac:ignore[W1037,W2001]
    control: any = new(win.AbortController);  # jac:ignore[W1037]
    timer: any = win.setTimeout(lambda { control.abort(); }, PROBE_MS);  # jac:ignore[W1037,W6001]
    try {
        got: any = await win.fetch(  # jac:ignore[W1037,W6001]
            "/healthz?probe=" + str(win.Date.now()),
            {"signal": control.signal, "cache": "no-store"}
        );
        return got.status == 200;
    } except Exception {
        return False;
    } finally {
        win.clearTimeout(timer);  # jac:ignore[W6001]
    }
}

def _timed(work: any, ms: int) -> any {  # jac:ignore[W1037]
    # `work` (a Promise) or a timeout error, whichever comes first.
    win: any = window;  # jac:ignore[W1037,W2001]
    def waiter(resolve: any, reject: any) {  # jac:ignore[W1037]
        timer: any = win.setTimeout(lambda { reject("timeout"); }, ms);  # jac:ignore[W1037,W6001]
        def done(v: any) {  # jac:ignore[W1037]
            win.clearTimeout(timer);  # jac:ignore[W6001]
            resolve(v);
        }
        def failed(e: any) {  # jac:ignore[W1037]
            win.clearTimeout(timer);  # jac:ignore[W6001]
            reject(e);
        }
        work.then(done, failed);
    }
    return new(win.Promise, waiter);  # jac:ignore[W2001,W6001]
}

def _code_of(answer: any) -> str {  # jac:ignore[W1037]
    if answer and not answer.get("ok", True) {
        return (answer.get("error") or {}).get("code", "");
    }
    return "";
}

async def _lost(e: any) -> bool {  # jac:ignore[W1037]
    # R5: an exception from a call is a lost connection only if the server can't be
    # reached now. A 401 or 403 raises too, but the server answers /healthz.
    console.warn("door call failed", e);
    return not (await probe());
}

async def:pub scan_online(
    slug: str,
    code: str,
    screening_id: str,
    who: dict[str, any]  # jac:ignore[W1037]
) -> dict[str, any] {  # jac:ignore[W1037]
    # §9.1, §9.2: one scan with its id made first. {"source": "online", "answer": the
    # server's} or {"source": "offline", "answer": ours}, or {"source": "signin"} when
    # the server is reachable but wants a sign-in (§6.4: 401).
    scan_id = new_id();
    try {
        got: any = await _timed(  # jac:ignore[W1037]
            redeem_ticket(slug, screening_id, code, scan_id, who["device_id"]),  # jac:ignore[W2037]
            SCAN_MS
        );
        return {"source": "online", "scan_id": scan_id, "answer": got};
    } except Exception as e {
        if not await _lost(e) {
            return {"source": "signin", "scan_id": scan_id, "answer": None};
        }
    }
    grant: any = await get_meta("grant");  # jac:ignore[W1037]
    mine = await scan_offline(
        code, screening_id, scan_id, who["member_id"], who["device_id"], grant
    );
    return {"source": "offline", "scan_id": scan_id, "answer": mine};
}

async def _renew(slug: str, mine: dict[str, any]) -> dict[str, any] {  # jac:ignore[W1037]
    got: any = await door_grant(slug, mine["device_id"], mine["name"]);  # jac:ignore[W1037,W2037]
    if got["ok"] {
        await put_meta("grant", got["grant"]);
    }
    return got;
}

async def _fetch_pack(
    slug: str,
    mine: dict[str, any],  # jac:ignore[W1037]
    grant: dict[str, any]  # jac:ignore[W1037]
) -> dict[str, any] {  # jac:ignore[W1037]
    sent: float = now_ms();
    got: any = await door_pack(slug, mine["device_id"], grant["grant_id"]);  # jac:ignore[W1037,W2037]
    if not got["ok"] {
        return got;
    }
    if got["pack_version"] != "door-pack/1" {
        return {
            "ok": False,
            "error": {"code": "update_required", "message": "Update the scanner."}
        };
    }
    win: any = window;  # jac:ignore[W1037,W2001]
    clock_from_sync(sent, win.Date.now(), got["server_time"]);
    await save_pack(got, now_ms());
    return {"ok": True, "full": True};
}

async def _fetch_changes(
    slug: str,
    mine: dict[str, any]  # jac:ignore[W1037]
) -> dict[str, any] {  # jac:ignore[W1037]
    # Pages of changes until none are left (§7.3). R7: a page for another pack is
    # refused, not applied.
    pages = 0;
    while pages < 50 {
        cursor: any = await get_meta("cursor");  # jac:ignore[W1037]
        pack: any = await get_meta("pack");  # jac:ignore[W1037]
        win: any = window;  # jac:ignore[W1037,W2001]
        sent: float = win.Date.now();
        got: any = await door_pack_changes(slug, mine["device_id"], cursor);  # jac:ignore[W1037,W2037]
        if not got["ok"] {
            return got;
        }
        if got.get("resync") {
            return {"ok": True, "resync": True};
        }
        if not pack or got["pack_id"] != pack["pack_id"] {
            return {"ok": True, "resync": True};
        }
        clock_from_sync(sent, win.Date.now(), got["server_time"]);
        await save_changes(got, now_ms());
        pages += 1;
        if not got["more"] {
            break;
        }
    }
    return {"ok": True, "resync": False};
}

async def:pub upload(slug: str, mine: dict[str, any]) -> dict[str, any] {  # jac:ignore[W1037]
    # §11.1, R2: batches of up to 100, oldest first; an entry is forgotten only after
    # its FINAL answer (recorded, exception or rejected); `retry` stays.
    sent_count = 0;
    exceptions = 0;
    rejected = 0;
    rounds = 0;
    while rounds < 50 {
        pending = await journal_pending(BATCH);
        if not pending {
            break;
        }
        got: any = await upload_door_scans(  # jac:ignore[W1037,W2037]
            slug, mine["device_id"], PROTOCOL, [upload_form(p) for p in pending]
        );
        if not got["ok"] {
            return {
                "ok": False,
                "code": _code_of(got),
                "sent": sent_count,
                "exceptions": exceptions,
                "left": len(pending)
            };
        }
        final: list[str] = [];
        for r in got["results"] {
            if r["answer"] != "retry" {
                final.append(r["scan_id"]);
            }
            if r["answer"] == "exception" {
                exceptions += 1;
            }
            if r["answer"] == "rejected" {
                rejected += 1;
            }
        }
        if not final {
            break;
        }
        await journal_forget(final);
        sent_count += len(final);
        rounds += 1;
        if len(pending) < BATCH {
            break;
        }
    }
    await forget_admissions();
    return {
        "ok": True,
        "code": "",
        "sent": sent_count,
        "exceptions": exceptions,
        "rejected": rejected,
        "left": len(await journal_pending(BATCH))
    };
}

async def:pub sync(slug: str, force_full: bool) -> dict[str, any] {  # jac:ignore[W1037]
    # One round with the server. Returns {"state": "offline" | "signin" | "stopped" |
    # "ok", "code", "uploaded", "exceptions"}. Order: upload what happened offline
    # first (§9.2), then renew, then bring the copy up to date.
    mine: dict[str, any] = await device();  # jac:ignore[W1037]
    if not await probe() {
        return {"state": "offline", "code": "", "uploaded": 0, "exceptions": 0};
    }
    result: dict[str, any] = {  # jac:ignore[W1037]
        "state": "ok",
        "code": "",
        "uploaded": 0,
        "exceptions": 0
    };
    try {
        if await journal_pending(1) {
            up = await upload(slug, mine);
            result["uploaded"] = up["sent"];
            result["exceptions"] = up["exceptions"];
            if not up["ok"] and up["code"] in STOP_CODES {
                await drop_pack();
                return {** result, "state": "stopped", "code": up["code"]};
            }
        }
        if not mine["name"] {
            return {** result, "state": "ok", "code": "unnamed"};
        }
        granted = await _renew(slug, mine);
        if not granted["ok"] {
            code = _code_of(granted);
            if code in STOP_CODES {
                await drop_pack();
                return {** result, "state": "stopped", "code": code};
            }
            return {** result, "state": "ok", "code": code};
        }
        have: any = await get_meta("pack");  # jac:ignore[W1037]
        if not have or force_full or have["grant_id"] != granted["grant"]["grant_id"] {
            fresh = await _fetch_pack(slug, mine, granted["grant"]);
        } else {
            fresh = await _fetch_changes(slug, mine);
            if fresh["ok"] and fresh.get("resync") {
                fresh = await _fetch_pack(slug, mine, granted["grant"]);
            }
        }
        if not fresh["ok"] {
            code = _code_of(fresh);
            if code in STOP_CODES {
                await drop_pack();
                return {** result, "state": "stopped", "code": code};
            }
            if code == "invalid_cursor" {
                await del_meta("cursor");
            }
            return {** result, "code": code};
        }
        # Two hours old: a whole new pack (§7.3), built beside the old one.
        have = await get_meta("pack");
        if have and now_ms() - have["built_at"] > 7200000 {
            await _fetch_pack(slug, mine, granted["grant"]);
        }
    } except Exception as e {
        if await _lost(e) {
            return {** result, "state": "offline"};
        }
        return {** result, "state": "signin", "code": "signin"};
    }
    return result;
}
