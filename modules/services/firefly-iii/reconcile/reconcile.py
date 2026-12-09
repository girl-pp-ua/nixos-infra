"""Turn moves between own accounts into single firefly transfers.

Every bank books its own side of a move, so one move arrives as a withdrawal and
a deposit, or as two transfers when the importer knew the counterparty iban.
Pairs get merged into one transfer, lone legs to a known own iban get converted.
Only imported rows (with an external_id) are touched, manual ones are left alone.

Pairs are matched in tiers and a tier only takes pairs nothing else competes for,
except between copies that are interchangeable (same accounts, day and amounts).
"""

import argparse
import datetime as dt
import json
import os
import re
import sys
import urllib.error
import urllib.request
from decimal import ROUND_HALF_UP, Decimal

IBAN = re.compile(r"[A-Z]{2}\d{2}[A-Z0-9]{10,30}")
# bank references like FX100012652, both legs of a pko currency exchange carry it
REF = re.compile(r"\b(?=[A-Z0-9]*\d)(?=[A-Z0-9]*[A-Z])[A-Z0-9]{8,}\b")
WINDOW = 4  # days between two banks booking the same move
MONO = "monobank:"
# the monobank bot's catch-all counterparties
MONO_GENERIC = {"Uncategorized", "Uncategorized income"}
# card side of a jar top-up/withdrawal, the jar's own statement leaves these out
MONO_JAR = {
    "withdrawal": re.compile(r"^Поповнення (?:банки )?«(.+)»$"),
    "deposit": re.compile(r"^(?:Часткове )?зняття банки «(.+)»$", re.I),
}
# topping up monobank from a foreign card: the card is charged the uah amount plus 1.8%,
# the payer's bank names that amount, monobank books the net one
MONO_TOPUP = re.compile(r"^Від: MONOBANK$")
MONO_TOPUP_PAID = re.compile(r"\bMONOBANK\b.*?(\d+\.\d{2}) UAH\b")
MONO_TOPUP_FEE = Decimal("1.018")
# wise books a move between its own balances on both with the same id
WISE_MOVE = re.compile(r"^(BALANCE-\d+) (?:Moved |Spare change)")
# money pushed in from a card, e.g. a pko PAYCARD-TRANSFER
WISE_TOPUP = re.compile(r"^TRANSFER-\d+ Topped up account$")


def fmt(v):
    return f"{v:f}".rstrip("0").rstrip(".") if "." in f"{v:f}" else f"{v:f}"


def norm(s):
    return re.sub(r"\s", "", s or "").upper()


class Api:
    def __init__(self, url, token, apply):
        self.url, self.token, self.apply = url.rstrip("/") + "/api/v1", token, apply

    def req(self, method, path, body=None):
        r = urllib.request.Request(
            self.url + path,
            method=method,
            data=None if body is None else json.dumps(body).encode(),
            headers={
                "Authorization": "Bearer " + self.token,
                "Accept": "application/vnd.api+json",
                "Content-Type": "application/json",
            },
        )
        try:
            with urllib.request.urlopen(r) as resp:
                raw = resp.read()
        except urllib.error.HTTPError as e:
            sys.exit(f"{method} {path}: {e.code} {e.read().decode()[:500]}")
        return json.loads(raw) if raw else None

    def pages(self, path):
        out, page = [], 1
        while True:
            sep = "&" if "?" in path else "?"
            r = self.req("GET", f"{path}{sep}limit=500&page={page}")
            out += r["data"]
            if page >= r["meta"]["pagination"]["total_pages"]:
                return out
            page += 1

    def write(self, method, path, body=None):
        print(f"  {method} {path}")
        if self.apply:
            return self.req(method, path, body)


