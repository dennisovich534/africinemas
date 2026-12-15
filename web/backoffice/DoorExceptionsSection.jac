"""Door exceptions (17.2b part 5, core/door/exceptions.jac; spec §11.4).

What the offline scanner couldn't settle on its own: a ticket used twice, someone let in
after a refund or after their device was stopped, a let-in over the booking's seats, a
let-in whose M-Pesa payment went to a refund task, and a let-in no payment matched after
48 hours. Each shows its showtime, who and which device, when (the phone's time and ours),
and stays open until a manager marks it handled, with a note.
"""

import from react { useState, useEffect }
import from ...components.ui.button { Button }
import from ...components.ui.input { Input }
import from ...components.ui.spinner { Spinner }
import from core.door.grants {
    door_devices,  # jac:ignore[W2037] authenticated endpoint
    revoke_door_device  # jac:ignore[W2037] authenticated endpoint
}
import from core.tenancy.tenant_api {
    set_offline_scanning  # jac:ignore[W2037] authenticated endpoint
}
import from core.door.exceptions {
    door_exceptions,  # jac:ignore[W2037] authenticated endpoint
    handle_door_exception  # jac:ignore[W2037] authenticated endpoint
}
import from ..storefront.showtimes { time_label, long_day_label }

def Row(item: dict[str, any], slug: str, changed: any) -> JsxElement {  # jac:ignore[W1037]
    [note, set_note] = useState("");
    [busy, set_busy] = useState(False);
    [problem, set_problem] = useState("");
    handled: bool = bool(item["handled_at"]);

    async def handle {
        set_busy(True);
        set_problem("");
        got: any = None;  # jac:ignore[W1037]
        try {
            got = await handle_door_exception(slug, item["id"], note);  # jac:ignore[W2037]
        } except Exception as e {
            console.warn("handle failed", e);
            got = {
                "ok": False,
                "error": {"message": "We couldn't save that. Try again."}
            };
        }
        set_busy(False);
        if got["ok"] {
            changed();
        } else {
            set_problem(got["error"]["message"]);
        }
    }

    return
        <li
            data-testid="door-exception"
            data-kind={item["kind"]}
            className="flex flex-col gap-2 rounded-lg border p-3 text-sm"
        >
            <p className="font-semibold">{item["label"]}</p>
            <p>
                {f"{long_day_label(item['starts_at'], 'Africa/Nairobi')} {time_label(
                    item['starts_at'], 'Africa/Nairobi'
                )}"
                    if item["starts_at"]
                    else "Showtime not found"}
            </p>
            <p className="text-muted-foreground">
                {f"{item['member'] or 'Someone'} on device {item['device_id'][:8]} · phone time {time_label(
                    item['event_at'], 'Africa/Nairobi'
                )} (±{item['uncertainty_ms'] // 1000}s), received {time_label(
                    item['received_at'], 'Africa/Nairobi'
                )}"}
            </p>
            {item["mpesa_code"]
                and <p>{f"M-Pesa {item['mpesa_code']} · {item['people']} people"}</p>}
            {item["detail"]
                and <p className="text-muted-foreground">{item["detail"]}</p>}
            {handled
                and <p data-testid="door-exception-handled">
                    {f"Handled: {item['handled_note']}"}
                </p>}
            {not handled
                and <form
                    className="flex flex-wrap gap-2"
                    onSubmit={lambda (e: any) {  # jac:ignore[W1037]
                        e.preventDefault();
                        handle();
                    }}
                >
                    <label htmlFor={f"note-{item['id']}"} className="sr-only">
                        What was done
                    </label>
                    <Input
                        id={f"note-{item['id']}"}
                        value={note}
                        placeholder="What was done"
                        className="min-h-11 flex-1"
                        onChange={lambda (e: any) { set_note(e.target.value); }}  # jac:ignore[W1037]
                    />
                    <Button
                        type="submit"
                        disabled={busy}
                        className="min-h-11"
                        data-testid="door-exception-handle"
                    >
                        Mark handled
                    </Button>
                </form>}
            {problem and <p role="alert" className="text-destructive">{problem}</p>}
        </li>;
}

