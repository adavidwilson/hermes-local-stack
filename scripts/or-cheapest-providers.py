#!/usr/bin/env python3
"""Rank OpenRouter providers for the models you actually run — no API key, no chat calls.

Cross-breed of `or-endpoint-rank.py` (rank endpoints on the real ledger mix) and the
config-apply skeleton (per-task model, auxiliary extra_body handling).

Why two public calls and not one:
  * `GET /api/v1/models/<slug>/endpoints` is the complete provider list for a model and
    needs no key — but its rows carry no `safety_retention` field at all.
  * `GET /api/v1/endpoints/zdr` is the ZDR roster with that flag, but it is a *filtered*
    subset (a 55-row model came back with 48 rows, dropping deepseek, alibaba, baidu,
    chutes, siliconflow, streamlake, ambient).
  So: prices from the per-model call, the ZDR gate from the roster, joined on
  (model_id, tag). Rows absent from the roster are not ZDR-routable and are dropped by
  default; `--all-rows` turns that gate off.

What auth would have bought: `latency_last_30m` / `throughput_last_30m`, both null
without a key. This script never ordered on speed, so nothing is lost from the ranking.

Selection rule (standing preference): the N cheapest providers on YOUR mix, pure cost.
No probes, no generations, no tolerance window, no latency tie-break.

Promo pricing is undone (`listed / (1 - pricing.discount)`) so the ranking does not
depend on a promo that will expire; such rows are marked `promo-NN%`.

`--apply` pins the top N as `provider_routing.order` + `provider_routing.only` for the
main lane, and merges the same two keys into each aux lane's `extra_body.provider`,
keeping that block's `data_collection` (setting the block wholesale would silently drop
it). `only` still allows fallbacks inside the list, so a throttled leader resolves to
the next provider instead of failing.

Usage:
    or-cheapest-providers.py                     # every lane with traffic, top 5
    or-cheapest-providers.py --model <slug>      # force one model
    or-cheapest-providers.py --task main --top 3
    or-cheapest-providers.py --apply             # write provider_routing + aux pins
    or-cheapest-providers.py --json              # machine-readable result
"""
from __future__ import annotations

import argparse
import json
import os
import re
import sqlite3
import subprocess
import sys
import time
import urllib.error
import urllib.request
from decimal import Decimal
from pathlib import Path

OR = "https://openrouter.ai/api/v1"
HOME = Path(os.environ.get("HERMES_HOME") or Path.home() / ".hermes")
TIER_SEGMENTS = {"flex", "spot", "batch", "fast", "priority", "ultrafast"}
MIN_TOKENS = 5000           # below this a lane's "mix" is noise
Mix = tuple[int, int, int, int, int]      # fresh, cache_read, cache_write, out, calls


# ---------------------------------------------------------------------------- ledger

def load_usage() -> dict[str, dict[str, dict]]:
    """task -> model -> {fresh, cache_read, cache_write, out, calls, billed}."""
    db = sqlite3.connect(f"file:{HOME / 'state.db'}?mode=ro", uri=True)
    rows = db.execute(
        """select coalesce(nullif(task,''),'main'), model, billing_provider,
                  sum(input_tokens), sum(cache_read_tokens), sum(cache_write_tokens),
                  sum(output_tokens), sum(api_call_count), sum(estimated_cost_usd)
           from session_model_usage group by 1,2,3"""
    )
    usage: dict[str, dict[str, dict]] = {}
    for task, model, provider, fresh, cache, write, out, calls, billed in rows:
        if (provider or "") != "openrouter":
            continue                      # local / custom endpoints have no OR rows
        usage.setdefault(task, {})[model] = {
            "fresh": fresh or 0, "cache_read": cache or 0, "cache_write": write or 0,
            "out": out or 0, "calls": max(calls or 0, 1),
            "billed": float(billed or 0),
        }
    return usage


def mix_of(u: dict) -> Mix:
    return (u["fresh"], u["cache_read"], u["cache_write"], u["out"], u["calls"])


# ---------------------------------------------------------------------------- catalog

def _get(url: str) -> dict:
    """Public GET. No Authorization header is ever sent."""
    last: object = None
    for attempt in range(2):
        try:
            req = urllib.request.Request(url, headers={"User-Agent": "hermes-or-cheapest"})
            with urllib.request.urlopen(req, timeout=45) as resp:
                return json.load(resp)
        except (urllib.error.URLError, TimeoutError, json.JSONDecodeError) as exc:
            last = exc
            if attempt == 0:
                time.sleep(1.5)
    raise SystemExit(f"failed to fetch {url}: {last}")


def fetch_rows(model: str) -> list[dict]:
    """Every endpoint row for one model — public, no key, live."""
    return _get(f"{OR}/models/{model}/endpoints")["data"]["endpoints"]


def zdr_roster() -> dict[tuple[str, str], bool]:
    """(model_id, tag) -> safety_retention flag. Public, no key."""
    return {(str(r.get("model_id") or ""), str(r.get("tag") or "")):
            bool(r.get("safety_retention"))
            for r in _get(f"{OR}/endpoints/zdr")["data"]}