class Book:
    def __init__(self, api, since, conf, aliases, mono_categories, mono_jar_account):
        self.accounts = {a["id"]: a["attributes"] for a in api.pages("/accounts?type=all")}
        self.groups = api.pages(f"/transactions?type=all&start={since}")
        self.selfs = [re.compile(h, re.I) for h in conf.get("self", [])]
        self.hints = self.selfs + [re.compile(h, re.I) for h in conf.get("hints", [])]
        self.by_name = {a["name"]: i for i, a in self.accounts.items() if a["type"] == "asset"}
        self.own = {}
        for i, a in self.accounts.items():
            if a["type"] == "asset":
                for iban in [norm(a.get("iban"))] + IBAN.findall(norm(a["name"])):
                    if iban:
                        self.own[iban] = i
        self.alias_ibans = {}
        for iban, name in conf.get("aliases", {}).items():
            if name in self.by_name:
                self.own[norm(iban)] = self.by_name[name]
                self.alias_ibans.setdefault(self.by_name[name], []).append(norm(iban))
        self.aliases = aliases
        # money sent to one account of a group can land in any of them, e.g. a wise iban and its jars
        self.group = {}
        for names in conf.get("groups", []):
            ids = [self.by_name[n] for n in names if n in self.by_name]
            for i in ids:
                self.group[i] = ids[0]
        self.mono_categories = set(mono_categories)
        self.mono_jar_account = mono_jar_account

    def owner(self, aid, iban):
        if aid in self.aliases:
            return self.aliases[aid]
        a = self.accounts.get(aid)
        if a and a["type"] == "asset":
            return aid
        names = IBAN.findall(norm(a["name"])) if a else []
        for cand in [norm(iban), norm(a.get("iban") if a else "")] + names:
            if cand in self.own:
                return self.own[cand]
        return None

    def jar(self, s):
        m = self.mono_jar_account and s["external_id"].startswith(MONO) and MONO_JAR.get(s["type"])
        m = m and m.match((s.get("description") or "").strip())
        return m and self.by_name.get(self.mono_jar_account.format(m[1]))

    def topup_ref(self, s, desc):
        if s["external_id"].startswith(MONO):
            if s["type"] == "deposit" and MONO_TOPUP.match(desc) and s["currency_code"] == "UAH":
                paid = (Decimal(s["amount"]) * MONO_TOPUP_FEE).quantize(Decimal("0.01"), ROUND_HALF_UP)
                return {f"monotopup:{paid}"}
        elif s["type"] == "withdrawal" and (m := MONO_TOPUP_PAID.search(desc)):
            return {f"monotopup:{m[1]}"}
        return set()

    def name(self, aid):
        return self.accounts[aid]["name"] if aid else "?"

    def legs(self):
        out = []
        for g in self.groups:
            splits = g["attributes"]["transactions"]
            if len(splits) != 1:
                continue
            s = splits[0]
            t = s["type"]
            if t not in ("withdrawal", "deposit", "transfer") or not s.get("external_id"):
                continue
            src = self.owner(s["source_id"], s.get("source_iban"))
            dst = self.owner(s["destination_id"], s.get("destination_iban"))
            jar = self.jar(s)
            if jar and t == "withdrawal":
                dst = jar
            elif jar and t == "deposit":
                src = jar
            cp = s["destination_name"] if t == "withdrawal" else s["source_name"]
            cp_iban = norm(s.get("destination_iban") if t == "withdrawal" else s.get("source_iban"))
            desc = (s.get("description") or "").strip()
            text = f"{cp}\n{desc}"
            wise_move = WISE_MOVE.match(desc)
            topup = self.topup_ref(s, desc)
            # card payments land on the same catch-all, only the transfer mccs count
            generic = (s["external_id"].startswith(MONO) and cp in MONO_GENERIC
                       and s.get("category_name") in self.mono_categories)
            hinted = generic or bool(wise_move or topup or WISE_TOPUP.match(desc)) or any(h.search(text) for h in self.hints)
            if t == "withdrawal" and self.accounts[s["source_id"]]["type"] != "asset":
                continue
            if t == "deposit" and self.accounts[s["destination_id"]]["type"] != "asset":
                continue
            known = t == "transfer" or (dst if t == "withdrawal" else src) is not None
            if src == dst or not (known or hinted):
                continue
            amounts = {s["currency_code"]: Decimal(s["amount"])}
            if s.get("foreign_currency_code") and s.get("foreign_amount"):
                amounts[s["foreign_currency_code"]] = Decimal(s["foreign_amount"])
            out.append({
                "g": g["id"],
                "s": s,
                "type": t,
                "src": src,
                "dst": dst,
                "src_g": self.group.get(src, src),
                "dst_g": self.group.get(dst, dst),
                "known": known,
                # money sent to your own iban X only arrives in the account with iban X
                "pinned": t != "transfer" and bool(cp_iban) and any(h.search(cp or "") for h in self.selfs),
                "cp_owner": self.group.get(self.own.get(cp_iban), self.own.get(cp_iban)),
                "date": dt.date.fromisoformat(s["date"][:10]),
                "amounts": amounts,
                "ext": s["external_id"],
                "ir": s.get("internal_reference") or "",
                "refs": set(REF.findall(desc.upper())) | ({wise_move[1]} if wise_move else set()) | topup,
            })
        return out

    def describe(self, leg):
        a = ", ".join(f"{fmt(v)} {c}" for c, v in leg["amounts"].items())
        return f"#{leg['g']} {leg['type']} {leg['date']} {self.name(leg['src'])} -> {self.name(leg['dst'])} ({a})"


