"""17.2b E2E: the scanner at /door/<cinema> opens with no connection
(docs/specs/offline-scanner.md §19; core/door/shell.jac, web/door/DoorApp.jac).

On a phone: the worker and manifest are served as themselves, not as the app's page;
the first visit, online, keeps the app's files; then, offline, the page reloads from the
worker and checks a code against the test ticket kept on the device.
"""

import time;
import uuid;
import from e2e.support.web {
    shared_browser,
    close_contexts,
    BASE_URL,
    context_options,
    artifact
}
import from e2e.support.api { call, PASSWORD }
import from e2e.support.catalog { cinema_selling_tickets }

glob APP: str = '[data-testid="door-app"]',
     SETTLE_S: int = 30;

def _type(page: any, selector: str, value: str) {  # jac:ignore[W1037]
    page.fill(selector, value);  # jac:ignore[W6002]
}

def _paid_tickets(owner: dict[str, str]) -> list[dict[str, str]] {
    # A guest pays for A1 and A2 through the public API; returns their tickets.
    holder = f"holder-{uuid.uuid4().hex}";
    where = {"slug": owner["slug"], "screening_id": owner["show"], "holder": holder};
    assert call("", "hold_seats", {** where, "labels": ["A1", "A2"]})["ok"];
    ordered = call(
        "",
        "place_order",
        {
            ** where,
            "idempotency_key": f"order-{uuid.uuid4().hex}",
            "items": [
                {"seat_label": "A1", "ticket_type": "ADULT"},
                {"seat_label": "A2", "ticket_type": "ADULT"}
            ]
        }
    );
    assert ordered["ok"] , ordered;
    started = call(
        "",
        "start_payment",
        {
            ** where,
            "phone": "0712345678",
            "email": "guest@example.com",
            "idempotency_key": f"pay-{uuid.uuid4().hex}",
            "adult": "yes"
        }
    );
    assert started["ok"] , started;
    deadline = time.time() + SETTLE_S;
    while time.time() < deadline {
        mine = call("", "my_payment", where);
        if mine["ok"] and mine["payment"]["state"] == "success" {
            return mine["payment"]["tickets"];
        }
        time.sleep(1);
    }
    raise AssertionError("the payment never settled");
}

def _scan(page: any, reference: str) -> str {  # jac:ignore[W1037]
    # Types a reference and returns the result card's title.
    before = page.evaluate(
        "document.querySelector('[data-testid=scan-result]')?.dataset.at || ''"
    );
    _type(page, "#door-code", reference);
    page.click('[data-testid="door-check-code"]');
    page.wait_for_function(
        f"document.querySelector('[data-testid=scan-result]')?.dataset.at !== {repr(
            before
        )}",
        timeout=20000
    );
    return page.inner_text('[data-testid="scan-title"]');
}

def _ready(page: any) {  # jac:ignore[W1037]
    # Every readiness line has an answer, and the worker controls the page.
    page.wait_for_function(
        """() => { const lines = [...document.querySelectorAll('[data-testid="door-check"]')];
          return lines.length >= 5 && lines.every(l => l.dataset.state); }""",
        timeout=60000
    );
    page.wait_for_function("() => !!navigator.serviceWorker.controller", timeout=30000);
}

test "the worker and manifest are served as themselves" {
    (pw, browser) = shared_browser();
    try {
        page = browser.new_context(**context_options(pw, "mobile", "light")).new_page();
        worker = page.request.get(BASE_URL + "/door/sw.js");
        assert worker.status == 200 , worker.status;
        assert worker.headers["content-type"].startswith("text/javascript");
        assert worker.headers["service-worker-allowed"] == "/door/";
        assert "door-shell-" in worker.text();
        manifest = page.request.get(BASE_URL + "/door/manifest.webmanifest");
        assert manifest.status == 200 , manifest.status;
        assert manifest.headers["content-type"].startswith("application/manifest+json");
        body = manifest.json();
        assert body["start_url"] == "/door/" and body["scope"] == "/door/" , body;
        # Chrome offers to install only if the manifest's icons load.
        for icon in body["icons"] {
            got = page.request.get(BASE_URL + icon["src"]);
            assert got.status == 200 , (icon["src"], got.status);
        }
    } finally {
        close_contexts(browser);
    }
}

