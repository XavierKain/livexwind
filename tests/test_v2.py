#!/usr/bin/env python3
"""
Règles de la V2 : fraîcheur d'un relevé, cadence de relève, vie de l'activité en
direct. Chaque test correspond à un défaut constaté, pas à une hypothèse.

    python3 -m unittest discover -s tests
"""

import json
import pathlib
import sys
import tempfile
import time
import unittest
from unittest import mock

ROOT = pathlib.Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "feed"))
sys.path.insert(0, str(ROOT / "server"))

import activity     # noqa: E402
import freshness    # noqa: E402
import schedule     # noqa: E402

try:
    import livexwind_server as server
except ImportError:      # flask, httpx… absents : les règles pures suffisent
    server = None

H = 3600


class FraicheurTests(unittest.TestCase):
    NOW = 1_000_000.0

    def judge(self, age, seen_ago, limit=600):
        return freshness.judge(None if age is None else self.NOW - age,
                               None if seen_ago is None else self.NOW - seen_ago,
                               limit, self.NOW)

    def test_releve_recent(self):
        self.assertEqual(self.judge(300, 10), freshness.LIVE)

    def test_vieille_copie_n_est_pas_une_panne(self):
        """L'app rouverte après deux heures : on n'a simplement pas relu."""
        self.assertEqual(self.judge(2 * H, 2 * H - 60), freshness.OUTDATED)

    def test_muette_quand_on_vient_de_regarder(self):
        self.assertEqual(self.judge(2 * H, 30), freshness.OFFLINE)

    def test_un_vieux_verdict_expire(self):
        """Muette hier soir : ce matin, il faut retourner voir avant de le dire."""
        self.assertEqual(self.judge(12 * H, 9 * H), freshness.OUTDATED)

    def test_sans_releve(self):
        self.assertEqual(self.judge(None, 10), freshness.UNKNOWN)


class CadenceDeReleveTests(unittest.TestCase):
    NOW = 1_000_000.0

    def test_jamais_lue(self):
        self.assertEqual(schedule.next_poll("wg", 60, None, 0, self.NOW, schedule.IDLE), self.NOW)

    def test_ffvl_attend_l_heure_du_releve(self):
        due = schedule.next_poll("ffvl", 600, self.NOW - 60, self.NOW, self.NOW, schedule.CLOSE)
        self.assertEqual(due, self.NOW - 60 + 600 + schedule.CATCH_UP)

    def test_une_balise_morte_n_est_pas_harcelee(self):
        due = schedule.next_poll("kw", 60, self.NOW - 99 * 24 * H, self.NOW, self.NOW, schedule.CLOSE)
        self.assertEqual(due - self.NOW, schedule.DEAD_INTERVAL)

    def test_volume_windguru_contenu(self):
        """Dix mille appels par jour nous ont valu un refus : on reste loin dessous."""
        def per_day(watch, viewed=False):
            step = schedule.next_poll("wg", 60, self.NOW, self.NOW, self.NOW, watch, viewed) - self.NOW
            return 86400 / step
        self.assertLessEqual(per_day(schedule.CLOSE) + 5 * per_day(schedule.IDLE), 1500)

    def test_relecture_a_la_demande(self):
        due = schedule.is_due_on_demand
        self.assertTrue(due("kw", 60, self.NOW - 200, self.NOW - 200, self.NOW))
        self.assertFalse(due("kw", 60, self.NOW - 200, self.NOW - 5, self.NOW))
        self.assertFalse(due("ffvl", 600, self.NOW - 200, self.NOW - 190, self.NOW))


