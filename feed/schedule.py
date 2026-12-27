#!/usr/bin/env python3
"""
Quand relire une balise.

Logique pure : le serveur donne ce qu'il sait d'une balise, on rend l'heure de
sa prochaine lecture. Deux contraintes opposées s'y arbitrent : être au plus près
du relevé, et ne pas se faire fermer la porte par la source (windguru l'a fait le
25/09/2026, pour un volume d'appels qui était le nôtre).
"""

from __future__ import annotations

CLOSE = "close"    # affichée dans l'app, ou portée par l'activité en direct
ALERT = "alert"    # un seuil est armé dessus
IDLE = "idle"      # suivie, sans plus : on garde sa courbe garnie

CATCH_UP = 8                 # marge après l'heure attendue du prochain relevé
FAST_WATCH = {"wm": 25, "wg": 45, "kw": 25}   # API JSON : on guette
UNWATCHED_WG = 120           # windguru, quand personne ne regarde l'app
LATE_RETRY = 45              # relevé en retard sur une source lente à lire
ALERT_INTERVAL = 120
IDLE_INTERVAL = {"wg": 600}
DEFAULT_IDLE = 300
DEAD_AFTER = 2 * 3600        # muette depuis longtemps : inutile d'insister
DEAD_INTERVAL = 180


def level(is_selected: bool, on_activity: bool, has_alerts: bool) -> str:
    if is_selected or on_activity:
        return CLOSE
    return ALERT if has_alerts else IDLE


def next_poll(provider: str, period: float, reading_at: float | None,
              polled_at: float, now: float, watch: str, viewed: bool = True) -> float:
    """Heure (epoch) de la prochaine lecture."""
    if not polled_at:
        return now

    if watch == IDLE:
        due = polled_at + max(period, IDLE_INTERVAL.get(provider, DEFAULT_IDLE))
    elif watch == ALERT:
        due = polled_at + max(period, ALERT_INTERVAL)
    elif provider in FAST_WATCH:
        step = FAST_WATCH[provider]
        if provider == "wg" and not viewed:
            step = UNWATCHED_WG
        due = polled_at + step
    else:
        # Source lue par scraping : on attend l'heure du relevé au lieu de guetter.
        expected = (reading_at or 0) + period + CATCH_UP
        due = expected if expected > polled_at else polled_at + LATE_RETRY

    if reading_at and now - reading_at > DEAD_AFTER:
        due = max(due, polled_at + DEAD_INTERVAL)
    return due


def is_due_on_demand(provider: str, period: float, reading_at: float | None,
                     polled_at: float, now: float) -> bool:
    """Quelqu'un ouvre cette balise : vaut-il la peine de la relire tout de suite ?

    Oui si un nouveau relevé est attendu, et si on ne vient pas déjà d'aller voir.
    """
    gap = FAST_WATCH.get(provider, LATE_RETRY)
    if reading_at and now - reading_at > DEAD_AFTER:
        gap = DEAD_INTERVAL
    if now - polled_at < gap:
        return False
    return reading_at is None or now >= reading_at + period + CATCH_UP
