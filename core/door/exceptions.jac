"""Door exceptions: matching let-ins, and the managers' list (plan 17.2b part 5;
docs/specs/offline-scanner.md §10, §11.3, §11.4).

A let-in is someone the phone let in anyway, on the M-Pesa code of their message. The
phone's word is never enough (§11.3): the code must match a payment at THIS cinema (the
receipt claimed once, RECEIPTS), for THIS showtime. Then, up to the booking's seat count,
its tickets are redeemed (at the let-in's time, flagged offline); beyond it the people are
over-admitted; and if the payment went to a refund task, a manager chooses between
keeping the money as the admission and refunding it.

- reconcile_let_ins(): tries every let-in still pending (a late payment may have turned
  up); one with no payment 48 hours after we received it is unmatched. Scheduled.
- door_exceptions(tenant, venue_id, open_only): the list (§11.4), for staff who can
  invalidate tickets (owners, general managers, box office managers).
- handle_door_exception(tenant, exception_id, note): marks one handled, with a note,
  audited as door_exception.handled.
"""

import from jaclang { JacRuntime as Jac }
import from datetime { datetime, timedelta }
import from core.clock { now }
import from core.claims { claim, holder, claims_in }
import from core.authz.context { scoped }
import from core.catalog.answers { Refused, NotFound, answer }
import from core.catalog.venues { screenings_of_cinema, find_screening }
import from core.booking.models { Order, Ticket }
import from core.booking.redeem_api { USED, staff_name }
import from core.payments.models { PaymentIntent, RefundTask }
import from core.payments.settlement { RECEIPTS, order_of }
import from core.tenancy.models { Tenant }
import from core.tenancy.registry { SLUG_NAMESPACE }
import from core.tenancy.open_cinema { tenant_by_id }
import from core.tenancy.principal { node_id, act_as, restore, commit_now }
import from core.audit.log { audited }
import from core.platform.jobs { ran }
import from core.door.journal {
    DoorScan,
    DONE,
    LET_IN_PENDING,
    LET_IN_MATCHED,
    OVER_ADMITTED,
    LET_IN_REFUND,
    UNMATCHED,
    LISTED,
    settle
}

glob SEE: str = "tickets.invalidate",
     UNMATCHED_AFTER_HOURS: int = 48,
     RECONCILE_SECONDS: int = 600,
     EXCEPTIONS_MAX: int = 200,
     NAMES: dict[str, str] = {
         "double_entry": "Double entry",
         "admitted_after_refund": "Admitted after refund",
         "admitted_after_revocation": "Admitted after revocation",
         "over_admitted": "Over-admitted",
         "let_in_refund_pending": "Let in, refund pending",
         "unmatched_let_in": "Unmatched let-in"
     };

def _intent_of(cinema: Tenant, mpesa_code: str) -> PaymentIntent | None {
    # The cinema's payment that M-Pesa receipt belongs to; another cinema's, or a bill's
    # (a claim like "bill|..."), reads as none.
    held = holder(RECEIPTS, mpesa_code);
    if held is None or held.startswith("bill|") {
        return None;
    }
    me = node_id(root);
    act_as(cinema.principal_root_id);
    try {
        found: any = jobj(held);  # jac:ignore[W1037]
    } except Exception {
        found = None;
    } finally {
        restore(me);
    }
    if not isinstance(found, PaymentIntent) or found.tenant_id != node_id(cinema) {
        return None;
    }
    return found as PaymentIntent;
}

def _tickets_of(cinema: Tenant, order: Order) -> list[Ticket] {
    me = node_id(root);
    act_as(cinema.principal_root_id);
    try {
        found = list([order-->[?:Ticket]]);
    } finally {
        restore(me);
    }
    return sorted(found, key=lambda (t: Ticket) -> str { return t.seat_label; });
}

def _refund_open(intent: PaymentIntent) -> bool {
    return any([task.status == "open" for task in [intent-->[?:RefundTask]]]);
}

