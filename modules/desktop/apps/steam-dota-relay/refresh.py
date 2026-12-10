import collections
import ipaddress
import json
from pathlib import Path
import subprocess
import sys


VALVE_URL = "https://api.steampowered.com/ISteamApps/GetSDRConfig/v1/?appid=570"
STATE = Path("/var/lib/axiom-dota-relay-refresh/last-good.json")
PRIORITY = 8790
PROTOCOL = "242"


def validate_snapshot(revision, relays):
    if type(revision) is not int or revision <= 0 or not relays:
        raise ValueError("Missing Valve revision or IPv4 relay list")
    result = {}
    for address, ports in relays.items():
        ip = ipaddress.IPv4Address(address)
        if not ip.is_global or len(ports) != 2:
            raise ValueError(f"Invalid relay entry for {address}")
        lower, upper = ports
        if type(lower) is not int or type(upper) is not int or not 1 <= lower <= upper <= 65535:
            raise ValueError(f"Invalid UDP port range for {address}")
        result[str(ip)] = [lower, upper]
    return {"revision": revision, "relays": result}


def fetch_snapshot(curl):
    response = json.loads(subprocess.check_output(
        [curl, "--fail", "--silent", "--show-error", "--max-time", "12",
         "--max-filesize", "2097152", VALVE_URL],
    ))
    if response["success"] is not True:
        raise ValueError("Valve returned an unsuccessful SDR response")
    addresses = {}
    for site in response["pops"].values():
        for relay in site.get("relays", []):
            if "ipv4" not in relay and "ipv6" in relay:
                continue
            address, ports = relay["ipv4"], relay["port_range"]
            if address in addresses and addresses[address] != ports:
                raise ValueError(f"Conflicting port ranges for {address}")
            addresses[address] = ports
    return validate_snapshot(response["revision"], addresses)


def load_snapshot(path):
    data = json.loads(path.read_text())
    return validate_snapshot(data["revision"], data["relays"])


def desired_rules(snapshot):
    by_ports = collections.defaultdict(list)
    for address, ports in snapshot["relays"].items():
        by_ports[tuple(ports)].append(ipaddress.IPv4Network(address))
    return {
        (str(network), lower, upper)
        for (lower, upper), addresses in by_ports.items()
        for network in ipaddress.collapse_addresses(addresses)
    }


def selector(row, uid):
    if row.get("src") != "all" or row.get("table") != "main":
        return None
    if row.get("ipproto") != "udp" or row.get("uid_start") != uid or row.get("uid_end") != uid:
        return None
    expected = {"priority", "src", "dst", "dstlen", "uid_start", "uid_end", "ipproto",
                "dport", "dport_start", "dport_end", "table", "protocol"}
    if row.keys() - expected or "dst" not in row:
        return None
    network = ipaddress.IPv4Network(f"{row['dst']}/{row.get('dstlen', 32)}")
    return str(network), row.get("dport", row.get("dport_start")), row.get("dport", row.get("dport_end"))


def inventory(ip):
    return json.loads(subprocess.check_output([ip, "-4", "-j", "rule", "show"]))


def change(ip, uid, action, rule):
    network, lower, upper = rule
    subprocess.run(
        [ip, "-4", "rule", action, "priority", str(PRIORITY), "protocol", PROTOCOL,
         "to", network, "uidrange", f"{uid}-{uid}", "ipproto", "udp",
         "dport", f"{lower}-{upper}", "lookup", "main"],
        check=True,
    )


def reconcile(ip, uid, snapshot, *, prune):
    rows = inventory(ip)
    existing = collections.Counter()
    for row in rows:
        if row.get("priority") != PRIORITY:
            continue
        rule = selector(row, uid)
        if str(row.get("protocol")) != PROTOCOL or rule is None or None in rule:
            raise RuntimeError(f"Unowned or unexpected rule at priority {PRIORITY}")
        existing[rule] += 1

    wanted = desired_rules(snapshot)
    added = sorted(wanted - existing.keys())
    for rule in added:
        change(ip, uid, "add", rule)

    removed = 0
    if prune:
        for rule, count in sorted(existing.items()):
            for _ in range(count - int(rule in wanted)):
                change(ip, uid, "del", rule)
                removed += 1

    print(f"Valve revision {snapshot['revision']}, {len(snapshot['relays'])} relays, "
          f"added {len(added)}, removed {removed}", flush=True)


def refresh(bootstrap, ip, curl, uid):
    try:
        snapshot = fetch_snapshot(curl)
    except (OSError, ValueError, TypeError, KeyError, AttributeError, subprocess.SubprocessError) as error:
        print(f"Valve refresh unavailable ({type(error).__name__}); using the last good list without pruning",
              flush=True)
        snapshot = load_snapshot(STATE if STATE.exists() else bootstrap)
        reconcile(ip, uid, snapshot, prune=False)
        return

    reconcile(ip, uid, snapshot, prune=True)
    payload = (json.dumps(snapshot, sort_keys=True) + "\n").encode()
    if not STATE.exists() or STATE.read_bytes() != payload:
        temporary = STATE.with_suffix(".tmp")
        temporary.write_bytes(payload)
        temporary.replace(STATE)


if __name__ == "__main__":
    bootstrap_path, ip_tool, curl_tool, user_id = sys.argv[1:]
    refresh(Path(bootstrap_path), ip_tool, curl_tool, int(user_id))
