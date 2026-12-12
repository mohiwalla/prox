import http.client
import json
import sqlite3
from pathlib import Path
import tempfile
import threading
import time
import unittest
from unittest.mock import patch

import deploy as dashboard_deploy
import server as dashboard_server
from server import (ERROR_LOG_LIMIT, Handler, Hub, ProxyError, Store, ThreadingHTTPServer, parse_antigravity,
                    parse_antigravity_plan, parse_claude, parse_claude_plan, parse_claude_resets, parse_codex,
                    parse_codex_resets, safe_account)


class QuotaTests(unittest.TestCase):
    def test_codex_preserves_real_window_and_zero_quota(self):
        result = parse_codex({"plan_type": "go", "rate_limit": {
            "primary_window": {"used_percent": 100, "limit_window_seconds": 2592000, "reset_at": 1797106147},
            "secondary_window": None}})
        self.assertEqual(result["plan"], "go")
        self.assertEqual(len(result["windows"]), 1)
        self.assertEqual(result["windows"][0]["remaining"], 0)
        self.assertEqual(result["windows"][0]["period"], 2592000)

    def test_claude_plan_names_the_plan_and_seat(self):
        cases = [
            ({"organization_type": "claude_team", "seat_tier": "team_standard", "rate_limit_tier": "default_raven"}, "Team · Standard"),
            ({"organization_type": "claude_team", "seat_tier": "team_premium"}, "Team · Premium"),
            ({"organization_type": "claude_team", "seat_tier": "team_tier_1", "rate_limit_tier": "default_claude_max_5x"}, "Team · Premium"),
            ({"organization_type": "claude_enterprise"}, "Enterprise"),
            ({"organization_type": "claude_max", "rate_limit_tier": "default_claude_max_20x"}, "Max 20x"),
            ({"organization_type": "claude_max", "rate_limit_tier": "default_claude_max_5x"}, "Max 5x"),
            ({"organization_type": "claude_pro"}, "Pro"),
            ({}, None)]
        for org, plan in cases:
            self.assertEqual(parse_claude_plan({"organization": org}), plan, org)

    def test_claude_plan_is_read_rarely_and_kept_when_a_read_fails(self):
        with tempfile.TemporaryDirectory() as folder:
            hub = Hub(Store(Path(folder) / "history.sqlite"))
            raw = {"auth_index": "c1", "provider": "claude"}
            team = (200, {"organization": {"organization_type": "claude_team", "seat_tier": "team_premium"}})
            with patch.object(hub, "call", return_value=team) as call:
                self.assertEqual(hub.claude_plan(raw), "Team · Premium")
                hub.quotas["c1"] = {"plan": "Team · Premium"}
                self.assertEqual(hub.claude_plan(raw), "Team · Premium")
            call.assert_called_once()
            hub.plan_reads["c1"] = 0
            with patch.object(hub, "call", return_value=(500, None)):
                self.assertEqual(hub.claude_plan(raw), "Team · Premium")
    def test_codex_windows_are_keyed_by_length_across_plans(self):
        plus = parse_codex({"plan_type": "plus", "rate_limit": {
            "primary_window": {"used_percent": 86, "limit_window_seconds": 18000},
            "secondary_window": {"used_percent": 13, "limit_window_seconds": 604800}}})
        pro = parse_codex({"plan_type": "prolite", "rate_limit": {
            "primary_window": {"used_percent": 55, "limit_window_seconds": 604800}, "secondary_window": None}})
        self.assertEqual([(w["id"], w["label"]) for w in plus["windows"]],
                         [("rate_limit:5h", "5-hour limit"), ("rate_limit:7d", "Weekly limit")])
        # Pro's only limit is weekly, so it pools with Plus's weekly limit, not its 5-hour one.
        self.assertEqual([(w["id"], w["label"], w["remaining"]) for w in pro["windows"]],
                         [("rate_limit:7d", "Weekly limit", 45)])

    def test_store_rekeys_codex_slot_history_by_length(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "quota.sqlite"
            with sqlite3.connect(path) as db:
                db.execute("CREATE TABLE samples (ts REAL, account TEXT, provider TEXT, metric TEXT, remaining REAL, reset_at REAL, period REAL, PRIMARY KEY(ts,account,metric))")
                db.execute("CREATE TABLE latest (account TEXT PRIMARY KEY, data TEXT)")
                db.executemany("INSERT INTO samples VALUES (?,?,?,?,?,?,?)", [
                    (1, "plus", "codex", "rate_limit:primary_window", 14, None, 18000),
                    (1, "plus", "codex", "rate_limit:secondary_window", 87, None, 604800),
                    (1, "pro", "codex", "rate_limit:primary_window", 45, None, 604800),
                    (1, "c", "claude", "five_hour", 100, None, 18000)])
                db.execute("INSERT INTO latest VALUES (?,?)", ("pro", json.dumps({"windows": [
                    {"id": "rate_limit:primary_window", "label": "Usage · 7 days", "period": 604800}]})))
            store = Store(path)
            with sqlite3.connect(path) as db:
                self.assertEqual(sorted(db.execute("SELECT account, metric FROM samples")), [
                    ("c", "five_hour"), ("plus", "rate_limit:5h"), ("plus", "rate_limit:7d"), ("pro", "rate_limit:7d")])
            self.assertEqual(store.load()["pro"]["windows"][0], {"id": "rate_limit:7d", "label": "Weekly limit", "period": 604800})
            Store(path)  # A second start finds nothing left to move.

    def test_missing_codex_percent_is_unknown(self):
        self.assertEqual(parse_codex({"rate_limit": {"primary_window": {"reset_at": 123}}})["windows"], [])

    def test_antigravity_reads_shared_group_limits(self):
        result = parse_antigravity({"groups": [
            {"displayName": "Gemini Models", "buckets": [
                {"bucketId": "gemini-weekly", "window": "weekly", "remainingFraction": 1},
                {"bucketId": "gemini-5h", "window": "5h", "remainingFraction": 0, "resetTime": "2026-11-13T23:17:58Z"},
                {"bucketId": "gemini-unknown", "window": "weekly"}]},
            {"displayName": "Claude and GPT models", "buckets": [
                {"bucketId": "3p-daily", "window": "daily", "displayName": "Daily Limit Remaining", "remainingFraction": 0.5}]}]})
        self.assertEqual([(w["id"], w["group"], w["label"], w["remaining"], w["period"]) for w in result["windows"]], [
            ("gemini-5h", "Gemini", "Gemini · 5-hour limit", 0, 5 * 3600),
            ("gemini-weekly", "Gemini", "Gemini · Weekly limit", 100, 7 * 86400),
            ("3p-daily", "Claude & GPT", "Claude & GPT · Daily Limit", 50, None)])
        self.assertIsNotNone(result["windows"][0]["reset_at"])

    def test_antigravity_quota_prefers_daily_endpoint_and_falls_back_to_prod(self):
        raw = {"auth_index": "ag1", "provider": "antigravity", "project_id": "aicode-consumers"}
        ok_body = json.dumps({"groups": [{"displayName": "Gemini Models", "buckets": [
            {"bucketId": "gemini-5h", "window": "5h", "remainingFraction": 0.62, "resetTime": "2026-11-23T18:34:00Z"}]}]})
        with tempfile.TemporaryDirectory() as folder:
            hub = Hub(Store(Path(folder) / "history.sqlite"))
            with patch.object(hub, "request", return_value={"status_code": 200, "body": ok_body}) as req:
                parsed = hub.fetch_quota(raw)
            self.assertEqual(req.call_count, 1)
            self.assertEqual(req.call_args.args[1]["url"],
                             "https://daily-cloudcode-pa.googleapis.com/v1internal:retrieveUserQuotaSummary")
            self.assertEqual(parsed["windows"][0]["remaining"], 62.0)

            with patch.object(hub, "request", side_effect=[
                {"status_code": 503, "body": "{}"},
                {"status_code": 200, "body": ok_body},
            ]) as req:
                parsed = hub.fetch_quota(raw)
            self.assertEqual([c.args[1]["url"] for c in req.call_args_list], [
                "https://daily-cloudcode-pa.googleapis.com/v1internal:retrieveUserQuotaSummary",
                "https://cloudcode-pa.googleapis.com/v1internal:retrieveUserQuotaSummary",
            ])
            self.assertEqual(parsed["windows"][0]["remaining"], 62.0)

            with patch.object(hub, "request", side_effect=[
                {"status_code": 200, "body": "{}"},
                {"status_code": 200, "body": ok_body},
            ]) as req:
                parsed = hub.fetch_quota(raw)
            self.assertEqual(req.call_count, 2)
            self.assertEqual(parsed["windows"][0]["remaining"], 62.0)

            with patch.object(hub, "request", return_value={"status_code": 500, "body": "{}"}), \
                    self.assertRaisesRegex(ValueError, "HTTP 500"):
                hub.fetch_quota(raw)

    def test_antigravity_plan_prefers_paid_tier_and_falls_back_to_current_tier(self):
        cases = [
            ({"currentTier": {"id": "free-tier", "name": "Antigravity"},
              "paidTier": {"id": "g1-pro-tier", "name": "Google AI Pro"}}, "Google AI Pro"),
            ({"currentTier": {"id": "free-tier", "name": "Antigravity"},
              "paidTier": {"id": "g1-ultra-tier", "name": "Google AI Ultra"}}, "Google AI Ultra"),
            ({"paidTier": {"id": "g1-pro-tier"}}, "Google AI Pro"),
            ({"currentTier": {"id": "free-tier", "name": "Antigravity"}}, "Free"),
            ({"currentTier": {"id": "standard-tier", "name": "Antigravity"}}, "Standard"),
            ({"currentTier": {"id": "standard-tier", "name": "Gemini Code Assist Standard"}},
             "Gemini Code Assist Standard"),
            ({}, None),
        ]
        for payload, expected in cases:
            self.assertEqual(parse_antigravity_plan(payload), expected, payload)

    def test_antigravity_plan_is_read_rarely_falls_back_and_keeps_known(self):
        with tempfile.TemporaryDirectory() as folder:
            hub = Hub(Store(Path(folder) / "history.sqlite"))
            raw = {"auth_index": "ag1", "provider": "antigravity"}
            pro = {"currentTier": {"id": "free-tier", "name": "Antigravity"},
                   "paidTier": {"id": "g1-pro-tier", "name": "Google AI Pro"}}
            with patch.object(hub, "call", side_effect=[(503, None), (200, pro)]) as call:
                self.assertEqual(hub.antigravity_plan(raw), "Google AI Pro")
                hub.quotas["ag1"] = {"plan": "Google AI Pro"}
                self.assertEqual(hub.antigravity_plan(raw), "Google AI Pro")
            self.assertEqual([c.args[2] for c in call.call_args_list], [
                "https://daily-cloudcode-pa.googleapis.com/v1internal:loadCodeAssist",
                "https://cloudcode-pa.googleapis.com/v1internal:loadCodeAssist",
            ])
            hub.plan_reads["ag1"] = 0
            with patch.object(hub, "call", return_value=(500, None)):
                self.assertEqual(hub.antigravity_plan(raw), "Google AI Pro")

    def test_claude_reads_utilization_and_skips_null_windows(self):
        result = parse_claude({
            "five_hour": {"utilization": 68.0, "resets_at": "2026-11-13T18:00:00+00:00"},
            "seven_day": {"utilization": 100, "resets_at": "2026-11-18T00:00:00Z"},
            "seven_day_opus": None, "seven_day_sonnet": {"utilization": None}})
        self.assertEqual([(w["id"], w["remaining"]) for w in result["windows"]], [("five_hour", 32.0), ("seven_day", 0.0)])
        self.assertEqual(result["windows"][0]["period"], 5 * 3600)
        self.assertIsNotNone(result["windows"][1]["reset_at"])

    def test_claude_reads_new_model_windows_without_a_code_change(self):
        result = parse_claude({
            "five_hour": {"utilization": 10}, "seven_day": {"utilization": 20},
            "seven_day_opus": {"utilization": 40}, "seven_day_oauth_apps": {"utilization": 50},
            "extra_usage": {"utilization": 60}, "iguana_necktie": {"utilization": 70},
            "limits": [
                {"kind": "weekly_scoped", "scope": {"model": {"display_name": "Fable 5"}}, "percent": 90, "is_active": False},
                {"kind": "weekly_scoped", "scope": {"model": {"display_name": "Fable 5"}}, "percent": 30, "is_active": True},
                {"kind": "session", "percent": 5}]})
        self.assertEqual([(w["id"], w["label"], w["remaining"]) for w in result["windows"]], [
            ("five_hour", "5-hour limit", 90), ("seven_day", "Weekly limit", 80),
            ("seven_day_opus", "Weekly · Opus", 60), ("weekly_scoped:fable_5", "Weekly · Fable 5", 70)])
        self.assertEqual(result["windows"][3]["period"], 7 * 86400)

    def test_claude_codename_window_is_fable_unless_it_is_cloud_credits(self):
        fable = parse_claude({"iguana_necktie": {"utilization": 25}})["windows"]
        self.assertEqual([(w["label"], w["remaining"]) for w in fable], [("Weekly · Fable 5", 75)])
        self.assertEqual(parse_claude({"iguana_necktie": {"utilization": 25, "limit_dollars": 50}})["windows"], [])

    def test_claude_rejects_malformed_present_windows(self):
        for bad in ("invalid", True, [1]):
            with self.assertRaises(ValueError):
                parse_claude({"five_hour": {"utilization": 10}, "seven_day": {"utilization": bad}})

    def test_every_provider_is_listed_but_only_quota_providers_are_checked(self):
        with tempfile.TemporaryDirectory() as folder:
            hub = Hub(Store(Path(folder) / "history.sqlite"))
            files = [{"auth_index": "c", "provider": "claude"}, {"auth_index": "x", "provider": "xai"}]
            with patch.object(hub, "request", return_value={"files": files}):
                self.assertEqual([f["auth_index"] for f in hub.read_files()], ["c", "x"])
            with patch.object(hub, "fetch_quota", return_value={"windows": [], "observed_at": 1}) as fetch:
                hub.refresh_one(files[1])
                fetch.assert_not_called()
                hub.refresh_one(files[0])
                fetch.assert_called_once()

    def test_paused_account_still_records_quota_without_resuming(self):
        with tempfile.TemporaryDirectory() as folder:
            hub = Hub(Store(Path(folder) / "history.sqlite"))
            raw = {"auth_index": "paused", "provider": "codex", "disabled": True}
            hub.files = [raw]
            now = time.time()
            quota = {"windows": [{"id": "weekly", "label": "Weekly limit", "remaining": 63,
                                  "reset_at": None, "period": 604800}]}
            with patch.object(hub, "fetch_quota", return_value=quota), patch.object(hub, "codex_resets", return_value=None):
                hub.refresh_one(raw, now)
            snapshot = hub.snapshot(1)
            account = snapshot["accounts"][0]
            self.assertTrue(account["disabled"])
            self.assertEqual(account["quota_at"], now)
            self.assertEqual(account["windows"][0]["remaining"], 63)
            self.assertEqual(snapshot["history"][0]["account"], "paused")

    def test_claude_quota_checks_respect_its_slower_interval(self):
        with tempfile.TemporaryDirectory() as folder:
            hub = Hub(Store(Path(folder) / "history.sqlite"))
            claude, codex = {"auth_index": "c", "provider": "claude"}, {"auth_index": "x", "provider": "codex"}
            with patch.object(hub, "fetch_quota", return_value={"windows": [], "observed_at": 1}) as fetch, \
                    patch.object(hub, "codex_resets", return_value=None):
                for _ in range(3):
                    hub.refresh_one(claude)
                    hub.refresh_one(codex)
            self.assertEqual([c.args[0]["provider"] for c in fetch.call_args_list].count("claude"), 1)
            self.assertEqual([c.args[0]["provider"] for c in fetch.call_args_list].count("codex"), 3)
            hub.quota_attempts["c"] -= 181
            with patch.object(hub, "fetch_quota", return_value={"windows": [], "observed_at": 2}) as fetch:
                hub.refresh_one(claude)
                fetch.assert_called_once()

    def test_codex_resets_list_available_credits_soonest_first(self):
        result = parse_codex_resets({"available_count": 2, "credits": [
            {"id": "b", "reset_type": "codex_rate_limits", "status": "available", "title": "Full reset", "expires_at": "2026-12-02T00:00:00Z"},
            {"id": "a", "reset_type": "codex_rate_limits", "status": "available", "expires_at": "2026-12-01T00:00:00Z"},
            {"id": "used", "reset_type": "codex_rate_limits", "status": "redeemed", "expires_at": "2026-12-01T00:00:00Z"},
            {"id": "other", "reset_type": "something_else", "status": "available", "expires_at": "2026-12-01T00:00:00Z"},
            {"id": "expired", "reset_type": "codex_rate_limits", "status": "available", "expires_at": 1},
            {"id": "spent", "reset_type": "codex_rate_limits", "status": "available", "redeemed_at": 1, "expires_at": 10}]}, now=5)
        self.assertEqual(result["available"], 2)
        self.assertEqual([(i["id"], i["label"]) for i in result["items"]], [("a", "Full reset"), ("b", "Full reset")])

    def test_claude_grants_explain_why_a_reset_cannot_be_used(self):
        grant = {"id": "g1", "label": "One full\nlimit reset", "resets_total": 1, "resets_left": 1, "usable_now": True,
                 "ends_at": "2030-01-01T00:00:00Z"}
        status = {"eligible": True, "at_limit": False, "grants": [grant, {"id": "BAD ID", "resets_total": 1, "resets_left": 1}]}
        result = parse_claude_resets(status, now=0)
        self.assertEqual(result["available"], 1)
        self.assertEqual([(i["id"], i["label"], i["reason"]) for i in result["items"]],
                         [("g1", "One full limit reset", "Usable once the account hits a limit")])
        self.assertIsNone(parse_claude_resets({**status, "at_limit": True}, now=0)["items"][0]["reason"])
        self.assertEqual(parse_claude_resets({**status, "eligible": False}, now=0)["items"][0]["reason"], "Not available for this account")
        self.assertIsNone(parse_claude_resets({"grants": []}))
        self.assertEqual(parse_claude({"five_hour": {"utilization": 1}, "cedar_ember": status})["resets"]["available"], 1)

    def reset_hub(self, folder, provider, resets):
        hub = Hub(Store(Path(folder) / "history.sqlite"))
        raw = {"auth_index": "r", "provider": provider}
        hub.quotas["r"] = {"windows": [], "resets": resets}
        return hub, raw

    def test_codex_reset_spends_the_chosen_credit_then_clears_cooldown(self):
        credits = {"available": 2, "items": [{"id": "soon"}, {"id": "later"}]}
        with tempfile.TemporaryDirectory() as folder:
            hub, raw = self.reset_hub(folder, "codex", credits)
            with patch.object(hub, "fetch_codex_resets", return_value=credits), \
                    patch.object(hub, "call", return_value=(200, {"code": "reset"})) as call, \
                    patch.object(hub, "request") as request, patch.object(hub, "refresh_one") as refresh:
                hub.use_reset(raw, "later")
                hub.use_reset(raw)
            self.assertTrue(call.call_args_list[0].args[2].endswith("/consume"))
            self.assertEqual([c.args[4]["credit_id"] for c in call.call_args_list], ["later", "soon"])
            self.assertNotEqual(*[c.args[4]["redeem_request_id"] for c in call.call_args_list])
            request.assert_called_with("routing/cooldown/reset", {"auth_index": "r"}, "POST")
            self.assertEqual(refresh.call_count, 2)
            with patch.object(hub, "fetch_codex_resets", return_value=credits), patch.object(hub, "call") as call:
                with self.assertRaisesRegex(ValueError, "no longer on the account"):
                    hub.use_reset(raw, "gone")
                call.assert_not_called()

    def test_codex_reset_retries_an_unknown_outcome_and_keeps_unspent_resets(self):
        credits = {"available": 1, "items": [{"id": "soon"}]}
        with tempfile.TemporaryDirectory() as folder:
            hub, raw = self.reset_hub(folder, "codex", credits)
            with patch.object(hub, "fetch_codex_resets", return_value=credits) as fetch, \
                    patch.object(hub, "call", side_effect=[(502, None), (200, {"code": "already_redeemed"})]) as call, \
                    patch.object(hub, "request"), patch.object(hub, "refresh_one"):
                with self.assertRaisesRegex(ValueError, "outcome is unknown"):
                    hub.use_reset(raw, "soon")
                hub.use_reset(raw, "soon")
            first, second = [c.args[4] for c in call.call_args_list]
            self.assertEqual(first, second)
            fetch.assert_called_once()
            self.assertEqual(hub.reset_claims, {})
            with patch.object(hub, "fetch_codex_resets", return_value=credits), \
                    patch.object(hub, "call", return_value=(200, {"code": "nothing_to_reset"})), \
                    self.assertRaisesRegex(ValueError, "reset was kept"):
                hub.use_reset(raw, "soon")
            self.assertEqual(hub.reset_claims, {})

    def test_claude_reset_retries_an_unknown_outcome_with_the_same_request(self):
        org = "12345678-1234-1234-1234-123456789abc"
        grant = {"id": "g1", "left": 1, "total": 1, "reason": None}
        with tempfile.TemporaryDirectory() as folder:
            hub, raw = self.reset_hub(folder, "claude", {"available": 1, "items": [grant]})
            profile = (200, {"organization": {"uuid": org}})
            with patch.object(hub, "call", side_effect=[profile, (502, None), profile, (200, {"result": "reset"})]) as call, \
                    patch.object(hub, "request"):
                with self.assertRaisesRegex(ValueError, "outcome is unknown"):
                    hub.use_reset(raw, "g1")
                hub.use_reset(raw, "g1")
            claims = [c.args[4] for c in call.call_args_list if c.args[1] == "POST"]
            self.assertEqual(claims[0]["request_id"], claims[1]["request_id"])
            self.assertEqual(claims[0], {"program": "cedar_ember", "grant_id": "g1", "request_id": claims[0]["request_id"]})
            self.assertIn(f"/api/organizations/{org}/reset_rate_limits", call.call_args_list[1].args[2])
            self.assertEqual(hub.quotas["r"]["resets"]["available"], 0)
            self.assertEqual(hub.reset_claims, {})

    def test_claude_reset_refuses_blocked_or_declined_grants(self):
        org = "12345678-1234-1234-1234-123456789abc"
        with tempfile.TemporaryDirectory() as folder:
            hub, raw = self.reset_hub(folder, "claude", {"available": 1, "items": [
                {"id": "g1", "left": 1, "total": 1, "reason": "Usable once the account hits a limit"}]})
            with patch.object(hub, "call") as call, self.assertRaisesRegex(ValueError, "can't be used now"):
                hub.use_reset(raw, "g1")
            call.assert_not_called()
            hub.quotas["r"]["resets"]["items"][0]["reason"] = None
            with patch.object(hub, "call", side_effect=[(200, {"organization": {"uuid": org}}), (200, {"result": "not_limited"})]), \
                    self.assertRaisesRegex(ValueError, "no reset was used"):
                hub.use_reset(raw, "g1")
            self.assertEqual(hub.quotas["r"]["resets"]["available"], 1)

    def test_refresh_grant_rejection_requires_sign_in(self):
        raw = {"auth_index": "a", "provider": "claude", "requires_sign_in": False,
               "unavailable": True, "renewal_state": "retry_scheduled"}
        for code, expected in [("invalid_grant", True), ("rate_limit_error", False)]:
            with self.subTest(code=code):
                self.assertEqual(safe_account({**raw, "refresh_error": {"code": code}})["requires_sign_in"], expected)

    def test_raw_credentials_are_not_relayed(self):
        raw = {"auth_index": "a", "provider": "codex", "access_token": "secret-token",
               "id_token": {"chatgpt_account_id": "private-id", "plan_type": "go"},
               "path": "/secret-path", "status_message": "secret-token", "refresh_token": "secret-refresh"}
        result = json.dumps(safe_account(raw))
        for value in ["secret-token", "private-id", "secret-path", "secret-refresh", "id_token"]:
            self.assertNotIn(value, result)

    def test_failed_refresh_preserves_last_observation_without_new_sample(self):
        with tempfile.TemporaryDirectory() as folder:
            store = Store(Path(folder) / "history.sqlite")
            hub = Hub(store)
            before = {"observed_at": time.time() - 600, "plan": "go", "windows": [
                {"id": "primary", "label": "Monthly", "remaining": 50, "reset_at": None, "period": 2592000}]}
            hub.quotas["a"] = before
            store.save("a", "codex", before)
            with patch.object(hub, "fetch_quota", side_effect=ValueError("Quota unavailable")):
                hub.refresh_one({"auth_index": "a", "provider": "codex"})
            self.assertEqual(hub.quotas["a"]["observed_at"], before["observed_at"])
            self.assertEqual(hub.quotas["a"]["windows"][0]["remaining"], 50)
            self.assertEqual(len(store.history()), 1)
            self.assertIn("error", hub.quotas["a"])

    def test_history_keeps_every_accounts_newest_sample_per_bucket(self):
        with tempfile.TemporaryDirectory() as folder:
            store = Store(Path(folder) / "history.sqlite")
            base = (time.time() // 600) * 600 - 3600  # start of an old bucket
            window = lambda remaining: [{"id": "primary", "label": "Weekly", "remaining": remaining, "reset_at": None, "period": 604800}]
            # Codex is checked every cycle; Claude only in the first one (a slower cadence).
            for offset in (0, 30, 60):
                for account in ("a", "b"):
                    store.save(account, "codex", {"observed_at": base + offset, "windows": window(90 - offset / 30)})
            store.save("c", "claude", {"observed_at": base, "windows": window(40)})
            rows = [r for r in store.history(24) if r["ts"] < base + 120]
            self.assertEqual(sorted((r["account"], r["ts"]) for r in rows),
                             [("a", base + 60), ("b", base + 60), ("c", base)])
            # Long ranges keep the slower provider too.
            self.assertIn("c", {r["account"] for r in store.history(24 * 14)})

    def test_history_survives_restart(self):
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "history.sqlite"
            data = {"observed_at": time.time(), "windows": [{"id": "weekly", "remaining": 62, "reset_at": None, "period": 604800}]}
            Store(path).save("a", "codex", data)
            restarted = Hub(Store(path))
            self.assertEqual(restarted.quotas["a"]["windows"][0]["remaining"], 62)
            self.assertEqual(len(restarted.store.history()), 1)


class HTTPTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.folder = tempfile.TemporaryDirectory()
        cls.hub = Hub(Store(Path(cls.folder.name) / "test.sqlite"))
        cls.hub.management_key = lambda: "test-only-key"
        cls.hub.files = [{"auth_index": "a", "name": "a.json", "provider": "codex", "disabled": False}]
        cls.server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        cls.server.hub = cls.hub
        cls.thread = threading.Thread(target=cls.server.serve_forever, daemon=True)
        cls.thread.start()

    @classmethod
    def tearDownClass(cls):
        cls.server.shutdown()
        cls.server.server_close()
        cls.thread.join()
        cls.folder.cleanup()

    def request(self, path, body=None, cookie=None, origin=None, host="localhost:8318", extra=None):
        conn = http.client.HTTPConnection("127.0.0.1", self.server.server_port)
        headers = {"Host": host, "X-Dashboard-Request": "1", "Content-Type": "application/json", **(extra or {})}
        if cookie:
            headers["Cookie"] = cookie
        if origin:
            headers["Origin"] = origin
        conn.request("GET" if body is None else "POST", "/dashboard/api/" + path,
                     body=json.dumps(body) if body is not None else None, headers=headers)
        res = conn.getresponse()
        result = res.status, json.loads(res.read()), res.getheader("Set-Cookie")
        conn.close()
        return result

    def login(self):
        status, data, cookie = self.request("login", {"key": "test-only-key"})
        self.assertEqual(status, 200)
        return cookie.split(";")[0]

    def test_auth_and_csrf_boundaries(self):
        self.assertEqual(self.request("snapshot")[0], 401)
        self.assertEqual(self.request("login", {"key": "wrong"})[0], 401)
        self.assertEqual(self.request("login", {"key": "test-only-key"}, origin="https://evil.example")[0], 403)
        self.assertEqual(self.request("session", host="evil.example")[0], 403)
        cookie = self.login()
        self.assertEqual(self.request("snapshot", cookie=cookie)[0], 200)
        self.assertEqual(self.request("logout", {}, cookie=cookie)[0], 200)
        self.assertEqual(self.request("snapshot", cookie=cookie)[0], 401)

    def test_listed_tailnet_login_needs_no_key_but_cannot_be_forged_publicly(self):
        me = {"Tailscale-User-Login": "me@github"}
        with patch.object(dashboard_server, "TAILNET_USERS", {"me@github"}):
            self.assertEqual(self.request("session", extra=me)[1], {"authenticated": True, "tailnet": True})
            self.assertEqual(self.request("snapshot", extra=me)[0], 200)
            self.assertEqual(self.request("logout", {}, extra=me)[0], 200)
            # Anyone else, or no header, still needs the key.
            self.assertEqual(self.request("snapshot", extra={"Tailscale-User-Login": "other@github"})[0], 401)
            self.assertEqual(self.request("session")[1], {"authenticated": False, "tailnet": False})
            # A request relayed from the public internet can't vouch for itself.
            self.assertEqual(self.request("snapshot", extra={**me, "CF-Connecting-IP": "203.0.113.9"})[0], 401)
        # With no logins listed, the header means nothing.
        self.assertEqual(self.request("snapshot", extra=me)[0], 401)

    def test_panel_sign_in_page_is_served_without_a_session(self):
        conn = http.client.HTTPConnection("127.0.0.1", self.server.server_port)
        conn.request("GET", "/dashboard/panel", headers={"Host": "localhost:8318"})
        res = conn.getresponse()
        body = res.read().decode()
        conn.close()
        self.assertEqual(res.status, 200)
        # Only a placeholder reaches the browser; the real key never appears.
        self.assertIn('placeholder = "tailnet"', body)
        self.assertNotIn("test-only-key", body)
        self.assertIn('location.replace("/management.html")', body)

    def test_sessions_survive_a_restart_renew_and_end_on_key_rotation(self):
        cookie = self.login()
        token_hash = Handler.digest(cookie.split("=", 1)[1])
        self.assertNotIn(cookie.split("=", 1)[1], Path(self.folder.name, "test.sqlite").read_bytes().decode("latin-1"))
        # A restart builds a new hub; the stored session still signs in.
        restarted = Hub(Store(Path(self.folder.name) / "test.sqlite"))
        restarted.management_key = lambda: "test-only-key"
        with patch.object(self.server, "hub", restarted):
            status, _, renewed = self.request("snapshot", cookie=cookie)
        self.assertEqual(status, 200)
        self.assertIsNone(renewed, "A fresh session is not re-issued on every request")
        # An older session is renewed for another 400 days on use.
        self.hub.store.renew_session(token_hash, time.time() + 3600)
        status, _, renewed = self.request("snapshot", cookie=cookie)
        self.assertEqual(status, 200)
        self.assertIn(f"Max-Age={dashboard_server.SESSION_TTL}", renewed)
        self.assertGreater(self.hub.store.session(token_hash)[0], time.time() + dashboard_server.SESSION_TTL - 60)
        # Rotating the management key ends sessions issued under the old one.
        with patch.object(self.hub, "management_key", return_value="rotated-key"):
            self.assertEqual(self.request("snapshot", cookie=cookie)[0], 401)
        self.hub.store.renew_session(token_hash, time.time() - 1)
        self.assertEqual(self.request("snapshot", cookie=cookie)[0], 401)

    def test_each_page_path_serves_the_app(self):
        for path, expected in [("/dashboard/", 200), ("/dashboard/accounts", 200), ("/dashboard/keys", 200), ("/dashboard/logs/", 200),
                               ("/dashboard/settings", 401)]:
            conn = http.client.HTTPConnection("127.0.0.1", self.server.server_port)
            conn.request("GET", path, headers={"Host": "localhost:8318"})
            res = conn.getresponse()
            body = res.read()
            conn.close()
            self.assertEqual(res.status, expected, path)
            if expected == 200:
                self.assertIn("text/html", res.getheader("Content-Type"))
                self.assertIn(b"<html", body[:200])

    def get_raw(self, path, host="localhost:8318"):
        conn = http.client.HTTPConnection("127.0.0.1", self.server.server_port)
        conn.request("GET", path, headers={"Host": host})
        res = conn.getresponse()
        body = res.read()
        headers = dict(res.getheaders())
        conn.close()
        return res.status, body, headers

    def test_dist_index_and_assets_serving_with_legacy_fallback(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "index.html").write_text("<!doctype html><html><body>legacy-dashboard</body></html>")
            (root / "assets").mkdir()
            (root / "assets" / "geist-sans.woff2").write_bytes(b"woff2-font-bytes")
            (root / "assets" / "vendor.js").write_text("console.log('legacy');")
            (root / "secret.txt").write_text("do-not-leak")

            with patch.object(dashboard_server, "ROOT", root):
                # Without dist/, pages fall back to legacy index.html and legacy assets work.
                for path in ("/dashboard/", "/dashboard/accounts", "/dashboard/keys", "/dashboard/logs"):
                    status, body, headers = self.get_raw(path)
                    self.assertEqual(status, 200, path)
                    self.assertIn(b"legacy-dashboard", body)
                    self.assertEqual(headers.get("Cache-Control"), "no-store")
                    csp = headers.get("Content-Security-Policy", "")
                    self.assertIn("script-src 'self'", csp)
                    self.assertIn("style-src 'self'", csp)
                    self.assertIn("font-src 'self'", csp)

                status, body, headers = self.get_raw("/dashboard/assets/geist-sans.woff2")
                self.assertEqual(status, 200)
                self.assertEqual(body, b"woff2-font-bytes")
                self.assertEqual(headers.get("Content-Type"), "font/woff2")
                self.assertEqual(headers.get("Cache-Control"), "public, max-age=86400")

                # When dist/index.html and dist/assets/* exist, they take precedence.
                (root / "dist" / "assets").mkdir(parents=True)
                (root / "dist" / "index.html").write_text(
                    '<!doctype html><html><head><script type="module" src="/dashboard/assets/app-123.js"></script></head><body>vite-dashboard</body></html>'
                )
                (root / "dist" / "assets" / "app-123.js").write_text("export const ok = true;")
                (root / "dist" / "assets" / "app-123.css").write_text("body { background: #0a0a0a; }")
                (root / "dist" / "assets" / "vendor.js").write_text("console.log('dist');")

                for path in ("/dashboard/", "/dashboard/accounts", "/dashboard/keys", "/dashboard/logs"):
                    status, body, headers = self.get_raw(path)
                    self.assertEqual(status, 200, path)
                    self.assertIn(b"vite-dashboard", body)
                    self.assertEqual(headers.get("Content-Type"), "text/html; charset=utf-8")
                    self.assertEqual(headers.get("Cache-Control"), "no-store")

                status, body, headers = self.get_raw("/dashboard/assets/app-123.js")
                self.assertEqual(status, 200)
                self.assertEqual(body, b"export const ok = true;")
                self.assertEqual(headers.get("Content-Type"), "text/javascript; charset=utf-8")
                self.assertEqual(headers.get("Cache-Control"), "public, max-age=31536000, immutable")

                status, body, headers = self.get_raw("/dashboard/assets/app-123.css")
                self.assertEqual(status, 200)
                self.assertEqual(body, b"body { background: #0a0a0a; }")
                self.assertEqual(headers.get("Content-Type"), "text/css; charset=utf-8")
                self.assertEqual(headers.get("Cache-Control"), "public, max-age=31536000, immutable")

                # dist/assets overrides assets/ when both exist.
                status, body, _ = self.get_raw("/dashboard/assets/vendor.js")
                self.assertEqual(status, 200)
                self.assertEqual(body, b"console.log('dist');")

                # Self-hosted fonts still fall back to dashboard/assets/.
                status, body, headers = self.get_raw("/dashboard/assets/geist-sans.woff2")
                self.assertEqual(status, 200)
                self.assertEqual(body, b"woff2-font-bytes")
                self.assertEqual(headers.get("Content-Type"), "font/woff2")
                self.assertEqual(headers.get("Cache-Control"), "public, max-age=86400")

                # Missing assets and path traversal return 404.
                for bad in ("/dashboard/assets/missing.js", "/dashboard/assets/../secret.txt",
                            "/dashboard/assets/%2e%2e/secret.txt", "/dashboard/assets/../../etc/passwd"):
                    status, body, _ = self.get_raw(bad)
                    self.assertEqual(status, 404, bad)
                    self.assertNotIn(b"do-not-leak", body)

    def test_public_cookie_is_secure_and_not_script_readable(self):
        with patch.object(dashboard_server, "PUBLIC_HOSTS", ["proxy.example.test"]):
            code, _, cookie = self.request("login", {"key": "test-only-key"}, host="proxy.example.test")
        self.assertEqual(code, 200)
        for flag in ["HttpOnly", "Secure", "SameSite=Strict", "Path=/dashboard", "Max-Age=34560000"]:
            self.assertIn(flag, cookie)

    def test_only_configured_public_hosts_are_served(self):
        with patch.object(dashboard_server, "PUBLIC_HOSTS", ["proxy.example.test", "box.tail.ts.net:8317"]):
            self.assertEqual(self.request("session", host="proxy.example.test")[0], 200)
            self.assertEqual(self.request("session", host="box.tail.ts.net:8317")[0], 200)
            self.assertEqual(self.request("session", host="evil.example")[0], 403)

    def test_sign_in_rate_limit_uses_forwarded_visitor_address(self):
        self.hub.login_attempts.clear()
        attacker = {"CF-Connecting-IP": "203.0.113.9"}
        for _ in range(10):
            self.request("login", {"key": "wrong"}, extra=attacker)
        self.assertEqual(self.request("login", {"key": "test-only-key"}, extra=attacker)[0], 429)
        # The tunnel's loopback address isn't locked out for everyone else.
        self.assertEqual(self.request("login", {"key": "test-only-key"}, extra={"CF-Connecting-IP": "198.51.100.4"})[0], 200)
        self.hub.login_attempts.clear()

    def test_pause_calls_only_selected_account(self):
        cookie = self.login()
        with patch.object(self.hub, "request", return_value={"ok": True}) as request, patch.object(self.hub, "read_files"):
            result = self.request("account/status", {"id": "a", "disabled": True}, cookie=cookie)
        self.assertEqual(result[0], 200)
        request.assert_called_once_with("credentials/status", {"name": "a.json", "auth_index": "a", "disabled": True}, "PATCH")

    def test_oauth_callback_is_bound_to_session_and_state(self):
        cookie = self.login()
        token = cookie.split("=", 1)[1]
        self.hub.oauth["state-a"] = {"provider": "codex", "session": token, "created": time.time()}
        other = self.login()
        status, data, _ = self.request("oauth/status", {"state": "state-a"}, cookie=other)
        self.assertEqual(status, 400)
        self.assertIn("expired", data["error"].lower())
        with patch.object(self.hub, "request", return_value={"status": "ok"}) as request:
            status, data, _ = self.request("oauth/callback", {"state": "state-a", "redirect_url": "http://localhost/callback?state=wrong&code=abc"}, cookie=cookie)
            self.assertEqual(status, 400)
            self.assertIn("different sign-in", data["error"].lower())
            request.assert_not_called()
            self.assertEqual(self.request("oauth/callback", {"state": "state-a", "redirect_url": "  http://localhost/callback?state=state-a&code=abc  "}, cookie=cookie)[0], 200)
            request.assert_called_once_with("oauth/callback", {"provider": "codex", "state": "state-a", "redirect_url": "http://localhost/callback?state=state-a&code=abc"})

    def test_oauth_callback_and_status_surface_specific_expiration_and_mismatch_errors(self):
        cookie = self.login()
        token = cookie.split("=", 1)[1]
        self.hub.oauth["state-exp"] = {"provider": "codex", "session": token, "created": time.time()}
        with patch.object(self.hub, "request", side_effect=ProxyError(409, b'{"error":"Timeout waiting for OAuth callback"}')):
            status, data, _ = self.request("oauth/callback", {"state": "state-exp", "redirect_url": "http://localhost:1455/auth/callback?state=state-exp&code=abc"}, cookie=cookie)
        self.assertEqual(status, 400)
        self.assertIn("expired or already completed", data["error"].lower())
        self.assertNotIn("state-exp", self.hub.oauth)

        self.hub.oauth["state-timeout"] = {"provider": "codex", "session": token, "created": time.time()}
        with patch.object(self.hub, "request", return_value={"status": "error", "error": "Timeout waiting for OAuth callback"}):
            status, data, _ = self.request("oauth/status", {"state": "state-timeout"}, cookie=cookie)
        self.assertEqual(status, 200)
        self.assertEqual(data["status"], "error")
        self.assertIn("timed out", data["error"].lower())
        self.assertNotIn("state-timeout", self.hub.oauth)

        self.hub.oauth["state-target"] = {"provider": "codex", "session": token, "created": time.time()}
        with patch.object(self.hub, "request", return_value={"status": "error", "error": "Authenticated account does not match target credential"}):
            status, data, _ = self.request("oauth/status", {"state": "state-target"}, cookie=cookie)
        self.assertEqual(status, 200)
        self.assertEqual(data["status"], "error")
        self.assertIn("different account", data["error"].lower())
        self.assertNotIn("state-target", self.hub.oauth)


    # --- Account actions and logs ---------------------------------------------------

    def test_relogin_targets_existing_credential_and_binds_state(self):
        cookie = self.login()
        token = cookie.split("=", 1)[1]
        with patch.object(self.hub, "request", return_value={"url": "https://auth.example/x", "state": "re-1", "status": "ok"}) as request:
            status, data, _ = self.request("account/relogin", {"id": "a"}, cookie=cookie)
        self.assertEqual(status, 200)
        self.assertEqual(data, {"url": "https://auth.example/x", "state": "re-1"})
        request.assert_called_once_with("oauth/auth-url", {"provider": "codex", "auth_index": "a", "is_webui": True}, "POST")
        self.assertEqual(self.hub.oauth["re-1"]["account"], "a")
        self.assertEqual(self.hub.oauth["re-1"]["session"], token)

    def test_account_actions_reject_unknown_accounts(self):
        cookie = self.login()
        with patch.object(self.hub, "request") as request:
            for action in ["relogin", "cooldown", "remove"]:
                self.assertEqual(self.request(f"account/{action}", {"id": "missing"}, cookie=cookie)[0], 404)
        request.assert_not_called()

    def test_reset_options_replaces_externally_spent_credit_without_consuming(self):
        self.hub.quotas["a"] = {"resets": {"available": 2}}
        cookie = self.login()
        response = {"credits": [{"id": "remaining", "reset_type": "codex_rate_limits",
                                 "status": "available", "expires_at": time.time() + 600}]}
        with patch.object(self.hub, "call", return_value=(200, response)) as call:
            status, options, _ = self.request("account/reset-options", {"id": "a"}, cookie=cookie)
        self.assertEqual((status, options["available"], options["items"][0]["id"]), (200, 1, "remaining"))
        self.assertEqual(self.hub.quotas["a"]["resets"], options)
        call.assert_called_once()
        self.assertEqual(call.call_args.args[1], "GET")

    def test_cooldown_reset_uses_auth_index_and_refreshes(self):
        cookie = self.login()
        self.hub.wake.clear()
        with patch.object(self.hub, "request", return_value={"status": "ok"}) as request:
            status, data, _ = self.request("account/cooldown", {"id": "a"}, cookie=cookie)
        self.assertEqual((status, data), (200, {"status": "ok"}))
        request.assert_called_once_with("routing/cooldown/reset", {"auth_index": "a"}, "POST")
        self.assertTrue(self.hub.wake.is_set())

    def test_remove_deletes_one_named_file_and_forgets_latest(self):
        cookie = self.login()
        self.hub.quotas["a"] = {"observed_at": time.time(), "windows": []}
        self.hub.store.save("a", "codex", self.hub.quotas["a"])
        with patch.object(self.hub, "request", return_value={"status": "ok"}) as request, patch.object(self.hub, "read_files"):
            status, data, _ = self.request("account/remove", {"id": "a"}, cookie=cookie)
        self.assertEqual((status, data), (200, {"status": "ok"}))
        request.assert_called_once_with("credentials?name=a.json", method="DELETE")
        self.assertNotIn("all", request.call_args.args[0])
        self.assertNotIn("a", self.hub.quotas)
        self.assertNotIn("a", self.hub.store.load())

    def test_remove_refuses_unsafe_file_names(self):
        cookie = self.login()
        original = self.hub.files
        self.hub.files = [{"auth_index": "a", "name": "../a.json", "provider": "codex"}]
        try:
            with patch.object(self.hub, "request") as request:
                self.assertEqual(self.request("account/remove", {"id": "a"}, cookie=cookie)[0], 400)
            request.assert_not_called()
        finally:
            self.hub.files = original

    def test_error_log_list_and_file(self):
        cookie = self.login()
        listing = {"files": [{"name": "error-1.log", "size": 10, "modified": 5, "path": "/secret"},
                             {"name": "../etc/passwd", "size": 1, "modified": 1}]}
        with patch.object(self.hub, "request", return_value=listing):
            status, data, _ = self.request("logs/errors", cookie=cookie)
        self.assertEqual((status, data), (200, {"files": [{"name": "error-1.log", "size": 10, "modified": 5}]}))
        with patch.object(self.hub, "request") as request:
            self.assertEqual(self.request("logs/errors/file?name=../x.log", cookie=cookie)[0], 400)
        request.assert_not_called()
        big = b"POST /v1/responses\n" + b"x" * ERROR_LOG_LIMIT
        with patch.object(self.hub, "request", return_value=big) as request:
            status, data, _ = self.request("logs/errors/file?name=error-1.log", cookie=cookie)
        request.assert_called_once_with("observability/logs/errors/error-1.log", raw=True)
        self.assertEqual(status, 200)
        self.assertTrue(data["truncated"])
        self.assertTrue(data["text"].startswith("POST /v1/responses"))
        self.assertEqual(len(data["text"]), ERROR_LOG_LIMIT)
        with patch.object(self.hub, "request", side_effect=ProxyError(404, b"{}")):
            self.assertEqual(self.request("logs/errors/file?name=error-1.log", cookie=cookie)[0], 404)

    def test_activity_log_reports_disabled_and_passes_paging(self):
        cookie = self.login()
        with patch.object(self.hub, "request", side_effect=ProxyError(400, b'{"error":"logging to file disabled"}')):
            status, data, _ = self.request("logs/activity", cookie=cookie)
        self.assertEqual((status, data), (200, {"enabled": False, "lines": []}))
        result = {"lines": ["[2026-11-13 03:00:00] ok"], "line-count": 1, "latest-timestamp": 1794500000, "next-cursor": "c2"}
        with patch.object(self.hub, "request", return_value=result) as request:
            status, data, _ = self.request("logs/activity?after=1794499999&limit=9999", cookie=cookie)
        request.assert_called_once_with("observability/logs?limit=500&after=1794499999")
        self.assertEqual(data, {"enabled": True, "lines": result["lines"], "latest": 1794500000, "next_cursor": "c2"})
        with patch.object(self.hub, "request", side_effect=ProxyError(500, b"boom")):
            self.assertEqual(self.request("logs/activity", cookie=cookie)[0], 400)

    def test_enable_activity_log_sets_only_logging_to_file(self):
        cookie = self.login()
        with patch.object(self.hub, "request", return_value=None) as request:
            status, data, _ = self.request("logs/activity/enable", {}, cookie=cookie)
        self.assertEqual((status, data), (200, {"enabled": True}))
        request.assert_called_once_with("config/observability/logs/logging-to-file", True, "PUT")

    def test_mutations_require_csrf_header(self):
        cookie = self.login()
        conn = http.client.HTTPConnection("127.0.0.1", self.server.server_port)
        with patch.object(self.hub, "request") as request:
            conn.request("POST", "/dashboard/api/account/remove", body=json.dumps({"id": "a"}),
                         headers={"Host": "localhost:8318", "Cookie": cookie, "Content-Type": "application/json"})
            self.assertEqual(conn.getresponse().status, 403)
        conn.close()
        request.assert_not_called()

    # --- Client keys ---------------------------------------------------------------

    KEY = {"id": "ck_0123456789ab", "name": "alice", "hint": "abcd", "enabled": True, "providers": ["codex"],
           "accounts": [], "models": ["gpt-5*"], "weekly_token_limit": 5000000, "weekly_tokens": 1200,
           "created_at": "2026-11-15T00:00:00Z", "updated_at": "2026-11-15T00:00:00Z"}
    SECRET = "cpk_" + "a1" * 24

    def test_client_keys_need_a_session_and_csrf_checks(self):
        with patch.object(self.hub, "request") as request:
            self.assertEqual(self.request("keys")[0], 401)
            self.assertEqual(self.request("keys/usage")[0], 401)
            self.assertEqual(self.request("keys/create", {"name": "alice"})[0], 401)
            cookie = self.login()
            self.assertEqual(self.request("keys/create", {"name": "alice"}, cookie=cookie, origin="https://evil.example")[0], 403)
            conn = http.client.HTTPConnection("127.0.0.1", self.server.server_port)
            conn.request("POST", "/dashboard/api/keys/delete", body=json.dumps({"id": self.KEY["id"]}),
                         headers={"Host": "localhost:8318", "Cookie": cookie, "Content-Type": "application/json"})
            self.assertEqual(conn.getresponse().status, 403)
            conn.close()
        request.assert_not_called()

    def test_client_key_input_is_validated_before_the_proxy(self):
        cookie = self.login()
        bad = [("keys/create", {}), ("keys/create", {"name": "  "}), ("keys/create", {"name": "a\nb"}),
               ("keys/create", {"name": "x" * 81}),
               ("keys/create", {"name": "a", "weekly_token_limit": -1}),
               ("keys/create", {"name": "a", "weekly_token_limit": True}),
               ("keys/create", {"name": "a", "weekly_token_limit": "5M"}),
               ("keys/create", {"name": "a", "weekly_token_limit": 10**16}),
               ("keys/create", {"name": "a", "models": ["gpt 5"]}),
               ("keys/create", {"name": "a", "models": "gpt-5"}),
               ("keys/create", {"name": "a", "providers": ["Codex/../x"]}),
               ("keys/create", {"name": "a", "enabled": "yes"}),
               ("keys/update", {"id": self.KEY["id"]}),
               ("keys/update", {"id": "../config", "name": "a"}),
               ("keys/rotate", {"id": "ck_ABC"}), ("keys/delete", {}),
               ("keys/usage?key=ck_x/../y", None)]
        with patch.object(self.hub, "request") as request:
            for path, body in bad:
                status, data, _ = self.request(path, body, cookie=cookie)
                self.assertEqual(status, 400, (path, body))
                self.assertIn("error", data)
        request.assert_not_called()

    def test_client_key_create_sends_clean_fields_and_returns_the_secret_once(self):
        cookie = self.login()
        result = {"key": {**self.KEY, "hash": "deadbeef"}, "secret": self.SECRET}
        with patch.object(self.hub, "request", return_value=result) as request:
            status, data, _ = self.request("keys/create", {
                "name": " alice ", "providers": ["Codex", "codex"], "accounts": ["codex-a@b.json"],
                "models": ["GPT-5*"], "weekly_token_limit": 5000000, "extra": "ignored"}, cookie=cookie)
        self.assertEqual(status, 201)
        request.assert_called_once_with("access/client-keys", {
            "name": "alice", "providers": ["codex"], "accounts": ["codex-a@b.json"], "models": ["gpt-5*"],
            "weekly_token_limit": 5000000}, "POST")
        self.assertEqual(data["secret"], self.SECRET)
        self.assertNotIn("hash", data["key"])
        self.assertEqual(data["key"]["hint"], "abcd")
        # A malformed secret from the proxy is not passed on.
        with patch.object(self.hub, "request", return_value={"key": self.KEY, "secret": "oops"}):
            self.assertEqual(self.request("keys/create", {"name": "a"}, cookie=cookie)[0], 400)

    def test_client_key_secret_is_only_returned_by_create_and_rotate(self):
        cookie = self.login()
        leaky = {**self.KEY, "secret": self.SECRET, "hash": "deadbeef"}
        with patch.object(self.hub, "request", return_value={"keys": [leaky]}) as request:
            status, data, _ = self.request("keys", cookie=cookie)
        request.assert_called_once_with("access/client-keys")
        self.assertEqual(status, 200)
        self.assertEqual(data["keys"], [self.KEY])
        self.assertNotIn(self.SECRET, json.dumps(data))
        with patch.object(self.hub, "request", return_value={"key": leaky, "secret": self.SECRET}) as request:
            status, data, _ = self.request("keys/update", {"id": self.KEY["id"], "enabled": False,
                                                          "weekly_token_limit": 0}, cookie=cookie)
        request.assert_called_once_with(f"access/client-keys/{self.KEY['id']}", {"enabled": False, "weekly_token_limit": 0}, "PATCH")
        self.assertEqual(status, 200)
        self.assertNotIn(self.SECRET, json.dumps(data))
        with patch.object(self.hub, "request", return_value={"key": self.KEY, "secret": self.SECRET}) as request:
            status, data, _ = self.request("keys/rotate", {"id": self.KEY["id"]}, cookie=cookie)
        request.assert_called_once_with(f"access/client-keys/{self.KEY['id']}/rotate", {}, "POST")
        self.assertEqual((status, data["secret"]), (200, self.SECRET))
        with patch.object(self.hub, "request", return_value={"status": "ok"}) as request:
            status, data, _ = self.request("keys/delete", {"id": self.KEY["id"]}, cookie=cookie)
        request.assert_called_once_with(f"access/client-keys/{self.KEY['id']}", method="DELETE")
        self.assertEqual((status, data), (200, {"status": "ok"}))

    def test_client_key_usage_and_options_pass_only_known_fields(self):
        cookie = self.login()
        bucket = {"key_id": self.KEY["id"], "hour": "2026-11-15T05:00:00Z", "provider": "codex", "account": "a",
                  "model": "gpt-5", "requests": 3, "failed": 1, "input_tokens": 300, "output_tokens": 150,
                  "cache_read_tokens": 20, "tokens": 450, "client_ip": "203.0.113.9"}
        with patch.object(self.hub, "request", return_value={"since": "2026-11-08T06:00:00Z", "buckets": [bucket]}) as request:
            status, data, _ = self.request(f"keys/usage?hours=99999&key={self.KEY['id']}", cookie=cookie)
        request.assert_called_once_with(f"access/client-keys/usage?hours=2160&key={self.KEY['id']}")
        self.assertEqual(status, 200)
        self.assertEqual(data["buckets"][0]["hour"], 1794718800.0)
        self.assertEqual(data["buckets"][0]["tokens"], 450)
        self.assertNotIn("client_ip", data["buckets"][0])
        options = {"providers": ["codex"], "accounts": [{"id": "a", "provider": "codex", "label": "a@b", "disabled": False,
                                                         "token": "secret"}], "models": [{"id": "gpt-5", "providers": ["codex"]}]}
        with patch.object(self.hub, "request", return_value=options):
            status, data, _ = self.request("keys/options", cookie=cookie)
        self.assertEqual(status, 200)
        self.assertNotIn("token", data["accounts"][0])

    def test_client_key_proxy_errors_are_explained(self):
        cookie = self.login()
        with patch.object(self.hub, "request", side_effect=ProxyError(404, b'{"error":"client key not found"}')):
            status, data, _ = self.request("keys/delete", {"id": self.KEY["id"]}, cookie=cookie)
        self.assertEqual(status, 404)
        self.assertIn("no longer exists", data["error"])
        with patch.object(self.hub, "request", side_effect=ProxyError(404, b"404 page not found")):
            status, data, _ = self.request("keys", cookie=cookie)
        self.assertEqual(status, 502)
        self.assertIn("Update CLIProxyAPI", data["error"])

    def test_client_base_url_override_and_90d_snapshot(self):
        cookie = self.login()
        with patch("server.CLIENT_BASE_URL", "https://batman.tailnet.ts.net:8317"):
            with patch.object(self.hub, "request", return_value={"keys": []}):
                status, data, _ = self.request("keys", cookie=cookie)
        self.assertEqual(status, 200)
        self.assertEqual(data["base_url"], "https://batman.tailnet.ts.net:8317")
        with patch.object(self.hub, "snapshot", return_value={"accounts": []}) as snap:
            status, _, _ = self.request("snapshot?hours=2160", cookie=cookie)
        self.assertEqual(status, 200)
        snap.assert_called_once_with(2160)


class CooldownTests(unittest.TestCase):
    def test_cooldown_until_is_latest_retry(self):
        raw = {"auth_index": "a", "provider": "codex", "cooldowns": [
            {"reason": "quota", "retry_at": "2026-11-13T03:00:00Z"},
            {"reason": "quota", "retry_at": "2026-11-13T04:00:00Z"}]}
        with patch("server.time.time", return_value=1794542399):
            account = safe_account(raw)
            self.assertEqual(account["cooldown_until"], 1794542400.0)
            self.assertEqual(len(account["cooldowns"]), 1)
        with patch("server.time.time", return_value=1794542400):
            self.assertEqual(safe_account(raw)["cooldowns"], [])
        self.assertIsNone(safe_account({"auth_index": "b", "provider": "codex"})["cooldown_until"])


class DeployTests(unittest.TestCase):
    def test_deploy_copies_dist_when_present_and_preserves_frontend_only(self):
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            src = base / "src"
            hub = base / "hub"
            target = hub / "dashboard"
            (src / "assets").mkdir(parents=True)
            (hub / "static").mkdir(parents=True)
            target.mkdir(parents=True)
            for name in ("server.py", "index.html", "README.md", "DESIGN.md"):
                (src / name).write_text(f"new-{name}")
            (src / "assets" / "geist-sans.woff2").write_bytes(b"font")
            core = [hub / "cli-proxy-api", hub / "config.yaml", hub / "static" / "management.html"]
            for p in core:
                p.write_text(f"protected-{p.name}")

            # 1. Without dist/, --frontend-only deploys index.html + assets without restarting or touching server.py.
            (target / "server.py").write_text("old-server")
            with patch.object(dashboard_deploy, "ROOT", src), \
                    patch.object(dashboard_deploy, "TARGET", target), \
                    patch.object(dashboard_deploy, "CORE", core), \
                    patch("sys.argv", ["deploy.py", "--frontend-only"]), \
                    patch("deploy.subprocess.run") as run_cmd:
                dashboard_deploy.main()
            run_cmd.assert_not_called()
            self.assertEqual((target / "server.py").read_text(), "old-server")
            self.assertEqual((target / "index.html").read_text(), "new-index.html")
            self.assertFalse((target / "dist").exists())

            # 2. With dist/, --frontend-only deploys dist/ (replacing stale files) + index.html + assets without restart.
            (target / "dist" / "assets").mkdir(parents=True)
            (target / "dist" / "assets" / "stale.js").write_text("stale")
            (src / "dist" / "assets").mkdir(parents=True)
            (src / "dist" / "index.html").write_text("vite-index")
            (src / "dist" / "assets" / "app.js").write_text("vite-app")
            with patch.object(dashboard_deploy, "ROOT", src), \
                    patch.object(dashboard_deploy, "TARGET", target), \
                    patch.object(dashboard_deploy, "CORE", core), \
                    patch("sys.argv", ["deploy.py", "--frontend-only"]), \
                    patch("deploy.time.time", return_value=2000000001), \
                    patch("deploy.subprocess.run") as run_cmd:
                dashboard_deploy.main()
            run_cmd.assert_not_called()
            self.assertEqual((target / "server.py").read_text(), "old-server")
            self.assertEqual((target / "dist" / "index.html").read_text(), "vite-index")
            self.assertEqual((target / "dist" / "assets" / "app.js").read_text(), "vite-app")
            self.assertFalse((target / "dist" / "assets" / "stale.js").exists())

            # 3. Full deploy copies server.py + dist/ and restarts the service.
            with patch.object(dashboard_deploy, "ROOT", src), \
                    patch.object(dashboard_deploy, "TARGET", target), \
                    patch.object(dashboard_deploy, "CORE", core), \
                    patch("sys.argv", ["deploy.py"]), \
                    patch("deploy.time.time", return_value=2000000002), \
                    patch("deploy.subprocess.run") as run_cmd:
                dashboard_deploy.main()
            run_cmd.assert_called_once()
            self.assertEqual((target / "server.py").read_text(), "new-server.py")


if __name__ == "__main__":
    unittest.main()