def _admit(scan: DoorScan, ticket: Ticket, how: int) -> bool {
    # Redeems one of the booking's tickets for this let-in, through the same claim as
    # a scan (so another scan of it afterwards is already used). False if it's gone.
    mine = f"{scan.member_id}|{scan.event_at}|{scan.scan_id}-{how}";
    won = claim(USED, node_id(ticket), mine);
    if won != mine and won.rpartition("|")[2] != f"{scan.scan_id}-{how}" {
        return False;
    }
    ticket.status = "used";
    ticket.used_at = scan.event_at;
    ticket.used_by = scan.member_id;
    ticket.used_offline = True;
    ticket.used_scan_id = scan.scan_id;
    ticket.version += 1;
    ticket.changed_at = now().isoformat();
    return True;
}

def match_let_in(cinema: Tenant, scan: DoorScan) -> str {
    # §11.3 for one pending let-in: its new outcome, or "" if no payment matches yet.
    # Settles the record (and redeems tickets), but doesn't commit.
    intent = _intent_of(cinema, scan.mpesa_code);
    if intent is None or intent.receipt != scan.mpesa_code {
        return "";
    }
    order = order_of(cinema, intent);
    if order is None or order.screening_id != scan.screening_id {
        return "";
    }
    if order.status != "confirmed" or _refund_open(intent) {
        # The payment came after the order was released, or is a refund task.
        settle(scan, LET_IN_REFUND, "", intent.reference);
        return LET_IN_REFUND;
    }
    free = [
        t
        for t in _tickets_of(cinema, order)
        if t.status == "issued"
    ];
    wanted = scan.people;
    given = 0;
    for ticket in free[:wanted] {
        if _admit(scan, ticket, given) {
            given += 1;
        }
    }
    if given < wanted {
        settle(scan, OVER_ADMITTED, "", f"{given} of {wanted} had a ticket");
        return OVER_ADMITTED;
    }
    settle(scan, LET_IN_MATCHED, "", intent.reference);
    return LET_IN_MATCHED;
}

def _scans_of(cinema: Tenant) -> list[DoorScan] {
    # Every journal record of the cinema: under its showtimes, or under it.
    me = node_id(root);
    act_as(cinema.principal_root_id);
    try {
        found = list([cinema-->[?:DoorScan]]);
        for s in screenings_of_cinema(cinema) {
            found.extend([s-->[?:DoorScan]]);
        }
    } finally {
        restore(me);
    }
    return found;
}

def drop_old_door_scans(cinema: Tenant, received_before: str) -> int {
    # The retention rule (spec §16): door journal records are kept one year after we
    # received them, handled or not. How many were deleted. Idempotent.
    gone = 0;
    me = node_id(root);
    act_as(cinema.principal_root_id);
    try {
        for scan in _scans_of(cinema) {
            if (scan.received_at or scan.event_at)
                and (scan.received_at or scan.event_at) < received_before {
                Jac.destroy([scan]);
                gone += 1;
            }
        }
        if gone > 0 {
            commit_now();
        }
    } finally {
        restore(me);
    }
    return gone;
}

def reconcile_cinema(cinema: Tenant, at: datetime) -> int {
    # Pending let-ins of one cinema: matched, or unmatched after 48 hours. How many
    # moved on.
    moved = 0;
    me = node_id(root);
    act_as(cinema.principal_root_id);
    try {
        for scan in _scans_of(cinema) {
            if scan.outcome != LET_IN_PENDING {
                continue;
            }
            found = match_let_in(cinema, scan);
            if not found {
                received = datetime.fromisoformat(scan.received_at);
                if at - received >= timedelta(hours=UNMATCHED_AFTER_HOURS) {
                    settle(scan, UNMATCHED);
                    found = UNMATCHED;
                }
            }
            if found {
                commit_now();
                moved += 1;
            }
        }
    } finally {
        restore(me);
    }
    return moved;
}

def reconcile_let_ins(at: datetime) -> int {
    total = 0;
    for (_, tenant_id, _) in claims_in(SLUG_NAMESPACE) {
        cinema = tenant_by_id(str(tenant_id));
        if cinema is not None and cinema.offline_scanning {
            total += reconcile_cinema(cinema, at);
        }
    }
    return total;
}

