"""17.2b part 5: matching let-ins and the Door exceptions list (docs/specs/offline-scanner.md
§10, §11.3, §11.4).

A phone lets people in anyway on an M-Pesa code. The server never takes its word: the
code must be the receipt of a payment at this cinema for this showtime. A match redeems
the booking's tickets (up to its seats, then over-admitted); no match stays pending, and
48 hours after we received it is unmatched. Managers see the exceptions and mark them
handled with a note; an usher can't.
"""

import os;
import from tests.support.served { Served }
import from tests.support.storefront_setup { code_of }
import from tests.support.payment_setup { paying_cinema, hire, paid }

glob CLOCK: str = "AFRICINEMAS_CLOCK_CONTROL",
     PHONE: str = "phone-0001-main",
     PROTOCOL: str = "door-upload/1";

def _door -> tuple[Served, str, list[dict[str, str]], str] {  # jac:ignore[W1037]
    os.environ[CLOCK] = "1";
    (app, nova, screening) = paying_cinema(["usher"]);
    paid(app, screening);
    codes = app.call(
        "owner", "pay_ticket_codes", {"slug": "nova", "screening_id": screening}
    );
    receipts = app.call(
        "owner", "t_receipts", {"slug": "nova", "screening_id": screening}
    );
    assert len(codes) >= 2 and len(receipts) == 1 , (codes, receipts);
    hire(app, "usher", "usher", nova.venue);
    app.call(
        "owner",
        "rd_freeze",
        {"slug": "nova", "screening_id": screening, "minutes": -30}
    );
    return (app, screening, codes, receipts[0][1]);
}

def _close(app: Served) {
    app.call("owner", "rd_unfreeze");
    app.close();
}

def _grant(app: Served) -> dict[str, str] {
    got = app.call("owner", "set_offline_scanning", {"tenant": "nova", "on": True});
    assert got["ok"] , got;
    granted = app.call(
        "usher",
        "door_grant",
        {"tenant": "nova", "device_id": PHONE, "device_name": "Main door"}
    );
    assert granted["ok"] , granted;
    return {
        "grant_id": granted["grant"]["grant_id"],
        "event_at": granted["server_time"]
    };
}

def _let_in(
    app: Served,
    door: dict[str, str],
    screening: str,
    scan_id: str,
    code: str,
    people: int
) -> any {  # jac:ignore[W1037]
    got = app.call(
        "usher",
        "upload_door_scans",
        {
            "tenant": "nova",
            "device_id": PHONE,
            "protocol": PROTOCOL,
            "entries": [
                {
                    "scan_id": scan_id,
                    "seq": 1,
                    "kind": "let_in",
                    "decision": "let_in",
                    "code": "let_in",
                    "grant_id": door["grant_id"],
                    "screening_id": screening,
                    "event_at": door["event_at"],
                    "uncertainty_ms": 1000,
                    "pack_id": "pack-1",
                    "data_age_s": 30,
                    "mpesa_code": code,
                    "people": people,
                    "seats": []
                }
            ]
        }
    );
    assert got["ok"] , got;
    return got["results"][0];
}

def _listed(
    app: Served, who: str = "owner", open_only: bool = True
) -> list[dict[str, any]] {  # jac:ignore[W1037]
    got = app.call(
        who,
        "door_exceptions",
        {"tenant": "nova", "venue_id": "", "open_only": open_only}
    );
    assert got["ok"] , got;
    return got["exceptions"];
}

test "a let-in on the booking's M-Pesa code redeems its tickets, once" {
    (app, screening, codes, receipt) = _door();
    try {
        door = _grant(app);
        first = _let_in(app, door, screening, "scan-0301-aaaa", receipt, 1);
        assert first["outcome"] == "let_in_pending" , first;
        assert app.call("owner", "t_reconcile_door", {"hours_ahead": "0"}) == 1;
        # One of the booking's tickets is now used: the scan says so.
        used = [
            code_of(
                app.call(
                    "usher",
                    "redeem_ticket",
                    {
                        "tenant": "nova",
                        "screening_id": screening,
                        "code": c["reference"],
                        "scan_id": f"scan-04{i:02d}-aaaa",
                        "device_id": PHONE
                    }
                )
            )
                == "already_redeemed" for (i, c) in enumerate(codes)
        ];
        assert used.count(True) == 1 , used;
        # Reconciling again moves nothing; a matched let-in isn't an exception.
        assert app.call("owner", "t_reconcile_door", {"hours_ahead": "0"}) == 0;
        assert _listed(app) == [];
    } finally {
        _close(app);
    }
}