def end(legs, key):
    """The src or dst the legs agree on, None if they don't."""
    xs = {leg[key] for leg in legs if leg[key]}
    if len(xs) == 1:
        return next(iter(xs))
    if len({leg[key + "_g"] for leg in legs if leg[key]}) != 1:
        return None
    # same group: a statement knows its own account, the other bank only knew the iban
    side = "withdrawal" if key == "src" else "deposit"
    own = {leg[key] for leg in legs if leg[key] and leg["type"] == side}
    return next(iter(own)) if len(own) == 1 else None


def pair_tier(a, b):
    """Tier of a plausible pair, lower is stronger, None if they can't be one move."""
    sides = {a["type"], b["type"]}
    if sides in ({"withdrawal"}, {"deposit"}) or a["ext"] == b["ext"]:
        return None
    # two rows from the same bank statement are two moves
    if a["ir"] and a["ir"] == b["ir"]:
        return None
    if a["type"] == b["type"] == "transfer" and not (a["ir"] and b["ir"]):
        return None  # e.g. the monobank bot's own pairs
    src, dst = end((a, b), "src"), end((a, b), "dst")
    if src is None or dst is None or src == dst:
        return None
    group = lambda key, aid: next(x[key + "_g"] for x in (a, b) if x[key] == aid)
    for leg in (a, b):
        if leg["pinned"] and leg["cp_owner"] != (group("dst", dst) if leg["type"] == "withdrawal" else group("src", src)):
            return None
    if abs((a["date"] - b["date"]).days) > WINDOW:
        return None
    common = a["amounts"].keys() & b["amounts"].keys()
    if any(a["amounts"][c] != b["amounts"][c] for c in common):
        return 0 if a["refs"] & b["refs"] else None
    if a["refs"] & b["refs"]:
        return 0
    if len(common) >= 2:
        return 1
    if len(common) == 1:
        return 2 if a["known"] and b["known"] else 3
    return 4 if a["known"] and b["known"] else None


def signature(leg, other):
    """Copies with the same signature are interchangeable for the balance."""
    return (leg["src"] or other["src"], leg["dst"] or other["dst"], leg["type"], leg["date"],
            tuple(sorted(leg["amounts"].items())))