def provider_slug(row: dict) -> str:
    return (row.get("tag") or "").split("/")[0] or re.sub(
        r"[^a-z0-9]+", "-", str(row.get("provider_name", "")).lower()).strip("-")


def is_tier_row(row: dict) -> bool:
    """Tiers a normal request never gets (no opt-in is sent), so they must not rank."""
    parts = {p.lower() for p in (row.get("tag") or "").split("/")[1:]}
    tier = (row.get("service_tier") or "").lower()
    return bool((parts & TIER_SEGMENTS) or (tier and tier not in {"standard", "default"}))


def rates(row: dict, use_promo: bool) -> tuple[Decimal, Decimal, Decimal] | None:
    """(prompt, cache_read, completion) per token; promo undone unless asked for."""
    p = row.get("pricing") or {}
    try:
        prompt = Decimal(str(p["prompt"]))
        completion = Decimal(str(p["completion"]))
    except (KeyError, TypeError, ValueError):
        return None
    cache = Decimal(str(p.get("input_cache_read") or 0))
    discount = Decimal(str(p.get("discount") or 0))
    if not use_promo and 0 < discount < 1:
        prompt /= (1 - discount)
        cache /= (1 - discount)
        completion /= (1 - discount)
    return prompt, cache, completion


def blended(r: tuple[Decimal, Decimal, Decimal], mix: Mix) -> Decimal:
    fresh, cache_read, cache_write, out, _ = mix
    return (fresh + cache_write) * r[0] + cache_read * r[1] + out * r[2]


def rank(rows: list[dict], model: str, mix: Mix, drop: dict[str, int],
         zdr: dict[tuple[str, str], bool] | None,
         allow_safety: bool, use_promo: bool) -> list[dict]:
    """Cheapest row per provider on this mix, cheapest first. Mutates `drop`."""
    best: dict[str, dict] = {}
    for row in rows:
        tag = str(row.get("tag") or "")
        if is_tier_row(row):
            drop["tier"] += 1
            continue
        if row.get("status") not in (0, None):
            drop["unservable"] += 1
            continue
        if zdr is not None:
            flag = zdr.get((model, tag))
            if flag is None:                     # not on the ZDR roster at all
                drop["not_zdr"] += 1
                continue
            if flag and not allow_safety:
                drop["safety_retention"] += 1
                continue
        r = rates(row, use_promo)
        if r is None:
            drop["unpriced"] += 1
            continue
        cost = blended(r, mix)
        slug = provider_slug(row)
        if slug not in best or cost < best[slug]["cost"]:
            best[slug] = {
                "provider": slug, "cost": cost, "rates": r, "tag": tag,
                "quant": row.get("quantization"), "uptime": row.get("uptime_last_1d"),
                "promo": Decimal(str((row.get("pricing") or {}).get("discount") or 0)),
            }
    return sorted(best.values(), key=lambda x: x["cost"])


# ---------------------------------------------------------------------------- config

def config_get(key: str) -> dict:
    res = subprocess.run(["hermes", "config", "get", key, "--json"],
                         check=True, capture_output=True, text=True)
    return json.loads(res.stdout)


def config_set(key: str, value: object) -> None:
    subprocess.run(["hermes", "config", "set", key, json.dumps(value), "--force"],
                   check=True, capture_output=True, text=True)


def apply_pins(plan: dict[str, list[str]], aux_keys: set[str]) -> list[str]:
    """main -> provider_routing; aux lanes -> merged extra_body.provider."""
    log: list[str] = []
    aux_cfg = config_get("auxiliary") if any(t in aux_keys for t in plan) else {}
    for task, providers in plan.items():
        if task == "main":
            config_set("provider_routing.order", providers)
            config_set("provider_routing.only", providers)
            log.append("provider_routing.order/only <- " + ", ".join(providers))
        elif task in aux_keys:
            block = dict((aux_cfg.get(task) or {}).get("extra_body") or {})
            provider = dict(block.get("provider") or {})
            provider["order"] = providers
            provider["only"] = providers
            provider.setdefault("data_collection", "deny")   # never drop the privacy filter
            block["provider"] = provider
            config_set(f"auxiliary.{task}.extra_body", block)
            log.append(f"auxiliary.{task}.extra_body.provider.order <- " + ", ".join(providers))
    return log


# ---------------------------------------------------------------------------- main

