#!/usr/bin/env python3
"""
Que vaut un relevé, au moment où on l'affiche ?

Une seule règle, partagée par le serveur et l'app (`Shared/Freshness.swift`).
Elle sépare deux choses que l'on confondait : une balise qui s'est tue, et une
copie que personne n'a relue. La première est une panne chez la source, la
seconde ne dit rien de la balise.

Sans dépendance, pour rester testable partout.
"""

from __future__ import annotations

LIVE = "live"            # le vent du moment
OUTDATED = "outdated"    # notre copie a vieilli, on n'a pas relu la balise
OFFLINE = "offline"      # on vient de regarder, elle ne publie plus
UNKNOWN = "unknown"      # aucun relevé

# Un verdict « muette » vaut le temps d'un quart d'heure. Au-delà, il faut
# retourner voir : une balise éteinte hier soir émet peut-être ce matin.
VERDICT_TTL = 15 * 60


def silence_limit(feed: dict) -> float:
    """Silence toléré avant de dire que la balise ne publie plus."""
    return feed.get("silence") or (feed.get("period") or 600) * 2 + 60


def judge(reading_at: float | None, observed_at: float | None,
          limit: float, now: float) -> str:
    """`reading_at` : heure du relevé. `observed_at` : dernière lecture réussie
    de la source, même si elle n'a rien rapporté de neuf."""
    if reading_at is None:
        return UNKNOWN
    if now - reading_at <= limit:
        return LIVE
    if observed_at is None or now - observed_at > max(limit, VERDICT_TTL):
        return OUTDATED
    return OFFLINE if observed_at - reading_at > limit else OUTDATED