class ActiviteTests(unittest.TestCase):
    NOW = 1_000_000.0

    def test_ne_concerne_que_son_spot(self):
        pinned = activity.registered(None, "wg-2667", [], "A", self.NOW - 10 * H)
        self.assertFalse(activity.should_relaunch(pinned, "wg-269", self.NOW))
        self.assertTrue(activity.should_relaunch(pinned, "wg-2667", self.NOW))

    def test_pas_de_relance_sans_demande(self):
        self.assertFalse(activity.should_relaunch(None, "wg-2667", self.NOW))

    def test_pas_de_relance_avant_l_heure(self):
        pinned = activity.registered(None, "wg-2667", [], "A", self.NOW - 2 * H)
        self.assertFalse(activity.should_relaunch(pinned, "wg-2667", self.NOW))

    def test_fermee_a_la_main_elle_ne_revient_pas(self):
        pinned = activity.registered(None, "wg-2667", [], "A", self.NOW - 2 * H)
        pinned = activity.after_refusal(pinned, "wg-2667", 0, self.NOW)
        self.assertTrue(pinned["ended"])
        self.assertFalse(activity.should_relaunch(pinned, "wg-2667", self.NOW + 24 * H))

    def test_un_nouveau_jeton_ne_rajeunit_pas_l_activite(self):
        first = activity.registered(None, "wg-2667", [], "A", self.NOW)
        again = activity.registered(first, "wg-2667", [], "A", self.NOW + H)
        self.assertEqual(again["started_at"], self.NOW)
        other = activity.registered(first, "wg-2667", [], "B", self.NOW + H)
        self.assertEqual(other["started_at"], self.NOW + H)


class WindguruPrudenceTests(unittest.TestCase):
    """Un refus coûte cher : pas de rafale, et de plus en plus de recul."""

    def setUp(self):
        import windguru
        self.wg = windguru
        saved = dict(windguru._refusal), dict(windguru._calls)
        def restore():
            windguru._refusal.update(saved[0]); windguru._calls.update(saved[1])
        self.addCleanup(restore)
        windguru._clear()

    def test_les_appels_sont_espaces(self):
        starts = []
        def fake(*a, **k):
            starts.append(time.time())
            raise OSError("pas de réseau en test")
        with mock.patch.object(self.wg, "urlopen", fake), mock.patch.object(self.wg, "MIN_GAP", 0.05):
            for _ in range(3):
                self.wg.read(1)
        self.assertGreaterEqual(min(b - a for a, b in zip(starts, starts[1:])), 0.045)

    def test_recul_progressif(self):
        from urllib.error import HTTPError
        refus = HTTPError("u", 403, "forbidden", {}, None)
        pauses = []
        for _ in range(5):
            self.wg._refusal["muted_until"] = 0
            self.wg._note(refus, "un relevé")
            pauses.append(round(self.wg._refusal["muted_until"] - time.time()))
        self.assertEqual(pauses, [600, 1200, 2400, 3600, 3600])
        self.assertEqual(self.wg.read(1), (False, None))