@schedule(trigger=ScheduleTrigger.STATIC, interval=RECONCILE_SECONDS)
def match_door_let_ins {
    ran("match_door_let_ins", RECONCILE_SECONDS);
    # Runs as Jac's system identity on every server copy.
    found = reconcile_let_ins(now());
    if found > 0 {
        print(f"door: {found} let-ins reconciled");
    }
}

def _row(cinema: Tenant, scan: DoorScan) -> dict[str, any] {  # jac:ignore[W1037]
    show = find_screening(cinema, scan.screening_id);
    return {
        "id": node_id(scan),
        "kind": scan.outcome,
        "label": NAMES.get(scan.outcome, scan.outcome),
        "screening_id": scan.screening_id,
        "starts_at": show.starts_at if show is not None else "",
        "venue_id": show.venue_id if show is not None else "",
        "device_id": scan.device_id,
        "member": staff_name(cinema, scan.member_id) if scan.member_id else "",
        "event_at": scan.event_at,
        "uncertainty_ms": scan.uncertainty_ms,
        "received_at": scan.received_at,
        "mpesa_code": scan.mpesa_code,
        "people": scan.people,
        "detail": scan.detail,
        "handled_at": scan.handled_at,
        "handled_note": scan.handled_note
    };
}

def _list(tenant: str, venue_id: str, open_only: bool) -> dict[str, any] {  # jac:ignore[W1037]
    scope = scoped(tenant, SEE, venue_id or None);
    rows: list[dict[str, any]] = [];  # jac:ignore[W1037]
    for scan in _scans_of(scope.tenant) {
        if scan.outcome not in LISTED or scan.state != DONE {
            continue;
        }
        if open_only and scan.handled_at {
            continue;
        }
        row = _row(scope.tenant, scan);
        if venue_id and row["venue_id"] != venue_id {
            continue;
        }
        rows.append(row);
    }
    rows = sorted(
        rows,
        key=lambda (r: dict[str, any]) -> str { return r["event_at"]; },  # jac:ignore[W1037]
        reverse=True
    );
    return {"ok": True, "exceptions": rows[:EXCEPTIONS_MAX], "count": len(rows)};
}

def:protect door_exceptions(
    tenant: str, venue_id: str, open_only: bool
) -> dict[str, any] {  # jac:ignore[W1037]
    # The Door exceptions list (§11.4): double entries, admissions after a refund or a
    # revocation, over-admitted and unmatched let-ins, and let-ins whose payment is a
    # refund task. Open ones first by default.
    return answer(lambda -> any { return _list(tenant, venue_id, open_only); });  # jac:ignore[W1037]
}

def _handle(tenant: str, exception_id: str, note: str) -> dict[str, any] {  # jac:ignore[W1037]
    scope = scoped(tenant, SEE);
    text = " ".join(note.split());
    if not text or len(text) > 500 {
        raise Refused("invalid_note", "Say what was done, in 1 to 500 characters.");
    }
    me = node_id(root);
    act_as(scope.tenant.principal_root_id);
    try {
        found: any = jobj(exception_id.strip());  # jac:ignore[W1037]
    } except Exception {
        found = None;
    } finally {
        restore(me);
    }
    if not isinstance(found, DoorScan)
        or found.tenant_id != node_id(scope.tenant)
        or found.outcome not in LISTED {
        raise NotFound();
    }
    scan = found as DoorScan;
    act_as(scope.tenant.principal_root_id);
    try {
        if not scan.handled_at {
            scan.handled_at = now().isoformat();
            scan.handled_by = scope.ctx.member_root_id;
            scan.handled_note = text;
        }
        commit_now();
    } finally {
        restore(me);
    }
    return {"ok": True, "id": node_id(scan), "handled_at": scan.handled_at};
}

def:protect handle_door_exception(
    tenant: str, exception_id: str, note: str
) -> dict[str, any] {  # jac:ignore[W1037]
    # Marks an exception handled, with a note (§11.4).
    return audited(
        tenant,
        "door_exception.handled",
        "door_scan",
        exception_id,
        lambda -> any { return _handle(tenant, exception_id, note); }  # jac:ignore[W1037]
    );
}