def Devices(slug: str, shift_open: bool) -> JsxElement {
    # The offline-scanning switch and the scanning phones, each stoppable (spec §6.3).
    [info, set_info] = useState(None);
    [problem, set_problem] = useState("");

    async def load {
        try {
            got: any = await door_devices(slug);  # jac:ignore[W2037,W1037]
            if got["ok"] {
                set_info(got);
            } else {
                set_problem(got["error"]["message"]);
            }
        } except Exception as e {
            console.warn("door devices failed", e);
            set_problem("We couldn't load the scanning phones.");
        }
    }

    async def flip {
        set_problem("");
        got: any = await set_offline_scanning(slug, not info["offline_scanning"]);  # jac:ignore[W2037,W1037]
        if got["ok"] {
            await load();
        } else {
            set_problem(got["error"]["message"]);
        }
    }

    async def stop(device_id: str) {
        set_problem("");
        got: any = await revoke_door_device(slug, device_id);  # jac:ignore[W2037,W1037]
        if got["ok"] {
            await load();
        } else {
            set_problem(got["error"]["message"]);
        }
    }

    def start -> any {  # jac:ignore[W1037]
        load();
        return lambda {};
    }
    useEffect(start, [slug, shift_open]);

    return
        <section
            className="flex flex-col gap-2 rounded-lg border p-3 text-sm"
            data-testid="door-devices"
        >
            <h2 className="font-semibold">Scanning offline</h2>
            {problem and <p role="alert" className="text-destructive">{problem}</p>}
            {info is not None
                and <div className="flex flex-wrap items-center gap-2">
                    <p data-testid="offline-scanning-state">
                        {"Offline scanning is on."
                            if info["offline_scanning"]
                            else "Offline scanning is off."}
                    </p>
                    <Button
                        variant="outline"
                        className="min-h-11"
                        data-testid="offline-scanning-switch"
                        onClick={lambda { flip(); }}
                    >
                        {"Turn off" if info["offline_scanning"] else "Turn on"}
                    </Button>
                </div>}
            {info is not None
                and <ul className="flex flex-col gap-2">
                    {[
                        <li
                            key={d["device_id"]}
                            data-testid="door-device"
                            className="flex flex-wrap items-center justify-between gap-2"
                        >
                            <span>
                                {f"{d['name'] or 'Unnamed'} ({d['device_id'][:8]})"}
                            </span>
                            {d["revoked"]
                                and <span data-testid="door-device-stopped">
                                    Stopped
                                </span>}
                            {not d["revoked"]
                                and <Button
                                    variant="outline"
                                    className="min-h-11"
                                    data-testid="door-device-stop"
                                    onClick={lambda { stop(d["device_id"]); }}
                                >
                                    Stop scanning offline
                                </Button>}
                        </li>
                        for d in info["devices"]  # jac:ignore[W1051]
                    ]}  # jac:ignore[W1051]
                </ul>}
        </section>;
}

def:pub DoorExceptionsSection(slug: str, shift_open: bool = True) -> JsxElement {
    [found, set_found] = useState(None);
    [open_only, set_open_only] = useState(True);
    [failed, set_failed] = useState("");

    async def load {
        try {
            got: any = await door_exceptions(slug, "", open_only);  # jac:ignore[W2037,W1037]
            if got["ok"] {
                set_found(got);
                set_failed("");
            } else {
                set_failed(got["error"]["message"]);
            }
        } except Exception as e {
            console.warn("door exceptions failed", e);
            set_failed("We couldn't load the door exceptions.");
        }
    }

    def start -> any {  # jac:ignore[W1037]
        load();
        return lambda {};
    }
    useEffect(start, [slug, shift_open, open_only]);

    return
        <section
            className="flex max-w-3xl flex-col gap-4"
            data-testid="door-exceptions"
        >
            <header className="flex flex-wrap items-center justify-between gap-2">
                <h1 className="text-2xl font-semibold">Door exceptions</h1>
                <Button
                    variant="outline"
                    className="min-h-11"
                    onClick={lambda { set_open_only(not open_only); }}
                >
                    {"Show handled too" if open_only else "Show open only"}
                </Button>
            </header>
            <p className="text-sm text-muted-foreground">
                What the offline scanner couldn't settle by itself. Ticket sales and money are untouched.
            </p>
            <Devices slug={slug} shift_open={shift_open}/>
            {failed and <p role="alert" className="text-destructive">{failed}</p>}
            {found is None and not failed and <Spinner/>}
            {found is not None
                and found["count"] == 0  # jac:ignore[W1051]
                and <p data-testid="door-exceptions-none">Nothing to look at.</p>}
            {found is not None
                and <ul className="flex flex-col gap-3">
                    {[
                        <Row key={x["id"]} item={x} slug={slug} changed={load}/>  # jac:ignore[W1051]
                        for x in found["exceptions"]  # jac:ignore[W1051]
                    ]}  # jac:ignore[W1051]
                </ul>}
        </section>;
}
