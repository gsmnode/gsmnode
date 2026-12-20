"""Tests for re-pointing an entry, re-authenticating it and editing a target.

Run from the "Home Assistant Plugin" folder:

    python -m unittest discover tests
"""
import asyncio
import unittest
from types import SimpleNamespace
from unittest.mock import AsyncMock, MagicMock, patch

import ha_stubs

config_flow = ha_stubs.load("config_flow")

OLD = "http://192.168.1.50:8080"
NEW = "https://sms.example.com"
EMAIL = "me@example.com"


def make_entry(**overrides):
    fields = {
        "entry_id": "entry1",
        "unique_id": f"{OLD}::{EMAIL}",
        "title": f"{EMAIL} ({OLD})",
        "data": {
            "api_base": OLD,
            "email": EMAIL,
            "password": "old",
            "device_id": "pixel",
            "webhook_id": "hook",
            "webhook_secret": "secret",
        },
        "options": {},
        "update_listeners": [object()],
    }
    return SimpleNamespace(**{**fields, **overrides})


def make_flow(entry, taken=None, changed=True):
    """A config flow over `entry`, on a login that always succeeds."""
    flow = config_flow.GsmNodeConfigFlow()
    flow.hass = MagicMock()
    flow.hass.config_entries.async_entry_for_domain_unique_id.return_value = taken
    flow.hass.config_entries.async_update_entry.return_value = changed
    flow._get_reconfigure_entry = lambda: entry
    flow._get_reauth_entry = lambda: entry
    flow._async_validate = AsyncMock(return_value=None)
    return flow


def settings(**overrides):
    return {"api_base": OLD, "email": EMAIL, "password": "new", **overrides}


class TestReconfigure(unittest.TestCase):
    def run_step(self, flow, user_input):
        with patch.object(
            config_flow, "async_remove_events", AsyncMock(), create=True
        ) as self.removed:
            return asyncio.run(flow.async_step_reconfigure(user_input))

    def test_server_can_move(self):
        """The whole point of the step: the same entry on a new address."""
        entry = make_entry()
        flow = make_flow(entry)
        result = self.run_step(flow, settings(api_base=f"{NEW}/"))

        self.assertEqual(result, {"type": "abort", "reason": "reconfigure_successful"})
        saved = flow.hass.config_entries.async_update_entry.call_args
        self.assertEqual(saved.args, (entry,))
        self.assertEqual(saved.kwargs["unique_id"], f"{NEW}::{EMAIL}")
        self.assertEqual(saved.kwargs["title"], f"{EMAIL} ({NEW})")
        self.assertEqual(saved.kwargs["data"]["api_base"], NEW)
        self.assertEqual(saved.kwargs["data"]["webhook_id"], "hook")

    def test_renamed_entry_keeps_its_name(self):
        flow = make_flow(make_entry(title="Office"))
        self.run_step(flow, settings(api_base=NEW))
        saved = flow.hass.config_entries.async_update_entry.call_args.kwargs
        self.assertEqual(saved["title"], "Office")

    def test_refuses_an_account_another_entry_has(self):
        flow = make_flow(make_entry(), taken=make_entry(entry_id="other"))
        result = self.run_step(flow, settings(api_base=NEW))
        self.assertEqual(result["reason"], "already_configured")
        flow.hass.config_entries.async_update_entry.assert_not_called()

    def test_own_account_is_not_a_conflict(self):
        entry = make_entry()
        result = self.run_step(make_flow(entry, taken=entry), settings())
        self.assertEqual(result["reason"], "reconfigure_successful")

    def test_default_phone_can_be_cleared(self):
        """An emptied optional field is simply absent from the input."""
        flow = make_flow(make_entry())
        self.run_step(flow, settings())
        saved = flow.hass.config_entries.async_update_entry.call_args.kwargs
        self.assertNotIn("device_id", saved["data"])

    def test_old_subscriptions_are_dropped_when_the_account_changes(self):
        """Otherwise the gateway left behind keeps posting here as well."""
        entry = make_entry(options={"events": ["sms:received"]})
        self.run_step(make_flow(entry), settings(api_base=NEW))
        self.removed.assert_awaited_once()

        self.run_step(make_flow(entry), settings())
        self.removed.assert_not_awaited()


class TestReload(unittest.TestCase):
    """The update listener reloads a running entry; nothing else has one."""

    def reauth(self, entry, changed=True):
        flow = make_flow(entry, changed=changed)
        result = asyncio.run(flow.async_step_reauth_confirm({"password": "new"}))
        self.assertEqual(result, {"type": "abort", "reason": "reauth_successful"})
        saved = flow.hass.config_entries.async_update_entry.call_args.kwargs
        self.assertEqual(saved["data"], {**entry.data, "password": "new"})
        return flow.hass.config_entries.async_schedule_reload

    def test_listener_does_the_reload(self):
        self.reauth(make_entry()).assert_not_called()

    def test_entry_that_never_loaded_is_reloaded(self):
        self.reauth(make_entry(update_listeners=[])).assert_called_once_with("entry1")

    def test_unchanged_entry_is_reloaded(self):
        """Saving the same password again tells the listener nothing."""
        self.reauth(make_entry(), changed=False).assert_called_once_with("entry1")


class TestTargetSim(unittest.TestCase):
    def test_typed_slot_keeps_the_current_sim(self):
        """With no SIMs reported, the saved slot must still be pre-filled.

        Otherwise the field arrives empty, and saving an unrelated change moves
        the target onto the phone's default SIM.
        """
        flow = config_flow.NotificationTargetSubentryFlow()
        flow._sim_options = lambda: []
        schema, _ = flow._sim_schema(1)
        self.assertEqual(
            schema, (config_flow.SIM_FALLBACK_SCHEMA, {"sim_number": 1})
        )

        schema, _ = flow._sim_schema(None)
        self.assertIs(schema, config_flow.SIM_FALLBACK_SCHEMA)


if __name__ == "__main__":
    unittest.main()