@unittest.skipIf(server is None, "dépendances du serveur absentes")
class ServeurTests(unittest.TestCase):
    """Le serveur entier, sur un dossier jetable et sans jamais joindre Apple."""

    A = {"id": 2667, "code": "2667", "name": "Campo", "provider": "wg"}
    B = {"id": 269, "code": "269", "name": "Valdevaqueros", "provider": "wg"}

    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        root = pathlib.Path(folder.name)
        self.sent = []
        self.answer = 200

        def fake_apns(cfg, token, payload, push_type, topic_suffix="", priority="10"):
            self.sent.append((token, payload["aps"]))
            return self.answer, ""

        for name, value in {"DATA_DIR": root, "TOKENS_PATH": root / "tokens.json",
                            "STATE_PATH": root / "state.json", "PUBLIC_DIR": root / "public",
                            "apns_post": fake_apns, "config": lambda: {"bundle_id": "x"},
                            "publish_to_pages": lambda feeds, state: state,
                            "publish_catalogs": lambda: None}.items():
            patcher = mock.patch.object(server, name, value)
            patcher.start()
            self.addCleanup(patcher.stop)
        server._polled.clear()
        self.reading = {}
        patcher = mock.patch.object(server.windguru, "read", lambda sid: self.reading.get(sid, (True, None)))
        patcher.start(); self.addCleanup(patcher.stop)
        for name, value in {"station": lambda sid: {"id": sid, "name": str(sid), "lat": 1, "lon": 2},
                            "history": lambda sid: []}.items():
            patcher = mock.patch.object(server.windguru, name, value)
            patcher.start(); self.addCleanup(patcher.stop)

        self.api = server.app.test_client()
        self.api.post("/api/live-activity/register", json={"kind": "start", "token": "depart"})

    def releve(self, sid, ago=0, avg=20.0):
        self.reading[sid] = (True, {"t": server.iso_stamp(time.time() - ago), "avg": avg, "gust": 30.0,
                                    "dir": 270, "dirLabel": "O", "min": 10.0, "temp": 20})

    def tour(self):
        server._polled.update({k: 1 for k in server._polled})   # tout est à relire
        self.sent.clear()
        server.pusher_tick()

    def select(self, balise):
        self.api.post("/api/balises", json={"balises": [self.A, self.B], "selected": balise["id"]})

    def pin(self, balise, token="jeton", ident="A1"):
        self.api.post("/api/live-activity/register",
                      json={"kind": "update", "token": token, "balise": f"wg-{balise['code']}",
                            "activity": ident})

    def test_consulter_un_autre_spot_ne_touche_pas_l_activite(self):
        """Le défaut signalé : l'activité partait sur le spot qu'on regardait."""
        self.select(self.A)
        self.pin(self.A)
        self.select(self.B)
        self.releve(2667); self.releve(269)
        self.tour()
        self.assertEqual([(t, a["event"]) for t, a in self.sent], [("jeton", "update")])

    def test_rien_ne_part_sans_activite_demandee(self):
        self.select(self.A)
        self.releve(2667)
        self.tour()
        self.assertEqual(self.sent, [])

    def test_arret_definitif(self):
        self.select(self.A); self.pin(self.A)
        self.api.post("/api/live-activity/stop", json={})
        self.releve(2667)
        self.tour()
        self.assertEqual(self.sent, [])

    def test_fermee_sur_le_telephone(self):
        self.select(self.A); self.pin(self.A)
        self.answer = 410
        self.releve(2667, ago=60)
        self.tour()
        self.answer = 200
        self.releve(2667)
        self.tour()
        self.assertEqual(self.sent, [])

    def test_relais_avant_la_coupure_d_ios(self):
        self.select(self.A); self.pin(self.A)
        pinned = server.current_activity()
        server.set_activity({**pinned, "started_at": time.time() - 8 * H})
        self.releve(2667)
        self.tour()
        self.assertEqual([(t, a["event"]) for t, a in self.sent],
                         [("depart", "start"), ("jeton", "end")])
        self.assertEqual(self.sent[0][1]["attributes"]["baliseKey"], "wg-2667")
        self.releve(2667, ago=-60)
        self.tour()
        self.assertEqual(self.sent, [], "une seule relance, pas une par heure")

    def test_changer_de_spot_d_activite_oublie_l_ancien_jeton(self):
        self.select(self.A)
        self.pin(self.A, "vieux", "A1"); self.pin(self.B, "neuf", "B1")
        self.releve(2667); self.releve(269)
        self.tour()
        self.assertEqual([t for t, _ in self.sent], ["neuf"])

    def test_source_injoignable_n_est_pas_une_lecture(self):
        self.select(self.A)
        self.releve(2667, ago=300)
        self.tour()
        before = server.cached_feed("wg", "2667")
        self.reading[2667] = (False, None)
        self.tour()
        self.assertEqual(server.cached_feed("wg", "2667"), before)
        self.reading[2667] = (True, None)
        self.tour()
        self.assertIn("checkedAt", server.cached_feed("wg", "2667"))

    def test_vue_d_ensemble_complete(self):
        self.select(self.A)
        self.releve(2667)
        self.tour()
        spots = {s["key"]: s for s in self.api.get("/api/overview").get_json()["spots"]}
        self.assertEqual(set(spots), {"wg-2667", "wg-269"})
        self.assertIsNone(spots["wg-269"]["current"])
        self.assertTrue(spots["wg-2667"]["silence"])
        published = json.loads((server.PUBLIC_DIR / "overview.json").read_text())
        self.assertEqual({s["key"] for s in published["spots"]}, set(spots))

    def test_balise_non_suivie_lisible_a_la_demande(self):
        self.select(self.A)
        self.releve(4181)
        feed = self.api.get("/api/wind?balise=4181&provider=wg").get_json()
        self.assertEqual(feed["current"]["avg"], 20.0)

    def test_identifiants_comme_cote_swift(self):
        self.assertEqual(server.handle_for("6a84ad4f865d8d8278583ca6"), 1310907781)
        self.assertEqual(server.handle_for("6a84ab7d865d8d8278581963"), 3357180078)
        self.assertEqual(server.handle_for("WQ"), 32 * 36 + 26)


if __name__ == "__main__":
    unittest.main()