def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--model", help="rank this model only (default: the busiest per lane)")
    ap.add_argument("--task", help="comma-separated lanes to rank (default: all with traffic)")
    ap.add_argument("--top", type=int, default=5, help="providers to keep (default 5)")
    ap.add_argument("--all-rows", action="store_true",
                    help="skip the ZDR gate (rank rows that may retain prompts)")
    ap.add_argument("--allow-safety-retention", action="store_true",
                    help="keep ZDR rows flagged safety_retention: true")
    ap.add_argument("--promo", action="store_true", help="price promo rates as listed")
    ap.add_argument("--min-tokens", type=int, default=MIN_TOKENS,
                    help=f"skip lanes below this token count (default {MIN_TOKENS})")
    ap.add_argument("--apply", action="store_true", help="write the pins via hermes config set")
    ap.add_argument("--json", action="store_true", help="print JSON instead of a table")
    a = ap.parse_args()

    usage = load_usage()
    if not usage:
        sys.exit(f"no openrouter rows in {HOME / 'state.db'} (session_model_usage)")

    pinned: set[str] = set()
    try:
        pinned = set(config_get("provider_routing").get("order") or [])
    except (subprocess.CalledProcessError, json.JSONDecodeError, FileNotFoundError):
        pass

    zdr: dict[tuple[str, str], bool] | None = None
    if not a.all_rows:
        try:
            zdr = zdr_roster()
        except SystemExit as exc:
            sys.exit(f"{exc}\n(re-run with --all-rows to rank without the ZDR gate)")

    wanted = {t.strip() for t in a.task.split(",")} if a.task else None
    result: dict[str, dict] = {}

    for task, by_model in sorted(usage.items()):
        if wanted and task not in wanted:
            continue
        candidates = ({a.model: by_model[a.model]} if a.model in by_model else {}) \
            if a.model else dict(by_model)
        if not candidates:
            if a.model:
                print(f"[skip] {task}: {a.model} has no openrouter rows in the ledger",
                      file=sys.stderr)
            continue
        model, u = max(candidates.items(),
                       key=lambda kv: sum(kv[1][k] for k in ("fresh", "cache_read", "out")))
        mix = mix_of(u)
        if sum(mix[:3]) < a.min_tokens:
            continue
        try:
            rows = fetch_rows(model)
        except SystemExit as exc:
            print(f"[skip] {task}: {model}: {exc}", file=sys.stderr)
            continue
        drop = {"tier": 0, "unservable": 0, "not_zdr": 0, "safety_retention": 0, "unpriced": 0}
        ranked = rank(rows, model, mix, drop, zdr, a.allow_safety_retention, a.promo)
        if not ranked:
            print(f"[skip] {task}: {model}: no eligible rows {drop}", file=sys.stderr)
            continue
        result[task] = {"model": model, "mix": mix, "rows": ranked[:a.top], "all": ranked,
                        "drop": drop, "rows_total": len(rows), "billed": u["billed"]}

    if not result:
        sys.exit("nothing to rank")

    if a.json:
        out = {t: {"model": v["model"],
                   "providers": [{"provider": r["provider"], "cost": str(r["cost"]),
                                  "tag": r["tag"], "quant": r["quant"]} for r in v["rows"]],
                   "drop_counts": v["drop"]} for t, v in result.items()}
        print(json.dumps(out, indent=2))
    else:
        for task, v in result.items():
            fresh, cache_read, write, out, calls = v["mix"]
            print(f"\n== {task} == {v['model']}")
            print(f"   real usage: fresh={fresh:,} cache_read={cache_read:,} "
                  f"cache_write={write:,} out={out:,} over {calls:,} calls "
                  f"(cache:fresh {cache_read / max(fresh, 1):.1f}:1) | billed ${v['billed']:.4f}")
            d = v["drop"]
            print(f"   {v['rows_total']} rows -> {len(v['all'])} providers; dropped "
                  f"tier={d['tier']} unservable={d['unservable']} not_zdr={d['not_zdr']} "
                  f"safety_retention={d['safety_retention']} unpriced={d['unpriced']}")
            for i, r in enumerate(v["rows"], 1):
                per_m = "/".join(f"{float(x) * 1e6:.4f}" for x in r["rates"])
                mark = "[pin]" if r["provider"] in pinned else "     "
                promo = f" promo-{int(float(r['promo']) * 100)}%" if r["promo"] else ""
                print(f"   {i:2d}. ${float(r['cost']):8.4f}  {r['provider']:16s} "
                      f"{per_m:30s} {str(r['quant'] or '-'):6s} {mark}{promo}")
            cheapest = v["all"][0]
            inc = next((r for r in v["all"] if r["provider"] in pinned), None)
            if inc and inc["cost"] > cheapest["cost"]:
                over = (inc["cost"] / cheapest["cost"] - 1) * 100
                print(f"   current pin {inc['provider']} costs ${float(inc['cost']):.4f} "
                      f"on this mix ({over:+.0f}% vs cheapest)")
            print("   order:", json.dumps([r["provider"] for r in v["rows"]]))

    plan = {t: [r["provider"] for r in v["rows"]] for t, v in result.items()}
    if a.apply:
        try:
            aux_keys = set((config_get("auxiliary") or {}).keys())
        except (subprocess.CalledProcessError, json.JSONDecodeError, FileNotFoundError):
            aux_keys = set()
        if not a.json:
            print()
        for line in apply_pins(plan, aux_keys):
            print("applied:", line)
        print("verify: hermes config get provider_routing")


if __name__ == "__main__":
    main()