def match(ls):
    pairs, left = [], list(ls)
    for tier in range(5):
        cands = {}
        for i, a in enumerate(left):
            for b in left[i + 1:]:
                if pair_tier(a, b) == tier:
                    cands.setdefault(id(a), []).append(b)
                    cands.setdefault(id(b), []).append(a)
        used = set()
        for a in sorted(left, key=lambda x: (x["date"], x["g"])):
            if id(a) in used:
                continue
            free = [b for b in cands.get(id(a), []) if id(b) not in used]
            if not free:
                continue
            # every candidate must be the same thing, and so must everything competing for it
            if len({signature(b, a) for b in free}) != 1:
                continue
            b = min(free, key=lambda x: (abs((x["date"] - a["date"]).days), x["g"]))
            rivals = [c for c in cands.get(id(b), []) if id(c) not in used]
            if len({signature(c, b) for c in rivals}) != 1:
                continue
            used |= {id(a), id(b)}
            pairs.append((a, b))
        left = [leg for leg in left if id(leg) not in used]
    return pairs, left


def wanted(book, group):
    src, dst = end(group, "src"), end(group, "dst")
    if src is None or dst is None:
        return None
    scur, dcur = book.accounts[src]["currency_code"], book.accounts[dst]["currency_code"]
    amounts = {}
    for leg in group:
        for c, v in leg["amounts"].items():
            amounts.setdefault(c, v)
    if scur not in amounts or (dcur != scur and dcur not in amounts):
        return None
    return src, dst, scur, amounts[scur], dcur, amounts[dcur]


def is_wanted(leg, w):
    src, dst, scur, samt, dcur, damt = w
    s = leg["s"]
    return (
        leg["type"] == "transfer"
        and (leg["src"], leg["dst"]) == (src, dst)
        and s["currency_code"] == scur
        and Decimal(s["amount"]) == samt
        and (dcur == scur or (s.get("foreign_currency_code") == dcur and Decimal(s.get("foreign_amount") or 0) == damt))
    )


def mono_note(ext):
    # the bot treats a row whose notes are its webhook json as that statement item
    _, account, item = ext.split(":", 2)
    return json.dumps({"type": "StatementItem", "data": {"account": account, "statementItem": {"id": item}}})


def transfer(group, w):
    src, dst, scur, samt, dcur, damt = w
    mono = [leg for leg in group if leg["ext"].startswith(MONO)]
    at_src = [leg for leg in group if leg["type"] == "withdrawal"]
    main = (mono or at_src or group)[0]
    s = main["s"]
    others = [leg for leg in group if leg is not main]
    notes = s.get("notes") or ""
    other_mono = [leg for leg in others if leg["ext"].startswith(MONO)]
    if other_mono:
        notes = mono_note(other_mono[0]["ext"])
    elif others and not main["ext"].startswith(MONO):
        notes = (notes + "\n\n" if notes else "") + "merged own transfer, other side: " + ", ".join(x["ext"] for x in others)
    split = {
        "type": "transfer",
        "date": s["date"],
        "amount": str(samt),
        "currency_code": scur,
        "description": s["description"] or "Own transfer",
        "source_id": src,
        "destination_id": dst,
        "external_id": main["ext"],
        "notes": notes,
        "tags": sorted({t for leg in group for t in (leg["s"].get("tags") or [])}),
    }
    for k in ("category_name", "budget_id", "internal_reference", "bill_id"):
        v = next((leg["s"].get(k) for leg in [main] + others if leg["s"].get(k)), None)
        if v:
            split[k] = v
    if dcur != scur:
        split["foreign_amount"] = str(damt)
        split["foreign_currency_code"] = dcur
    return {"apply_rules": False, "fire_webhooks": False, "error_if_duplicate_hash": False, "transactions": [split]}