test "the scanner admits online, then offline with the server stopped, and uploads when back" {
    (pw, browser) = shared_browser();
    try {
        owner = cinema_selling_tickets(starts_in_minutes=60);
        tickets = _paid_tickets(owner);
        assert call(
            owner["token"], "set_doors_open", {"tenant": owner["slug"], "minutes": 120}
        )["ok"];
        assert call(
            owner["token"],
            "set_offline_scanning",
            {"tenant": owner["slug"], "on": True}
        )["ok"];
        context = browser.new_context(**context_options(pw, "mobile", "light"));
        page = context.new_page();
        page.goto(BASE_URL + "/login");
        _type(page, "#email", owner["email"]);
        _type(page, "#password", PASSWORD);
        page.click('button[type="submit"]');
        page.wait_for_url("**/app");
        page.goto(f"{BASE_URL}/door/{owner['slug']}");
        page.wait_for_selector(APP);
        # First use: name the device, and the door copy arrives.
        page.wait_for_selector('[data-testid="door-name"]');
        _type(page, "#door-name", "Main door");
        page.click('[data-testid="door-name"] button[type="submit"]');
        page.wait_for_function(
            "() => (document.querySelector('[data-testid=\"door-ready\"]')?.innerText || '').startsWith('Ready for offline')",
            timeout=90000
        );
        page.select_option('[data-testid="door-showtime"]', owner["show"]);
        # Online: the server decides.
        assert _scan(page, tickets[1]["reference"]) == "Admit";
        # The copy catches up with the scan (it does so every 30 seconds on its own).
        page.evaluate("window.dispatchEvent(new Event('online'))");
        page.wait_for_function(
            "() => performance.getEntriesByType('resource').filter(r => r.name.includes('door_pack_changes') && r.responseEnd > 0).length >= 1",
            timeout=30000
        );
        time.sleep(1);
        # Reload with no connection: the scanner opens from the device.
        context.set_offline(True);
        page.reload();
        page.wait_for_selector(APP, timeout=30000);
        page.wait_for_function(
            "() => document.querySelector('[data-testid=\"door-online\"]')?.dataset.online === 'false'",
            timeout=30000
        );
        page.wait_for_function(
            "() => (document.querySelector('[data-testid=\"door-ready\"]')?.innerText || '').startsWith('Ready for offline')",
            timeout=30000
        );
        page.select_option('[data-testid="door-showtime"]', owner["show"]);
        assert _scan(page, tickets[0]["reference"]) == "Admit";
        assert "A1" in page.inner_text('[data-testid="scan-detail"]');
        assert _scan(page, tickets[0]["reference"]) == "Already used";
        # The ticket the server redeemed before we went offline is in the copy as used.
        assert _scan(page, tickets[1]["reference"]) == "Already used";
        assert _scan(page, "not a ticket") == "Not a ticket";
        assert _scan(page, "2222-3333-4444-5555") == "Not on the list";
        _type(page, "#let-mpesa", "ZZ00UNKNOWN");
        page.click('[data-testid="let-in-record"]');
        page.wait_for_selector('[data-testid="let-in-note"]');
        page.screenshot(path=artifact("door-offline.png"));
        assert "waiting to upload" in page.inner_text('[data-testid="door-pending"]');
        # Back: the journal uploads, and the server knows the ticket is used.
        context.set_offline(False);
        page.wait_for_selector(
            '[data-testid="door-pending"]', state="detached", timeout=60000
        );
        again = call(
            owner["token"],
            "redeem_ticket",
            {
                "tenant": owner["slug"],
                "screening_id": owner["show"],
                "code": tickets[0]["reference"]
            }
        );
        assert not again["ok"] and again["error"]["code"] == "already_redeemed" , again;
    } finally {
        close_contexts(browser);
    }
}