test "more people than the booking has seats are over-admitted" {
    (app, screening, codes, receipt) = _door();
    try {
        door = _grant(app);
        people = len(codes) + 1;
        _let_in(app, door, screening, "scan-0501-aaaa", receipt, people);
        assert app.call("owner", "t_reconcile_door", {"hours_ahead": "0"}) == 1;
        found = _listed(app);
        assert len(found) == 1 and found[0]["kind"] == "over_admitted" , found;
    } finally {
        _close(app);
    }
}

test "a let-in nothing matches is unmatched after 48 hours, and a manager handles it" {
    (app, screening, codes, receipt) = _door();
    try {
        door = _grant(app);
        _let_in(app, door, screening, "scan-0601-aaaa", "ZZ00UNKNOWN", 1);
        # Not yet: a payment may still turn up.
        assert app.call("owner", "t_reconcile_door", {"hours_ahead": "24"}) == 0;
        assert _listed(app) == [];
        assert app.call("owner", "t_reconcile_door", {"hours_ahead": "49"}) == 1;
        found = _listed(app);
        assert len(found) == 1 and found[0]["kind"] == "unmatched_let_in" , found;
        assert found[0]["mpesa_code"] == "ZZ00UNKNOWN" , found;
        # An usher can't see or handle them.
        assert code_of(
            app.call(
                "usher",
                "door_exceptions",
                {"tenant": "nova", "venue_id": "", "open_only": True}
            )
        )
            == "forbidden";
        bad = app.call(
            "usher",
            "handle_door_exception",
            {"tenant": "nova", "exception_id": found[0]["id"], "note": "ok"}
        );
        assert code_of(bad) == "forbidden" , bad;
        # A note is needed; then it's handled and leaves the open list.
        blank = app.call(
            "owner",
            "handle_door_exception",
            {"tenant": "nova", "exception_id": found[0]["id"], "note": "  "}
        );
        assert code_of(blank) == "invalid_note" , blank;
        done = app.call(
            "owner",
            "handle_door_exception",
            {
                "tenant": "nova",
                "exception_id": found[0]["id"],
                "note": "Paid cash, checked"
            }
        );
        assert done["ok"] , done;
        assert _listed(app) == [];
        everything = _listed(app, "owner", False);
        assert len(everything) == 1
            and everything[0]["handled_note"] == "Paid cash, checked";
    } finally {
        _close(app);
    }
}

test "door journal records are deleted a year after we received them" {
    (app, screening, _, receipt) = _door();
    try {
        door = _grant(app);
        _let_in(app, door, screening, "scan-0901-aaaa", receipt, 1);
        early = app.call("owner", "t_retention", {"days_ahead": "300"});
        assert early["door_scans"] == 0 , early;
        late = app.call("owner", "t_retention", {"days_ahead": "366"});
        assert late["door_scans"] == 1 , late;
        assert app.call("owner", "t_retention", {"days_ahead": "400"})["door_scans"]
            == 0;
        assert _listed(app, "owner", False) == [];
    } finally {
        _close(app);
    }
}

test "managers see the scanning phones and stop one; the usher can't" {
    (app, screening, _, _) = _door();
    try {
        _grant(app);
        got = app.call("owner", "door_devices", {"tenant": "nova"});
        assert got["ok"] and got["offline_scanning"] , got;
        assert [d["device_id"] for d in got["devices"]] == [PHONE] , got;
        assert not got["devices"][0]["revoked"];
        # An usher can't see or stop phones.
        denied = app.call("usher", "door_devices", {"tenant": "nova"});
        assert not denied["ok"] , denied;
        stopped = app.call(
            "owner", "revoke_door_device", {"tenant": "nova", "device_id": PHONE}
        );
        assert stopped["ok"] , stopped;
        again = app.call("owner", "door_devices", {"tenant": "nova"});
        assert again["devices"][0]["revoked"] , again;
    } finally {
        _close(app);
    }
}
