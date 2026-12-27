#!/usr/bin/env python3
"""
LiveXWind — API d'enregistrement + pousseur APNs.

Un seul processus, deux fils :
  • une API Flask (port 7110) où l'app iOS enregistre ses tokens push, ses seuils
    et la liste des balises qu'elle suit ;
  • une boucle qui relève ces balises et pousse, à chaque nouveau relevé,
    - une mise à jour de l'activité en direct, pour le spot **sur lequel elle a
      été lancée** et lui seul (APNs push-type "liveactivity"),
    - un push-to-start quand iOS s'apprête à couper cette activité (8 h),
    - une notification d'alerte si un seuil vient d'être franchi.

Trois notions à ne pas confondre : la balise *affichée* dans l'app (relevée de
près, reprise par la montre), celle de l'*activité en direct* (choisie à la main,
elle ne bouge pas quand on consulte un autre spot), et celles qui portent une
*alerte*.

Le téléphone joint ce serveur via Tailscale (http://100.117.213.59:7110).

Config : ~/xklip/config/livexwind.json
  {
    "team_id":       "…",
    "apns_key_id":   "…",
    "apns_key_path": "/home/xavier/xklip/secrets/apns_key.p8",
    "bundle_id":     "com.xavierkain.livexwind"
  }

Dépendances : flask, httpx[http2], cryptography. Le JWT ES256 exigé par APNs est
signé directement avec cryptography, ce qui évite une dépendance de plus.
"""

from __future__ import annotations

import base64
import json
import logging
import re
import subprocess
import sys
import threading
import time
from collections import defaultdict
from concurrent.futures import ThreadPoolExecutor, wait
from datetime import datetime, timezone
from pathlib import Path

import httpx
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec, utils as asym_utils
from flask import Flask, jsonify, request

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "feed"))
import scrape  # noqa: E402  (source FFVL / balisemeteo.com)
import windmorbihan  # noqa: E402  (source windmorbihan.com)
import windguru  # noqa: E402  (source windguru.cz, mondiale)
import meteocat  # noqa: E402  (source meteo.cat, réseau XEMA de Catalogne)
import kwind  # noqa: E402  (source kwind.app, WebSocket)
import ffvl_index  # noqa: E402  (catalogue géolocalisé des balises FFVL)
from cadence import observed_period, silence_after, thin_history, worst_gap  # noqa: E402
import duplicates  # noqa: E402  (fiches partageant un capteur physique)
import activity  # noqa: E402  (vie de l'activité en direct)
import freshness  # noqa: E402  (en direct, à relire, hors ligne)
import schedule  # noqa: E402  (quand relire une balise)

PORT = 7110
HOME = Path.home()
CONFIG_PATH = HOME / "xklip" / "config" / "livexwind.json"
DATA_DIR = HOME / "xklip" / "data"
TOKENS_PATH = DATA_DIR / "livexwind_tokens.json"
STATE_PATH = DATA_DIR / "livexwind_state.json"

APNS_HOST = "https://api.push.apple.com"   # production : l'environnement des builds TestFlight
JWT_TTL = 40 * 60
DEFAULT_BALISE = {"id": 64, "code": "64", "name": "Pyla Pilat", "altitude": 55, "provider": "ffvl"}
PROVIDERS = ("ffvl", "wm", "wg", "mc", "kw")
BACKFILL_MIN_POINTS = 20
MAX_SLEEP = 60                  # la boucle ne dort jamais plus longtemps
VIEWED_FOR = 10 * 60            # l'app a lu le serveur il y a moins de ça : on la regarde
REFRESH_WORKERS = 4
CATALOGS_INTERVAL = 3600
PAGES_CLONE = DATA_DIR / "livexwind-pages"
PAGES_REMOTE = "https://github.com/XavierKain/livexwind.git"
PAGES_INTERVAL = 20 * 60        # on regroupe deux relevés par commit
# Miroir HTTPS public servi par nginx : c'est par là que passe l'Apple Watch,
# qui n'est pas sur Tailscale, et l'iPhone quand le VPN est coupé. Écriture de
# fichiers locaux, donc rien n'empêche de le rafraîchir à chaque relevé.
PUBLIC_DIR = Path("/var/www/livexwind")

logging.basicConfig(level=logging.INFO,
                    format="%(asctime)s [%(levelname)s] %(message)s",
                    datefmt="%Y-%m-%d %H:%M:%S")
log = logging.getLogger("livexwind")

app = Flask(__name__)
_lock = threading.Lock()
_jwt_cache = {"token": None, "ts": 0.0}
# Battement de la boucle de relève : c'est le seul moyen de distinguer
# « serveur debout » de « serveur qui relève encore ».
_pusher_beat = {"at": 0.0}
# Réveille la boucle sans attendre la fin de sa sieste : changer de spot ou
# lancer une activité doit se voir tout de suite.
_wake = threading.Event()
# Dernière lecture de l'app, dernière relève de chaque balise.
_viewed = {"at": 0.0}
_polled: dict = {}
_refresh_locks: dict = defaultdict(threading.Lock)
_refresh_pool = ThreadPoolExecutor(max_workers=REFRESH_WORKERS, thread_name_prefix="releve")
_map_pool = ThreadPoolExecutor(max_workers=6, thread_name_prefix="carte")


# --------------------------------------------------------------------------- io

def load_json(path: Path, default):
    try:
        return json.loads(path.read_text())
    except (FileNotFoundError, json.JSONDecodeError):
        return default


def save_json(path: Path, data):
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_suffix(path.suffix + ".tmp")
    tmp.write_text(json.dumps(data, ensure_ascii=False, indent=1))
    tmp.replace(path)


def write_atomic(path: Path, text: str):
    """Écrit d'un bloc. nginx sert ces fichiers pendant qu'on les réécrit : sans
    ce détour, un téléphone pouvait en lire une moitié et la jeter."""
    tmp = path.with_name(path.name + ".tmp")
    tmp.write_text(text)
    tmp.replace(path)


def feed_path(code, provider: str = "ffvl") -> Path:
    return DATA_DIR / f"livexwind_feed_{provider}_{code}.json"


def balise_code(balise: dict) -> str:
    """Identifiant chez la source : numérique partout sauf meteo.cat."""
    return str(balise.get("code") or balise["id"])


def balise_key(balise: dict) -> str:
    return f"{balise.get('provider', 'ffvl')}-{balise_code(balise)}"


def config() -> dict | None:
    cfg = load_json(CONFIG_PATH, None)
    if not cfg:
        return None
    if any(not cfg.get(k) for k in ("team_id", "apns_key_id", "apns_key_path", "bundle_id")):
        return None
    return cfg


# ------------------------------------------------------------------------- apns