def reconcile(api, book, verbose):
    pairs, single = match(book.legs())
    todo = [list(p) for p in pairs]
    # a lone leg to a known own iban; hint-only ones wait for their other side
    todo += [[leg] for leg in single if leg["type"] != "transfer" and leg["known"]]
    stats = {"merged": 0, "duplicates": 0, "converted": 0, "waiting": 0}
    for group in todo:
        w = wanted(book, group)
        if w is None:
            print("waiting, other currency unknown: " + book.describe(group[0]))
            stats["waiting"] += 1
            continue
        keep = next((leg for leg in group if is_wanted(leg, w)), None)
        kind = "duplicates" if keep else ("merged" if len(group) > 1 else "converted")
        stats[kind] += 1
        print(f"{kind}: " + " + ".join(book.describe(leg) for leg in group))
        if not keep:
            api.write("POST", "/transactions", transfer(group, w))
        for leg in group:
            if leg is not keep:
                # soft delete keeps the importer from bringing the external_id back
                api.write("DELETE", f"/transactions/{leg['g']}")
    stats["unpaired"] = sum(1 for leg in single if not leg["known"] and leg["type"] != "transfer")
    if verbose:
        for leg in single:
            if not leg["known"] and leg["type"] != "transfer":
                print("unpaired, left as is: " + book.describe(leg))
    print(" ".join(f"{k}={v}" for k, v in stats.items()))


def fix_ibans(api, book):
    """Asset accounts named after their iban, or an alias target, get it set so the importer books transfers."""
    holders = {}
    for i, a in book.accounts.items():
        if a["type"] != "asset" and norm(a.get("iban")):
            holders.setdefault(norm(a["iban"]), []).append(i)
    for i, a in book.accounts.items():
        if a["type"] != "asset":
            continue
        ibans = [norm(a.get("iban"))] if norm(a.get("iban")) else IBAN.findall(norm(a["name"])) + book.alias_ibans.get(i, [])
        for iban in ibans:
            for h in list(holders.get(iban, [])):
                n = api.req("GET", f"/accounts/{h}/transactions?limit=1")["meta"]["pagination"]["total"]
                if n:
                    print(f"keep {book.accounts[h]['type']} #{h} {book.accounts[h]['name']}: holds the iban of #{i} but has {n} rows")
                    continue
                print(f"drop empty {book.accounts[h]['type']} #{h} {book.accounts[h]['name']}: holds the iban of #{i}")
                api.write("DELETE", f"/accounts/{h}")
                holders[iban].remove(h)
            if not norm(a.get("iban")) and not holders.get(iban):
                print(f"set iban on #{i} {a['name']}")
                api.write("PUT", f"/accounts/{i}", {"iban": iban})


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--apply", action="store_true", help="write changes, default is a dry run")
    p.add_argument("--since", default=str(dt.date.today() - dt.timedelta(days=60)))
    p.add_argument("--config", help='json, - for stdin: {"self": [regex for your own name], "hints": [regex on counterparty or description], '
                   '"aliases": {"<iban>": "<asset name>"}, "groups": [["<asset name>", ...]]}')
    p.add_argument("--mono-category", action="append", default=[], help="monobank bot category of transfer mccs")
    p.add_argument("--mono-jar-account", help="asset name of a monobank jar, {} is the jar title, e.g. 'Mono jar {}'")
    p.add_argument("-v", "--verbose", action="store_true", help="list legs that stay unpaired")
    p.add_argument("--alias", action="append", default=[], metavar="ACCOUNT_ID=ASSET_ID",
                   help="treat an expense/revenue account as one of the asset accounts")
    args = p.parse_args()
    api = Api(os.environ["FIREFLY_III_URL"], os.environ["FIREFLY_III_ACCESS_TOKEN"], args.apply)
    conf = {}
    if args.config:
        conf = json.load(sys.stdin if args.config == "-" else open(args.config))
    aliases = dict(a.split("=", 1) for a in args.alias)

    book = lambda since: Book(api, since, conf, aliases, args.mono_category, args.mono_jar_account)
    reconcile(api, book(args.since), args.verbose)
    # rows moved off the old counterparties, so look again
    fix_ibans(api, book(dt.date.today()))


if __name__ == "__main__":
    main()
