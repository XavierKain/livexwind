#!/usr/bin/env python3
"""
Vie de l'activité en direct, vue du serveur.

Une activité appartient à **un** spot, celui pour lequel on l'a lancée. Elle ne
suit pas le spot affiché dans l'app. Jusqu'à la V2 le serveur confondait les
deux : dès qu'aucun jeton ne correspondait à la balise affichée, il en lançait
une nouvelle dessus, et recommençait toutes les heures (21 fois sur la seule
journée du 26/12/2026).

Désormais il ne relance que l'activité demandée, et seulement quand iOS s'apprête
à la couper. Une activité fermée à la main reste fermée.
"""

from __future__ import annotations

MAX_AGE = 7.5 * 3600     # iOS coupe une activité à 8 h : on la relaie juste avant
RETRY = 10 * 60          # après un push-to-start refusé


def wanted(activity: dict | None, key: str) -> bool:
    return bool(activity) and activity.get("balise") == key and not activity.get("ended")


def registered(previous: dict | None, balise: str, secondaries: list,
               activity_id: str | None, now: float) -> dict:
    """L'app annonce une activité en cours, ou un nouveau jeton pour la même."""
    previous = previous or {}
    same = (previous.get("balise") == balise
            and not previous.get("ended")
            and (activity_id is None or previous.get("id") in (None, activity_id)))
    return {"balise": balise,
            "secondaries": list(secondaries or [])[:2],
            "id": activity_id or (previous.get("id") if same else None),
            "started_at": previous.get("started_at") or now if same else now}


def should_relaunch(activity: dict | None, key: str, now: float,
                    last_attempt: float = 0) -> bool:
    if not wanted(activity, key):
        return False
    if now - (activity.get("started_at") or now) < MAX_AGE:
        return False
    return now - last_attempt >= RETRY


def after_refusal(activity: dict | None, key: str, tokens_left: int, now: float) -> dict | None:
    """APNs refuse le dernier jeton : l'activité n'existe plus sur le téléphone.

    Jeune, elle a été fermée à la main, et il ne faut pas la faire revenir. À
    l'approche des 8 h, c'est iOS qui l'a coupée : la relance s'en occupe.
    """
    if not wanted(activity, key) or tokens_left:
        return activity
    if now - (activity.get("started_at") or now) >= MAX_AGE:
        return activity
    return {**activity, "ended": True}