def _b64(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode()


def apns_jwt(cfg: dict) -> str:
    """JWT ES256 pour APNs — signature au format brut R||S, pas DER."""
    now = time.time()
    if _jwt_cache["token"] and now - _jwt_cache["ts"] < JWT_TTL:
        return _jwt_cache["token"]

    key = serialization.load_pem_private_key(Path(cfg["apns_key_path"]).read_bytes(), password=None)
    header = _b64(json.dumps({"alg": "ES256", "kid": cfg["apns_key_id"]}, separators=(",", ":")).encode())
    payload = _b64(json.dumps({"iss": cfg["team_id"], "iat": int(now)}, separators=(",", ":")).encode())
    signing_input = f"{header}.{payload}".encode()

    der = key.sign(signing_input, ec.ECDSA(hashes.SHA256()))
    r, s = asym_utils.decode_dss_signature(der)
    raw = r.to_bytes(32, "big") + s.to_bytes(32, "big")

    token = f"{header}.{payload}.{_b64(raw)}"
    _jwt_cache.update(token=token, ts=now)
    return token


def apns_post(cfg: dict, token: str, payload: dict, push_type: str,
              topic_suffix: str = "", priority: str = "10") -> tuple[int, str]:
    headers = {
        "authorization": f"bearer {apns_jwt(cfg)}",
        "apns-topic": cfg["bundle_id"] + topic_suffix,
        "apns-push-type": push_type,
        "apns-priority": priority,
        "apns-expiration": str(int(time.time()) + 600),
    }
    with httpx.Client(http2=True, timeout=20) as client:
        resp = client.post(f"{APNS_HOST}/3/device/{token}", json=payload, headers=headers)
    return resp.status_code, resp.text


# --------------------------------------------------------------------- payloads

def iso_stamp(epoch: float | None = None) -> str:
    """Horodatage ISO à la seconde, en UTC — le format de tous nos flux."""
    moment = (datetime.fromtimestamp(epoch, timezone.utc) if epoch
              else datetime.now(timezone.utc))
    return moment.replace(microsecond=0).isoformat().replace("+00:00", "Z")


def iso_to_epoch(iso: str | None) -> float:
    if not iso:
        return time.time()
    try:
        return datetime.fromisoformat(iso.replace("Z", "+00:00")).timestamp()
    except ValueError:
        return time.time()


def secondary_wind(key: str) -> dict | None:
    """Ligne d'appoint pour l'écran verrouillé, lue dans le flux déjà suivi."""
    provider, _, code = key.partition("-")
    feed = load_json(feed_path(code, provider), None)
    if not feed:
        return None
    reading = feed.get("current") or {}
    if reading.get("avg") is None and reading.get("gust") is None:
        return None
    return {
        "name": (feed.get("balise") or {}).get("name") or code,
        "averageKmh": reading.get("avg") or 0.0,
        "gustKmh": reading.get("gust") or 0.0,
        "directionDegrees": reading.get("dir") or 0,
        "isOffline": feed_freshness(feed) == freshness.OFFLINE,
    }


def observed_at(feed: dict) -> float | None:
    """Dernière lecture réussie de la source, qu'elle ait rapporté du neuf ou non."""
    stamp = feed.get("checkedAt") or feed.get("generatedAt")
    return iso_to_epoch(stamp) if stamp else None


def reading_at(feed: dict) -> float | None:
    stamp = (feed.get("current") or {}).get("t")
    return iso_to_epoch(stamp) if stamp else None


def feed_freshness(feed: dict) -> str:
    return freshness.judge(reading_at(feed), observed_at(feed),
                           freshness.silence_limit(feed), time.time())


def content_state(reading: dict, trend: list, unit: str, secondaries: list | None = None) -> dict:
    """Doit correspondre exactement à WindActivityAttributes.ContentState côté Swift."""
    return {
        "averageKmh": reading.get("avg") or 0.0,
        "gustKmh": reading.get("gust") or 0.0,
        "minKmh": reading.get("min") or 0.0,
        "directionDegrees": reading.get("dir") or 0,
        "directionLabel": reading.get("dirLabel") or "—",
        "temperature": reading.get("temp"),
        "readingEpoch": iso_to_epoch(reading.get("t")),
        "trendKmh": trend or [reading.get("avg") or 0.0],
        "unitRaw": unit,
        "secondaries": secondaries or None,
    }


def update_payload(state: dict, stale_epoch: float) -> dict:
    return {"aps": {"timestamp": int(time.time()),
                    "event": "update",
                    "content-state": state,
                    "stale-date": int(stale_epoch),
                    "relevance-score": 100}}


def end_payload(state: dict) -> dict:
    """Ferme une activité, et la retire aussitôt de l'écran verrouillé."""
    now = int(time.time())
    return {"aps": {"timestamp": now, "event": "end",
                    "content-state": state, "dismissal-date": now}}


def start_payload(state: dict, balise_name: str, balise_id: int, key: str,
                  stale_epoch: float) -> dict:
    # Pas de bloc "alert" : l'activité doit apparaître sans bannière de notification.
    return {"aps": {"timestamp": int(time.time()),
                    "event": "start",
                    "attributes-type": "WindActivityAttributes",
                    "attributes": {"baliseName": balise_name, "baliseID": balise_id,
                                   "baliseKey": key},
                    "content-state": state,
                    "stale-date": int(stale_epoch),
                    "relevance-score": 100}}


def alert_payload(title: str, body: str) -> dict:
    return {"aps": {"alert": {"title": title, "body": body},
                    "sound": "default",
                    "interruption-level": "time-sensitive"}}


# ------------------------------------------------------------------------ store

def tokens() -> dict:
    return load_json(TOKENS_PATH, {"update": [], "start": [], "device": [], "prefs": {}})


def activity_tokens(key: str) -> list:
    """Jetons de l'activité lancée pour cette balise.

    Une activité affiche un titre figé, celui de sa balise. Un jeton sans balise
    ne dit pas où pousser : il ne reçoit rien.
    """
    return [e for e in tokens().get("update", [])
            if isinstance(e, dict) and e.get("token") and e.get("balise") == key]


def current_activity() -> dict | None:
    return tokens().get("prefs", {}).get("activity")


def set_activity(value: dict | None):
    with _lock:
        data = tokens()
        data.setdefault("prefs", {})["activity"] = value
        save_json(TOKENS_PATH, data)


def register_activity(token: str, balise: str, secondaries: list, activity_id: str | None):
    """Une seule activité vit à la fois : les jetons des spots précédents partent."""
    with _lock:
        data = tokens()
        prefs = data.setdefault("prefs", {})
        prefs["activity"] = activity.registered(prefs.get("activity"), balise, secondaries,
                                                activity_id, time.time())
        kept = [e for e in data.get("update", [])
                if isinstance(e, dict) and e.get("balise") == balise and e.get("token") != token]
        kept.append({"token": token, "balise": balise})
        data["update"] = kept[-3:]
        save_json(TOKENS_PATH, data)


def put_token(kind: str, value: str):
    with _lock:
        data = tokens()
        bucket = data.setdefault(kind, [])
        if value not in bucket:
            bucket.append(value)
            data[kind] = bucket[-5:]   # un token change à chaque nouvelle activité
        save_json(TOKENS_PATH, data)


def drop_token(kind: str, value: str):
    with _lock:
        data = tokens()
        data[kind] = [t for t in data.get(kind, [])
                      if not (t == value or (isinstance(t, dict) and t.get("token") == value))]
        save_json(TOKENS_PATH, data)


def set_prefs(prefs: dict):
    with _lock:
        data = tokens()
        data.setdefault("prefs", {}).update({k: v for k, v in prefs.items() if v is not None})
        save_json(TOKENS_PATH, data)


def tracked_balises() -> tuple[list, int]:
    """Balises suivies, et identifiant de celle qui déclenche les push."""
    prefs = tokens().get("prefs", {})
    balises = prefs.get("balises") or [DEFAULT_BALISE]
    for b in balises:
        if b.get("provider") not in PROVIDERS:
            b["provider"] = "ffvl"
        b.setdefault("code", str(b["id"]))
    ids = {b["id"] for b in balises}
    selected = prefs.get("selected")
    if selected not in ids:
        selected = balises[0]["id"]
    return balises, selected


# -------------------------------------------------------------------------- api

def stale_feeds(balises: list, hours: float = 1.0) -> list:
    """Flux qu'on n'a pas pu réécrire depuis longtemps.

    Une source qui cesse de répondre ne casse rien de visible : le flux garde
    son dernier relevé, l'API reste verte, et l'app affiche une courbe qui ne
    bouge plus. windguru nous a fermé son API le 25/09/2026 et ça n'a été vu
    que quatorze jours plus tard. Ce que `pusher_age` fait pour la boucle, ceci
    le fait pour chaque source.
    """
    figes = []
    for balise in balises:
        feed = cached_feed(balise.get("provider", "ffvl"), balise_code(balise))
        stored = feed.get("generatedAt")
        if not stored:
            continue
        age = (time.time() - iso_to_epoch(stored)) / 3600
        if age >= hours:
            figes.append({"balise": balise_key(balise),
                          "stored_hours_ago": round(age, 1),
                          "last_check": feed.get("checkedAt")})
    return sorted(figes, key=lambda e: -e["stored_hours_ago"])


@app.route("/api/health")
def health():
    state = load_json(STATE_PATH, {})
    data = tokens()
    balises, selected = tracked_balises()
    return jsonify({"ok": True,
                    "apns_configured": bool(config()),
                    "tokens": {k: len(v) for k, v in data.items() if isinstance(v, list)},
                    "balises": [b["id"] for b in balises],
                    "selected": selected,
                    "activity": current_activity(),
                    "last_reading": state.get("last_reading"),
                    "last_push": state.get("last_push"),
                    "pusher_age": round(time.time() - _pusher_beat["at"], 1)
                                  if _pusher_beat["at"] else None,
                    # Une boucle vivante ne suffit pas : encore faut-il que les
                    # sources répondent, et que les flux avancent.
                    "sources": {"wg": windguru.status()},
                    "stale_feeds": stale_feeds(balises),
                    "windguru_index": windguru.index_progress(),
                    "ffvl_index": ffvl_index.progress()})


@app.route("/api/wind")
def wind():
    tracked, selected = tracked_balises()
    code = request.args.get("balise")
    provider = request.args.get("provider")
    if not code:
        match = next((b for b in tracked if b["id"] == selected), None) or {}
        code, provider = balise_code(match), match.get("provider", "ffvl")
    if provider not in PROVIDERS:
        match = next((b for b in tracked if balise_code(b) == code), None) or {}
        provider = match.get("provider", "ffvl")
    if not re.fullmatch(r"[A-Za-z0-9]{1,40}", code):
        return jsonify({"error": "code invalide"}), 400

    _viewed["at"] = time.time()
    balise = next((b for b in tracked if balise_code(b) == code
                   and b.get("provider") == provider), None)
    # Une balise qu'on ne suit pas se lit aussi : c'est sa page, ouverte depuis
    # la carte. KWind n'a pas d'autre chemin que celui-ci jusqu'au téléphone.
    balise = balise or {"id": handle_for(code), "code": code, "provider": provider}
    return jsonify(refresh_on_demand(balise) or {"error": "pas encore de relevé"})


def handle_for(code: str) -> int:
    """Identifiant numérique dérivé du code : même calcul que `Balise.handle` côté Swift."""
    if code.isdigit():
        return int(code)
    if len(code) <= 8:
        return int(code, 36)
    value = 2_166_136_261
    for byte in code.encode():
        value = ((value ^ byte) * 16_777_619) & 0xFFFFFFFF
    return value


def refresh_on_demand(balise: dict) -> dict | None:
    """Relit la balise si un nouveau relevé est attendu, sinon rend sa copie.

    La boucle ne relit les spots non affichés que toutes les 5 à 10 minutes. En
    ouvrir un montrait donc un vent déjà vieux, le temps que quelqu'un y retourne.
    """
    key = balise_key(balise)
    feed = cached_feed(balise.get("provider", "ffvl"), balise_code(balise))
    polled = max(_polled.get(key, 0), observed_at(feed) or 0)
    if schedule.is_due_on_demand(balise.get("provider", "ffvl"), feed.get("period") or 600,
                                 reading_at(feed), polled, time.time()):
        fresh = refresh_feed(balise)
        if fresh:
            publish_feed(key, fresh)
            return fresh
    return feed or None


@app.route("/api/overview")
def overview():
    """Tous les spots suivis en une seule réponse : la liste « Mes spots »."""
    _viewed["at"] = time.time()
    tracked, _ = tracked_balises()
    return jsonify(overview_payload(tracked))


def catalog_for(provider: str) -> list:
    """Catalogue de stations d'une source, avec leurs positions quand elles existent."""
    if provider == "wg":
        return list(windguru.load_index().get("stations", {}).values())
    if provider == "ffvl":
        return ffvl_index.stations()
    if provider == "mc":
        return meteocat.stations()
    if provider == "kw":
        return kwind.stations()
    if provider == "wm":
        return windmorbihan.sensors()
    return []


def nearby_in(stations: list, lat: float, lon: float,
              radius_km: float = 60, limit: int = 30) -> list:
    """Stations les plus proches d'un point, triées par distance.

    Générique : toutes les sources dont le catalogue porte des coordonnées en
    profitent, pas seulement windguru comme au départ.
    """
    import math

    def distance_km(lat1, lon1, lat2, lon2):
        r = 6371.0
        p1, p2 = math.radians(lat1), math.radians(lat2)
        dp, dl = math.radians(lat2 - lat1), math.radians(lon2 - lon1)
        a = math.sin(dp / 2) ** 2 + math.cos(p1) * math.cos(p2) * math.sin(dl / 2) ** 2
        return 2 * r * math.asin(min(1.0, math.sqrt(a)))

    hits = []
    for station in stations:
        s_lat, s_lon = station.get("lat"), station.get("lon")
        if s_lat is None or s_lon is None:
            continue
        km = distance_km(lat, lon, s_lat, s_lon)
        if km <= radius_km:
            hits.append({**station, "km": round(km, 1)})
    hits.sort(key=lambda s: s["km"])
    return hits[:limit]


def search_in(provider: str, query: str, limit: int = 40) -> list:
    if provider == "ffvl":
        return ffvl_index.search(query, limit)
    if provider == "wg":
        return windguru.search(query, limit)
    if provider == "mc":
        return meteocat.search(query, limit)
    if provider == "kw":
        return kwind.search(query, limit)
    return []


@app.route("/api/sensors")
def sensors():
    """Capteurs d'une source, par nom ou autour d'un point.

    windmorbihan publie une liste complète et courte, qu'on renvoie telle quelle.
    Les autres sources comptent des centaines ou des milliers de stations : on
    interroge alors le catalogue qu'on tient de notre côté.
    """
    provider = request.args.get("provider", "wm")
    query = (request.args.get("q") or "").strip()
    lat, lon = request.args.get("lat"), request.args.get("lon")

    if provider == "wm":
        try:
            return jsonify({"provider": "wm", "sensors": windmorbihan.sensors()})
        except Exception as exc:
            log.warning("liste des capteurs windmorbihan indisponible : %s", exc)
            return jsonify({"provider": "wm", "sensors": []}), 502

    if provider not in PROVIDERS:
        return jsonify({"error": "source inconnue"}), 400

    if lat and lon:
        try:
            hits = nearby_in(catalog_for(provider), float(lat), float(lon),
                             radius_km=float(request.args.get("radius", 60)))
        except (TypeError, ValueError):
            hits = []
    else:
        hits = search_in(provider, query) if query else []

    payload = {"provider": provider, "sensors": hits}
    if provider == "wg":
        payload["index"] = windguru.index_progress()
    return jsonify(payload)


# Relevés groupés, chaque source avec sa propre heure : un échec chez l'une ne
# doit pas faire passer les siens pour relus à l'instant.
_bulk: dict = {"kw": {"data": {}, "ts": 0.0, "tried": 0.0},
               "wm": {"data": {}, "ts": 0.0, "tried": 0.0}}
_bulk_lock = threading.Lock()
# Empreintes des capteurs (brut, température, pression), remplies au passage des
# relevés groupés : c'est ce qui permet de reconnaître deux fiches d'un même
# anémomètre.
_map_prints: dict = {}
MAP_LIVE_TTL = 60
# Lectures à l'unité, pour les sources sans relevé groupé. Gardées en mémoire et
# remplies en tâche de fond : la carte répond vite, et la complète au passage
# suivant. Clé → (heure de lecture, relevé ou None si la station ne dit rien).
_single: dict = {}
_single_pending: set = set()
SINGLE_TTL = {"wg": 15 * 60, "ffvl": 10 * 60}
SINGLE_BUDGET = {"wg": 5, "ffvl": 5}    # lectures lancées par appel, au plus
MAP_WG_DAILY = 2500                     # au-delà, windguru est réservé aux spots suivis
MAP_WAIT = 3.5                          # secondes laissées à ces lectures
FORGET_AFTER = 6 * 3600                 # au-delà, un flux oublié n'apprend rien


def live_snapshot() -> dict:
    """{clé: (heure de lecture, relevé)} pour les sources qui livrent tout d'un bloc."""
    def read_kw():
        found = kwind.live_all_detailed()
        for code, entry in found.items():
            _map_prints[f"kw-{code}"] = entry["fingerprint"]
        return {code: entry["reading"] for code, entry in found.items()}

    with _bulk_lock:
        for provider, reader in (("kw", read_kw), ("wm", windmorbihan.live_all)):
            slot = _bulk[provider]
            if time.time() - slot["tried"] < MAP_LIVE_TTL:
                continue
            slot["tried"] = time.time()
            try:
                found = reader()
            except Exception as exc:
                log.warning("relevés groupés %s indisponibles : %s", provider, exc)
                continue
            if found:
                slot.update(data=found, ts=time.time())
        return {f"{provider}-{code}": (slot["ts"], reading)
                for provider, slot in _bulk.items()
                for code, reading in slot["data"].items()}


def read_single(provider: str, code: str):
    """Lit une station pour la carte, hors de la requête qui l'a demandée."""
    key = f"{provider}-{code}"
    try:
        if provider == "wg":
            answered, reading = windguru.read(int(code))
        else:
            parsed = scrape.parse(scrape.fetch(int(code)), int(code))["reading"]
            answered = not parsed["stale"]
            reading = parsed if parsed.get("t") and parsed.get("avg") is not None else None
        if answered:
            _single[key] = (time.time(), reading)
    except Exception as exc:
        log.debug("carte : %s illisible (%s)", key, exc)
    finally:
        _single_pending.discard(key)


def cached_feed(provider: str, code: str) -> dict:
    """Flux déjà connu : celui d'une balise suivie, sinon vide."""
    return load_json(feed_path(code, provider), None) or {}


@app.route("/api/map")
def map_stations():
    """Toutes les balises connues autour d'un point, toutes sources confondues.

    C'est ce que consomme l'onglet Carte : on ne veut pas y choisir sa source
    avant de savoir ce qui existe là où on est.
    """
    try:
        lat, lon = float(request.args["lat"]), float(request.args["lon"])
    except (KeyError, TypeError, ValueError):
        return jsonify({"error": "lat et lon requis"}), 400

    radius = min(float(request.args.get("radius", 60)), 300)
    limit_per_source = int(request.args.get("limit", 40))

    stations = []
    for provider in PROVIDERS:
        try:
            hits = nearby_in(catalog_for(provider), lat, lon, radius_km=radius, limit=limit_per_source)
        except Exception as exc:
            log.warning("carte : source %s indisponible (%s)", provider, exc)
            continue
        for hit in hits:
            stations.append({"provider": provider,
                             "code": str(hit.get("code") or hit.get("id")),
                             "name": hit.get("name"),
                             "lat": hit.get("lat"), "lon": hit.get("lon"),
                             "altitude": hit.get("altitude"), "km": hit.get("km")})

    stations.sort(key=lambda s: s["km"])

    # On habille les balises de leur vent du moment : la lecture la plus récente
    # entre le relevé groupé, le flux des balises suivies et les lectures à
    # l'unité. Celles-ci sont plafonnées, pour ne pas transformer un déplacement
    # de carte en rafale de requêtes chez les sources.
    _viewed["at"] = time.time()
    bulk = live_snapshot()
    budget = dict(SINGLE_BUDGET)
    source = windguru.status()
    if not source["ok"] or source["calls_today"] > MAP_WG_DAILY:
        budget["wg"] = 0
    jobs = []
    for station in stations:
        provider, code = station["provider"], station["code"]
        key = f"{provider}-{code}"
        if provider not in budget or key in _single_pending or budget[provider] <= 0:
            continue
        feed_seen = observed_at(cached_feed(provider, code)) or 0
        seen = max(feed_seen, (_single.get(key) or (0, None))[0])
        if time.time() - seen < SINGLE_TTL[provider]:
            continue
        budget[provider] -= 1
        _single_pending.add(key)
        jobs.append(_map_pool.submit(read_single, provider, code))
    if jobs:
        wait(jobs, timeout=MAP_WAIT)

    for station in stations:
        key = f"{station['provider']}-{station['code']}"
        feed = cached_feed(station["provider"], station["code"])
        sightings = [bulk.get(key), _single.get(key)]
        if feed:
            sightings.append((observed_at(feed) or 0, feed.get("current")))
        sightings = [(seen, r) for seen, r in filter(None, sightings)
                     if time.time() - seen < FORGET_AFTER]
        if not sightings:
            continue            # jamais lue : la carte le dit, sans parler de panne

        # « polled » sans « current » : on a regardé, la station ne dit rien.
        station["polled"] = iso_stamp(max(seen for seen, _ in sightings))
        readings = [r for _, r in sightings if r and r.get("t")]
        if not readings:
            continue
        reading = max(readings, key=lambda r: iso_to_epoch(r["t"]))
        station["current"] = {"avg": reading.get("avg"), "gust": reading.get("gust"),
                              "dir": reading.get("dir"), "t": reading.get("t"),
                              "temp": reading.get("temp"), "pressure": reading.get("pressure")}
        # La cadence mesurée, quand on suit déjà la balise : sans elle, l'app
        # doit deviner, et une station Windguru qui publie aux 10 min était
        # grisée à tort au bout de 3.
        if feed.get("period"):
            station["period"] = feed["period"]
        if feed.get("silence"):
            station["silence"] = feed["silence"]

    # Plusieurs fiches décrivent parfois le même anémomètre — vu à Tarifa, où
    # quatre balises de deux réseaux publient la mesure d'un unique capteur avec
    # des corrections différentes. On les regroupe et on désigne la plus proche
    # de la mesure brute.
    for station in stations:
        key = f"{station['provider']}-{station['code']}"
        print_ = dict(_map_prints.get(key) or {})
        current = station.get("current") or {}
        print_.setdefault("t", current.get("t"))
        # Les sources non groupées apportent leur empreinte par le relevé lui-même.
        if print_.get("temp") is None:
            print_["temp"] = current.get("temp")
        if print_.get("pressure") is None:
            print_["pressure"] = current.get("pressure")
        station["_print"] = {
            "lat": station.get("lat"), "lon": station.get("lon"),
            "t": print_.get("t"),
            "temp": print_.get("temp"),
            "pressure": print_.get("pressure"),
            "raw_avg": print_.get("raw_avg"),
            "raw_gust": print_.get("raw_gust"),
            "offset": print_.get("offset"),
            "name": station.get("name"),
        }

    grouped = duplicates.group([s["_print"] for s in stations])
    for station, print_ in zip(stations, grouped):
        station.pop("_print", None)
        if print_.get("sensor_group"):
            station["sensorGroup"] = print_["sensor_group"]
            station["isPrimary"] = bool(print_.get("is_primary"))
            station["sensorCount"] = print_.get("sensor_count")
        if print_.get("offset") is not None:
            station["offset"] = print_["offset"]

    # Des lectures encore en route : l'app sait qu'il vaut la peine de redemander.
    return jsonify({"stations": stations, "radius": radius, "pending": len(_single_pending)})


@app.route("/api/balises", methods=["GET", "POST"])
def balises():
    """Liste des balises suivies, et celle qui déclenche les push.

    C'est par là que l'app fait connaître son catalogue au serveur : sans elle,
    une balise ajoutée sur le téléphone n'est jamais relevée, et le serveur
    continue de pousser le spot sélectionné la fois d'avant.
    """
    if request.method == "GET":
        tracked, selected = tracked_balises()
        return jsonify({"balises": tracked, "selected": selected})

    body = request.get_json(silent=True) or {}
    cleaned = []
    for b in body.get("balises") or []:
        try:
            balise_id = int(b["id"])
        except (KeyError, TypeError, ValueError):
            continue
        provider = b.get("provider")
        cleaned.append({"id": balise_id,
                        "code": str(b.get("code") or balise_id),
                        "name": b.get("name") or f"Balise {balise_id}",
                        "altitude": b.get("altitude"),
                        "provider": provider if provider in PROVIDERS else "ffvl"})
    if not cleaned:
        return jsonify({"error": "liste vide ou invalide"}), 400

    set_prefs({"balises": cleaned, "selected": body.get("selected") or cleaned[0]["id"]})
    # Republié tout de suite : l'Apple Watch lit ce pointeur pour savoir quel
    # spot afficher, et la boucle de relevés peut dormir plusieurs minutes.
    publish_pointer()
    _wake.set()
    log.info("balises suivies : %s (sélectionnée %s)",
             [b["id"] for b in cleaned], body.get("selected"))
    return jsonify({"ok": True})


@app.route("/api/live-activity/register", methods=["POST"])
def la_register():
    body = request.get_json(silent=True) or {}
    token = (body.get("token") or "").strip()
    kind = body.get("kind", "update")
    if not token or kind not in ("update", "start"):
        return jsonify({"error": "token ou kind invalide"}), 400

    if kind == "update":
        balise = body.get("balise")
        if not balise:
            return jsonify({"error": "balise manquante"}), 400
        register_activity(token, balise, body.get("secondaries") or [], body.get("activity"))
        _wake.set()
        log.info("activité en direct sur %s (jeton %s…, appoints %s)",
                 balise, token[:8], body.get("secondaries") or "aucun")
    else:
        put_token(kind, token)
        log.info("token %s enregistré (%s…)", kind, token[:8])

    set_prefs({"unit": body.get("unit")})
    return jsonify({"ok": True})


@app.route("/api/live-activity/stop", methods=["POST"])
def la_stop():
    """Arrêt demandé : plus de jeton, et surtout plus de relance."""
    with _lock:
        data = tokens()
        data["update"] = []
        data.setdefault("prefs", {})["activity"] = None
        save_json(TOKENS_PATH, data)
    log.info("activité en direct arrêtée depuis l'app")
    return jsonify({"ok": True})


@app.route("/api/device/register", methods=["POST"])
def device_register():
    body = request.get_json(silent=True) or {}
    token = (body.get("token") or "").strip()
    if not token:
        return jsonify({"error": "token manquant"}), 400
    put_token("device", token)
    log.info("token appareil enregistré (%s…)", token[:8])
    return jsonify({"ok": True})


@app.route("/api/alerts", methods=["POST"])
def alerts():
    """Seuils d'une balise. Les conditions n'étant pas les mêmes d'un spot à
    l'autre, chaque balise a son propre jeu de réglages."""
    body = request.get_json(silent=True) or {}
    key = body.get("balise")
    if not key:
        return jsonify({"error": "balise manquante"}), 400

    with _lock:
        data = tokens()
        prefs = data.setdefault("prefs", {})
        by_balise = prefs.setdefault("alerts_by_balise", {})
        by_balise[key] = body.get("alerts") or {}
        if body.get("unit"):
            prefs["unit"] = body["unit"]
        prefs.pop("alerts", None)   # ancien réglage global
        save_json(TOKENS_PATH, data)

    log.info("seuils de %s : %s", key, body.get("alerts"))
    return jsonify({"ok": True})


@app.route("/")
def index():
    return jsonify({"service": "livexwind", "port": PORT,
                    "endpoints": ["/api/health", "/api/wind?balise=<id>", "/api/overview",
                                  "/api/map", "/api/balises",
                                  "/api/live-activity/register", "/api/live-activity/stop",
                                  "/api/device/register", "/api/alerts"]})


# ----------------------------------------------------------------------- pusher

def refresh_feed(balise: dict) -> dict | None:
    """Relève une balise et met son flux à jour, quelle que soit sa source.

    On note aussi l'heure de la tentative. Une source qui cesse complètement de
    répondre laisse sinon un flux que plus rien ne date : le relevé y garde son
    heure d'origine, `generatedAt` celle du dernier succès, et l'app ne peut pas
    distinguer « balise muette » de « on n'a pas encore regardé ». `checkedAt`
    répond à la seule question qui compte : quand a-t-on regardé pour la
    dernière fois, et qu'a-t-on vu ?
    """
    provider = balise.get("provider", "ffvl")
    key = balise_key(balise)
    path = feed_path(balise_code(balise), provider)
    readers = {"wm": _refresh_wm, "wg": _refresh_wg, "mc": _refresh_mc, "kw": _refresh_kw}
    asked = time.time()

    # La boucle et l'app peuvent demander la même balise au même instant : la
    # seconde attend la réponse de la première au lieu de reposer la question.
    with _refresh_locks[key]:
        stored = load_json(path, {})
        if _polled.get(key, 0) >= asked:
            return stored or None
        try:
            feed = readers.get(provider, _refresh_ffvl)(balise)
        except SourceDown as exc:
            log.debug("balise %s : source injoignable (%s)", key, exc)
            feed = None
        finally:
            _polled[key] = time.time()

        # Source injoignable : on n'a rien vu, donc on ne date rien. Noter une
        # lecture ici faisait déclarer « hors ligne » une balise bien vivante.
        if not feed:
            return None
        # `generatedAt` inchangé : elle a répondu, sans rien de neuf à stocker.
        if feed.get("generatedAt") == stored.get("generatedAt"):
            feed = {**feed, "checkedAt": iso_stamp()}
            save_json(path, feed)
        return feed


class SourceDown(Exception):
    """La source n'a pas répondu : cela ne dit rien de la balise."""


def _refresh_ffvl(balise: dict) -> dict | None:
    """balisemeteo.com : scraping, avec une seconde chance si la page est masquée."""
    balise_id = int(balise_code(balise))
    path = feed_path(balise_id, "ffvl")
    parsed = None
    for _ in range(2):
        try:
            parsed = scrape.parse(scrape.fetch(balise_id), balise_id)
        except Exception as exc:
            log.warning("balise %s : scraping impossible (%s)", balise_id, exc)
            raise SourceDown(str(exc)) from exc
        if not parsed["reading"]["stale"]:
            break
        log.info("balise %s : page masquée par le site — nouvel essai", balise_id)
        time.sleep(4)

    if parsed["reading"]["stale"]:
        raise SourceDown("page masquée")

    return _store_feed(path, parsed["balise"], parsed["reading"])


def _refresh_wm(balise: dict) -> dict | None:
    """windmorbihan.com : API JSON, plus d'historique au premier suivi
    et après une coupure de relève."""
    balise_id = int(balise_code(balise))
    path = feed_path(balise_id, "wm")
    try:
        reading = windmorbihan.latest(balise_id)
        info = windmorbihan.balise_info(balise_id)
    except Exception as exc:
        log.warning("balise wm %s : relevé indisponible (%s)", balise_id, exc)
        raise SourceDown(str(exc)) from exc

    if not reading or not info:
        return load_json(path, None)

    old = with_backfill(path, load_json(path, {}),
                        lambda: windmorbihan.history(balise_id), f"wm {balise_id}")

    return _store_feed(path, info, reading, previous=old)


def _refresh_wg(balise: dict) -> dict | None:
    """windguru.cz : API JSON ouverte, plus l'historique au premier suivi
    et après une coupure de relève."""
    balise_id = int(balise_code(balise))
    path = feed_path(balise_id, "wg")
    answered, reading = windguru.read(balise_id)
    if not answered:
        raise SourceDown(windguru.status().get("message") or "windguru")
    info = windguru.station(balise_id) if reading else None
    if not reading or not info:
        return load_json(path, None)

    old = with_backfill(path, load_json(path, {}),
                        lambda: windguru.history(balise_id), f"wg {balise_id}")

    return _store_feed(path, info, reading, previous=old)


def _refresh_mc(balise: dict) -> dict | None:
    """meteo.cat : page HTML semi-horaire, déjà en km/h et en UTC."""
    code = balise_code(balise)
    path = feed_path(code, "mc")
    reading = meteocat.latest(code)
    info = meteocat.station(code) if reading else None
    if not reading or not info:
        raise SourceDown("meteo.cat")

    old = with_backfill(path, load_json(path, {}),
                        lambda: meteocat.history(code), f"mc {code}")

    info = {**info, "id": balise["id"], "code": code}
    return _store_feed(path, info, reading, previous=old)


def _refresh_kw(balise: dict) -> dict | None:
    """kwind.app : relevé pris par WebSocket, en nœuds et déjà étalonné."""
    code = balise_code(balise)
    path = feed_path(code, "kw")
    answered, info, reading = kwind.read(code)
    if not answered:
        raise SourceDown("kwind")
    if not reading:
        return load_json(path, None)

    old = with_backfill(path, load_json(path, {}),
                        lambda: kwind.history(code), f"kw {code}")

    info = {**info, "id": balise["id"], "code": code}
    return _store_feed(path, info, reading, previous=old)


# Dernier trou pour lequel on a redemandé l'historique, par flux : on ne
# rappelle pas la source en boucle pour un creux qu'elle ne sait pas combler
# (station débranchée la nuit, par exemple).
_backfilled: dict = {}


def with_backfill(path: Path, old: dict, fetch, label: str) -> dict:
    """Complète l'historique quand il manque un morceau de courbe.

    Deux cas : le premier suivi d'une balise, où l'on part de rien, et la reprise
    après une interruption de relève, où la courbe garde un trou en plein milieu.
    Dans les deux cas on **fusionne** — remplacer effacerait tout ce qui avait été
    accumulé avant la coupure.

    Un trou donné ne vaut qu'une tentative : si la source ne sait pas le combler,
    le redemander à chaque tour ne ferait que la solliciter pour rien.
    """
    history = old.get("history") or []
    gap = worst_gap(history)
    if len(history) >= BACKFILL_MIN_POINTS and gap is None:
        return old

    seen = _backfilled.get(str(path))
    marker = int(gap) if gap else 0
    if seen == marker:
        return old
    _backfilled[str(path)] = marker

    backfill = fetch() or []
    if not backfill:
        return old
    merged = {s["t"]: s for s in history if s.get("t")}
    merged.update({s["t"]: s for s in backfill if s.get("t")})
    added = len(merged) - len(history)
    log.info("balise %s : historique complété (%d points repris, %d nouveaux)",
             label, len(backfill), added)
    return {**old, "history": sorted(merged.values(), key=lambda s: s["t"])}


def _store_feed(path: Path, info: dict, reading: dict, previous: dict | None = None) -> dict:
    old = previous if previous is not None else load_json(path, {})
    # Même relevé qu'à la lecture précédente : le flux garde sa date d'origine,
    # et `checkedAt` dira qu'on est repassé.
    if old.get("generatedAt") and (old.get("current") or {}).get("t") == reading.get("t") \
            and len(old.get("history") or []) == len(load_json(path, {}).get("history") or []):
        return old
    history = thin_history(scrape.merge_history(old.get("history", []), reading))
    payload = {"generatedAt": iso_stamp(),
               "balise": info,
               "current": reading,
               "period": observed_period(history),
               # Cadence et silence ne se déduisent pas du même écart : l'une
               # dit quand relire la balise, l'autre quand la déclarer muette.
               "silence": silence_after(history),
               "history": history}
    save_json(path, payload)
    return payload


def alerts_for(key: str, prefs: dict) -> dict:
    return (prefs.get("alerts_by_balise") or {}).get(key) or {}


def evaluate_alert(reading: dict, settings: dict, unit: str, state: dict):
    """Même logique que AlertEngine côté Swift : on ne notifie qu'au franchissement."""
    if not settings.get("enabled"):
        return None, state

    value = reading.get("gust") if settings.get("useGusts") else reading.get("avg")
    if value is None:
        return None, state

    factor = 1.0 if unit == "kmh" else 1 / 1.852
    symbol = "km/h" if unit == "kmh" else "nds"

    upper = settings.get("upperKmh", 25)
    lower = settings.get("lowerKmh", 10)

    # On compare la valeur telle qu'elle est affichée dans l'app : 24,0 km/h se lit
    # « 13 nds » et doit franchir un seuil réglé sur 13 nds (24,076 km/h en interne).
    shown_value = round(value * factor)
    is_above = bool(settings.get("upperEnabled")) and shown_value >= round(upper * factor)
    is_below = bool(settings.get("lowerEnabled")) and shown_value <= round(lower * factor)

    # Secteur de direction : on prévient quand le vent bascule dans la fenêtre attendue.
    center = settings.get("directionCenter", 270)
    spread = settings.get("directionSpread", 45)
    bearing = reading.get("dir")
    in_sector = False
    if settings.get("directionEnabled") and bearing is not None:
        delta = abs(int(bearing) - int(center)) % 360
        in_sector = min(delta, 360 - delta) <= spread

    was_above = state.get("was_above", False)
    was_below = state.get("was_below", False)
    was_in_sector = state.get("was_in_sector", False)
    state["was_above"], state["was_below"] = is_above, is_below
    state["was_in_sector"] = in_sector

    hour = datetime.now().astimezone().hour
    start, end = settings.get("startHour", 8), settings.get("endHour", 21)
    in_window = (start <= hour < end) if start <= end else (hour >= start or hour < end)
    if not in_window:
        return None, state

    cooldown = settings.get("cooldownMinutes", 45) * 60
    source = "Rafales" if settings.get("useGusts") else "Vent moyen"
    shown = f"{shown_value} {symbol}"
    direction = f"{reading.get('dirLabel') or '—'} {reading.get('dir') or 0}°"

    def ready(key):
        last = state.get(key)
        return last is None or (time.time() - last) >= cooldown

    if is_above and not was_above and ready("last_upper"):
        state["last_upper"] = time.time()
        return {"title": f"Ça monte 🪁 {shown}",
                "body": f"{source} au-dessus de {round(upper * factor)} {symbol} · {direction}"}, state

    if is_below and not was_below and ready("last_lower"):
        state["last_lower"] = time.time()
        return {"title": f"Ça tombe 🍃 {shown}",
                "body": f"{source} sous {round(lower * factor)} {symbol} · {direction}"}, state

    if in_sector and not was_in_sector and ready("last_direction"):
        state["last_direction"] = time.time()
        low = (int(center) - int(spread)) % 360
        high = (int(center) + int(spread)) % 360
        return {"title": f"Le vent a tourné 🧭 {direction}",
                "body": f"Dans ton secteur {low}°–{high}° · {shown}"}, state

    return None, state


def push_activity(cfg: dict, feed: dict, balise: dict, state: dict) -> dict:
    """Pousse le relevé dans l'activité en direct, si elle porte sur cette balise."""
    key = balise_key(balise)
    pinned = current_activity()
    if not activity.wanted(pinned, key):
        return state

    data = tokens()
    unit = data.get("prefs", {}).get("unit", "kmh")
    reading = feed["current"]
    trend = [s["avg"] for s in feed.get("history", [])[-18:] if s.get("avg") is not None]
    # Péremption alignée sur le silence mesuré de la balise : iOS signale alors
    # l'activité de lui-même quand plus rien n'arrive.
    stale = iso_to_epoch(reading.get("t")) + max(freshness.silence_limit(feed), 300)
    name = feed["balise"].get("name") or balise.get("name") or "Balise"
    extras = [w for w in (secondary_wind(k) for k in pinned.get("secondaries") or []) if w]
    body = content_state(reading, trend, unit, secondaries=extras or None)

    if activity.should_relaunch(pinned, key, time.time(), state.get("last_start", 0)):
        return relaunch_activity(cfg, data, body, name, balise, stale, state)

    for entry in activity_tokens(key):
        token = entry["token"]
        code, text = apns_post(cfg, token, update_payload(body, stale),
                               "liveactivity", ".push-type.liveactivity")
        if code == 200:
            state["last_push"] = iso_stamp()
            continue
        log.warning("activité %s : jeton %s… refusé, %s %s", key, token[:8], code, text[:160])
        if code in (400, 410):
            drop_token("update", token)
            after = activity.after_refusal(current_activity(), key,
                                           len(activity_tokens(key)), time.time())
            if after and after.get("ended"):
                log.info("activité %s : fermée sur le téléphone, on n'y touche plus", key)
            set_activity(after)
    return state


def relaunch_activity(cfg: dict, data: dict, body: dict, name: str, balise: dict,
                      stale: float, state: dict) -> dict:
    """Relaie une activité qu'iOS s'apprête à couper, puis retire l'ancienne.

    Dans cet ordre : si la nouvelle est refusée, l'ancienne reste à l'écran.
    """
    key = balise_key(balise)
    state["last_start"] = time.time()
    started = False
    for token in data.get("start", []):
        code, text = apns_post(cfg, token,
                               start_payload(body, name, balise["id"], key, stale),
                               "liveactivity", ".push-type.liveactivity")
        log.info("activité %s : relance %s… → %s", key, token[:8], code)
        if code == 200:
            started = True
        else:
            log.warning("relance refusée : %s", text[:160])
            if code in (400, 410):
                drop_token("start", token)
    if not started:
        return state

    for entry in activity_tokens(key):
        apns_post(cfg, entry["token"], end_payload(body),
                  "liveactivity", ".push-type.liveactivity")
        drop_token("update", entry["token"])
    set_activity({**(current_activity() or {}), "started_at": time.time(), "id": None})
    return state


def push_alerts(cfg: dict, feed: dict, balise: dict, state: dict) -> dict:
    """Alertes de seuil d'une balise — évaluées même quand elle n'est pas affichée."""
    data = tokens()
    prefs = data.get("prefs", {})
    key = balise_key(balise)
    settings = alerts_for(key, prefs)
    if not settings.get("enabled"):
        return state

    reading = feed["current"]
    name = feed["balise"].get("name") or balise.get("name") or "Balise"
    latches = state.setdefault("alerts", {}).setdefault(key, {})

    # On ne réévalue pas deux fois le même relevé.
    if latches.get("reading") == reading.get("t"):
        return state
    latches["reading"] = reading.get("t")

    event, latches = evaluate_alert(reading, settings, prefs.get("unit", "kmh"), latches)
    state["alerts"][key] = latches
    if not event:
        return state

    for token in data.get("device", []):
        code, text = apns_post(cfg, token,
                               alert_payload(f"{name} · {event['title']}", event["body"]),
                               "alert")
        log.info("alerte %s (%s…) → %s : %s", name, token[:8], code, event["title"])
        if code in (400, 410):
            drop_token("device", token)
        elif code != 200:
            log.warning("alerte refusée : %s", text[:160])
    return state


def publish_public(feeds: dict):
    """Écrit les flux dans la racine nginx — immédiat, sans commit."""
    try:
        write_feed_files(PUBLIC_DIR, feeds)
        if time.time() - _catalogs["at"] > CATALOGS_INTERVAL:
            publish_catalogs()
            _catalogs["at"] = time.time()
    except OSError as exc:
        log.warning("miroir public indisponible : %s", exc)


_catalogs = {"at": 0.0}


def publish_feed(key: str, feed: dict):
    """Republie une seule balise, relue à la demande."""
    try:
        if (PUBLIC_DIR / f"balise-{key}.json").exists():
            write_atomic(PUBLIC_DIR / f"balise-{key}.json",
                         json.dumps(feed, ensure_ascii=False, separators=(",", ":")) + "\n")
            tracked, _ = tracked_balises()
            write_atomic(PUBLIC_DIR / "overview.json",
                         json.dumps(overview_payload(tracked), ensure_ascii=False) + "\n")
    except OSError as exc:
        log.warning("miroir public indisponible : %s", exc)


def overview_payload(balises: list, feeds: dict | None = None) -> dict:
    """La liste des spots avec leur vent, et de quoi juger s'il vaut encore.

    Un spot sans relevé y figure aussi : il disparaissait de la liste, ce qui
    laissait croire qu'il n'était plus suivi.
    """
    spots = []
    for balise in balises:
        key = balise_key(balise)
        feed = (feeds or {}).get(key) or cached_feed(balise.get("provider", "ffvl"),
                                                     balise_code(balise))
        info = feed.get("balise") or {}
        spots.append({
            "key": key,
            "id": balise["id"],
            "name": balise.get("name") or info.get("name"),
            "provider": balise.get("provider", "ffvl"),
            "code": balise_code(balise),
            "altitude": info.get("altitude") or balise.get("altitude"),
            "lat": info.get("lat"), "lon": info.get("lon"),
            "current": feed.get("current"),
            "period": feed.get("period"),
            "silence": feed.get("silence"),
            "generatedAt": feed.get("generatedAt"),
            "checkedAt": feed.get("checkedAt"),
        })
    return {"publishedAt": iso_stamp(), "spots": spots}


def publish_catalogs():
    """Publie les catalogues de stations pour que la recherche marche sans Tailscale.

    L'app les télécharge une fois et cherche en local : c'était la dernière
    fonction qui exigeait d'être sur le réseau privé.
    """
    catalogs = {
        "wg": [{"c": str(st["id"]), "n": st["name"], "a": st.get("lat"),
                "o": st.get("lon"), "e": st.get("altitude")}
               for st in windguru.load_index().get("stations", {}).values()],
        "mc": [{"c": st["code"], "n": st["name"], "a": None, "o": None,
                "e": st.get("altitude")} for st in meteocat.stations()],
        "kw": [{"c": st["code"], "n": st["name"], "a": st.get("lat"),
                "o": st.get("lon"), "e": st.get("altitude")} for st in kwind.stations()],
        "ffvl": [{"c": st["code"], "n": st["name"], "a": st.get("lat"),
                  "o": st.get("lon"), "e": st.get("altitude")} for st in ffvl_index.stations()],
    }
    for provider, stations in catalogs.items():
        if not stations:
            continue
        target = PUBLIC_DIR / f"stations-{provider}.json"
        payload = json.dumps({"stations": stations}, ensure_ascii=False, separators=(",", ":"))
        if not target.exists() or target.stat().st_size != len(payload.encode()):
            write_atomic(target, payload)
            log.info("catalogue %s publié (%d stations)", provider, len(stations))


def publish_pointer(docs: Path = PUBLIC_DIR):
    """Publie la balise affichée : c'est ainsi que l'Apple Watch sait quel spot
    montrer, sans dialoguer avec l'iPhone.

    L'unité voyage avec, parce que la complication de la montre tourne dans un
    processus à part et ne peut pas lire les réglages de l'app Watch.
    """
    balises, selected = tracked_balises()
    chosen = next((b for b in balises if b["id"] == selected), None)
    if not chosen:
        return
    try:
        docs.mkdir(parents=True, exist_ok=True)
        write_atomic(docs / "selected.json", json.dumps({
            "key": balise_key(chosen),
            "id": chosen["id"],
            "name": chosen.get("name"),
            "provider": chosen.get("provider", "ffvl"),
            "code": balise_code(chosen),
            "unit": tokens().get("prefs", {}).get("unit", "kmh"),
        }, ensure_ascii=False, indent=1) + "\n")
    except OSError as exc:
        log.warning("pointeur non publié : %s", exc)


def write_feed_files(docs: Path, feeds: dict):
    docs.mkdir(parents=True, exist_ok=True)
    for key, feed in feeds.items():
        write_atomic(docs / f"balise-{key}.json",
                     json.dumps(feed, ensure_ascii=False, separators=(",", ":")) + "\n")
    write_atomic(docs / "balises.json",
                 json.dumps({"balises": [f["balise"] for f in feeds.values()]},
                            ensure_ascii=False, indent=1) + "\n")

    # Vue d'ensemble en un seul fichier : la montre et la liste « Mes spots »
    # l'affichent sans télécharger un flux complet par balise.
    tracked, _ = tracked_balises()
    write_atomic(docs / "overview.json",
                 json.dumps(overview_payload(tracked, feeds), ensure_ascii=False, indent=1) + "\n")

    publish_pointer(docs)


def publish_to_pages(feeds: dict, state: dict) -> dict:
    """Publie les flux sur GitHub Pages, pour l'app quand elle est hors Tailscale.

    On passe par un clone dédié : le dépôt de travail ne doit pas être touché.
    """
    if time.time() - state.get("last_pages_push", 0) < PAGES_INTERVAL:
        return state

    try:
        if not (PAGES_CLONE / ".git").exists():
            subprocess.run(["git", "clone", "--depth", "1", PAGES_REMOTE, str(PAGES_CLONE)],
                           check=True, capture_output=True, timeout=120)

        docs = PAGES_CLONE / "docs"

        git = ["git", "-C", str(PAGES_CLONE), "-c", "credential.helper=store"]

        # On se recale sur l'amont avant d'écrire : ce clone est jetable, donc un
        # reset dur est sans risque et ne peut pas rester coincé dans un rebase
        # (contrairement à `pull --rebase`, qui s'était bloqué une fois).
        subprocess.run(git + ["rebase", "--abort"], capture_output=True, timeout=30)
        subprocess.run(git + ["fetch", "origin", "main"], check=True, capture_output=True, timeout=90)
        subprocess.run(git + ["reset", "--hard", "origin/main"], check=True, capture_output=True, timeout=30)

        write_feed_files(docs, feeds)

        subprocess.run(git + ["add", "docs"], check=True, capture_output=True, timeout=30)
        if subprocess.run(git + ["diff", "--cached", "--quiet"],
                          capture_output=True, timeout=30).returncode == 0:
            state["last_pages_push"] = time.time()
            return state

        subprocess.run(git + ["-c", "user.name=livexwind-bot",
                              "-c", "user.email=bot@users.noreply.github.com",
                              "commit", "-m", "flux: relevés balises"],
                       check=True, capture_output=True, timeout=30)
        subprocess.run(git + ["push"], check=True, capture_output=True, timeout=90)
        log.info("flux publiés sur GitHub Pages (%d balise(s))", len(feeds))
        state["last_pages_push"] = time.time()
    except subprocess.CalledProcessError as exc:
        log.warning("publication Pages échouée : %s", (exc.stderr or b"")[:200])
    except Exception as exc:
        log.warning("publication Pages échouée : %s", exc)
    return state


def migrate_legacy_feed():
    """Le flux d'avant le multi-balises n'était pas suffixé par l'identifiant."""
    target = feed_path(DEFAULT_BALISE["id"], "ffvl")
    if target.exists():
        return
    for legacy in (DATA_DIR / f"livexwind_feed_{DEFAULT_BALISE['id']}.json",
                   DATA_DIR / "livexwind_feed.json"):
        if legacy.exists():
            legacy.rename(target)
            log.info("ancien flux migré vers %s", target.name)
            return


def poll_plan(balises: list, selected: int, now: float) -> dict:
    """Heure de la prochaine relève de chaque balise suivie."""
    prefs = tokens().get("prefs", {})
    pinned = current_activity() or {}
    on_activity = set()
    if pinned.get("balise") and not pinned.get("ended"):
        on_activity = {pinned["balise"], *(pinned.get("secondaries") or [])}
    viewed = now - _viewed["at"] < VIEWED_FOR

    plan = {}
    for balise in balises:
        key = balise_key(balise)
        feed = cached_feed(balise.get("provider", "ffvl"), balise_code(balise))
        watch = schedule.level(balise["id"] == selected, key in on_activity,
                               bool(alerts_for(key, prefs).get("enabled")))
        plan[key] = schedule.next_poll(balise.get("provider", "ffvl"), feed.get("period") or 600,
                                       reading_at(feed), _polled.get(key, 0), now, watch,
                                       viewed=viewed or key in on_activity)
    return plan


def safe_refresh(balise: dict) -> dict | None:
    """Une source qui casse ne doit pas priver les autres de leur relève."""
    try:
        return refresh_feed(balise)
    except Exception as exc:
        log.exception("relève de %s abandonnée : %s", balise_key(balise), exc)
        return None


def pusher_tick() -> float:
    """Un tour : les balises dont l'heure est venue, leurs alertes, l'activité en
    direct, la publication. Renvoie l'attente avant le tour suivant."""
    cfg = config()
    if not cfg:
        log.warning("config APNs absente (%s) — nouvel essai dans 5 min", CONFIG_PATH)
        return 300

    state = load_json(STATE_PATH, {})
    balises, selected = tracked_balises()
    if not _polled:
        _polled.update(state.get("refreshed_at") or {})

    now = time.time()
    plan = poll_plan(balises, selected, now)
    due = [b for b in balises if plan[balise_key(b)] <= now + 1]
    # Ensemble, pas à la queue : une source lente retardait toutes les suivantes.
    fresh = dict(zip([balise_key(b) for b in due], _refresh_pool.map(safe_refresh, due)))

    feeds = {}
    pushed = state.setdefault("pushed", {})
    for balise in balises:
        key = balise_key(balise)
        # Une relève ratée laisse la copie en place : la balise ne disparaît pas
        # de la liste parce que sa source a toussé.
        feed = cached_feed(balise.get("provider", "ffvl"), balise_code(balise))
        if not feed.get("current"):
            continue
        feeds[key] = feed
        if not fresh.get(key):
            continue

        try:
            state = push_alerts(cfg, feed, balise, state)
        except Exception as exc:
            log.exception("échec des alertes sur %s : %s", key, exc)

        current_t = feed["current"].get("t")
        if not current_t or current_t == pushed.get(key):
            continue
        pushed[key] = current_t
        if balise["id"] == selected:
            state["last_reading"] = current_t
            log.info("balise %s : nouveau relevé %s, %s km/h",
                     key, current_t, feed["current"].get("avg"))
        try:
            state = push_activity(cfg, feed, balise, state)
        except Exception as exc:
            log.exception("échec du push : %s", exc)

    if feeds:
        publish_public(feeds)
        state = publish_to_pages(feeds, state)
    state["refreshed_at"] = {balise_key(b): _polled.get(balise_key(b), 0) for b in balises}
    save_json(STATE_PATH, state)

    now = time.time()
    upcoming = min(poll_plan(balises, selected, now).values(), default=now + MAX_SLEEP)
    return min(MAX_SLEEP, max(3, upcoming - now))


def pusher_loop():
    """Relève sans fin — et surtout : sans mourir.

    Un incident passager (écriture qui échoue sous la pression mémoire, source
    qui renvoie n'importe quoi) ne doit pas emporter le fil. Sans ce garde-fou
    la relève s'est arrêtée net le 12/09/2026 à 12h30 UTC, API toujours debout :
    l'app a continué de lire un flux figé, et la courbe de chaque balise s'est
    réduite à ses deux derniers points.
    """
    log.info("boucle pusher démarrée")
    while True:
        try:
            sleep_for = pusher_tick()
        except Exception as exc:
            log.exception("boucle pusher : tour abandonné (%s)", exc)
            sleep_for = 60
        _pusher_beat["at"] = time.time()
        _wake.wait(sleep_for)
        _wake.clear()


def windguru_index_loop():
    """Balaye lentement le catalogue windguru pour alimenter la recherche.

    Volontairement peu pressé : quelques dizaines de fiches par minute, reprise
    là où on s'était arrêté, et l'index sert dès le premier lot.
    """
    log.info("indexation windguru démarrée")
    while True:
        try:
            progress = windguru.index_progress()
            if progress["scanned"] >= progress["total"]:
                time.sleep(24 * 3600)
                continue
            windguru.index_step()
            progress = windguru.index_progress()
            if progress["scanned"] % 500 < 40:
                log.info("index windguru : %d stations sur %d identifiants balayés",
                         progress["indexed"], progress["scanned"])
        except Exception as exc:
            log.warning("indexation windguru : %s", exc)
            time.sleep(120)
        time.sleep(5)


def ffvl_index_loop():
    """Balaye le catalogue FFVL : les départements, puis la fiche de chaque balise.

    La FFVL réserve ses données ouvertes à qui détient une clé API ; en attendant
    d'en demander une, on reconstitue les positions à partir des pages publiques,
    lentement.
    """
    log.info("indexation FFVL démarrée")
    while True:
        try:
            progress = ffvl_index.progress()
            if progress["departments"] >= progress["total_departments"] and progress["queue"] == 0:
                time.sleep(7 * 24 * 3600)   # catalogue complet : on repasse dans une semaine
                continue
            ffvl_index.index_step()
            after = ffvl_index.progress()
            if after["indexed"] != progress["indexed"] and after["indexed"] % 100 < 25:
                log.info("index FFVL : %d balises situées, %d en attente",
                         after["indexed"], after["queue"])
        except Exception as exc:
            log.warning("indexation FFVL : %s", exc)
            time.sleep(300)
        time.sleep(5)


def main():
    DATA_DIR.mkdir(parents=True, exist_ok=True)
    migrate_legacy_feed()
    threading.Thread(target=pusher_loop, daemon=True).start()
    threading.Thread(target=windguru_index_loop, daemon=True).start()
    threading.Thread(target=ffvl_index_loop, daemon=True).start()
    log.info("API LiveXWind sur le port %d", PORT)
    app.run(host="0.0.0.0", port=PORT, debug=False, use_reloader=False)


if __name__ == "__main__":
    main()
