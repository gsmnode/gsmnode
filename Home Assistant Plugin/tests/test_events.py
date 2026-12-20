"""Tests for keeping the gateway's webhook subscriptions in step.

Run from the "Home Assistant Plugin" folder:

    python -m unittest discover tests
"""
import asyncio
import unittest
from types import SimpleNamespace
from unittest.mock import MagicMock, patch

import ha_stubs

events = ha_stubs.load("events")
client_module = ha_stubs.load("client")

URL = "http://ha.local:8123/api/webhook/abc123"


class FakeGateway:
    """The API Server's webhook list, as the client sees it."""

    def __init__(self, hooks, down=False):
        self.hooks = [dict(hook) for hook in hooks]
        self.down = down
        self.created = []
        self.deleted = []

    async def async_list_webhooks(self):
        if self.down:
            raise client_module.GsmNodeConnectionError("no route")
        return list(self.hooks)

    async def async_delete_webhook(self, hook_id):
        self.deleted.append(hook_id)

    async def async_create_webhook(self, event, url, secret=None):
        self.created.append((event, url, secret))


def set_up(gateway, **data):
    """Run async_setup_events; returns the entry data saved along the way."""
    entry = SimpleNamespace(
        data={"webhook_id": "abc123", "webhook_secret": "secret", **data},
        options={"events": ["sms:received"]},
        async_on_unload=MagicMock(),
    )
    hass = MagicMock()
    with (
        patch.object(events, "_callback_url", return_value=URL),
        patch.object(events, "_is_local", return_value=True),
    ):
        asyncio.run(events.async_setup_events(hass, entry, gateway))
    update = hass.config_entries.async_update_entry
    return update.call_args.kwargs["data"] if update.called else None


OURS = {"id": "1", "event": "sms:received", "url": URL}
THEIRS = {"id": "2", "event": "sms:received", "url": "http://elsewhere/api/webhook/other"}


class TestSigningUpgrade(unittest.TestCase):
    def test_subscription_made_before_signing_is_replaced(self):
        """The gateway cannot sign with a secret it was never given.

        Left in place, every delivery would arrive unsigned and be refused, so
        an upgraded entry would stop hearing events for good.
        """
        gateway = FakeGateway([OURS, THEIRS])
        saved = set_up(gateway)
        self.assertEqual(gateway.deleted, ["1"])
        self.assertEqual(gateway.created, [("sms:received", URL, "secret")])
        self.assertTrue(saved["webhook_signed"])
        self.assertEqual(saved["webhook_secret"], "secret")

    def test_signed_subscription_is_left_alone(self):
        gateway = FakeGateway([OURS])
        self.assertIsNone(set_up(gateway, webhook_signed=True))
        self.assertEqual((gateway.deleted, gateway.created), ([], []))

    def test_unreachable_gateway_is_tried_again_next_time(self):
        self.assertIsNone(set_up(FakeGateway([OURS], down=True)))


class TestEventDeviceId(unittest.TestCase):
    """The gateway's webhooks name a phone by database record id."""

    def fire(self, record_id, devices):
        coordinator = ha_stubs.load("coordinator")
        entry = SimpleNamespace(
            data={"webhook_id": "abc123"},
            runtime_data=SimpleNamespace(
                data=coordinator.GsmNodeData(devices=devices)
            ),
        )
        hass = MagicMock()
        hass.config_entries.async_entries.return_value = [entry]

        async def read():
            return b""

        body = {"event": "sms:received", "device_id": record_id, "payload": {"message": "hi"}}
        with patch.object(events, "json_loads", return_value=body):
            asyncio.run(
                events._handle_webhook(hass, "abc123", SimpleNamespace(read=read))
            )
        return hass.bus.async_fire.call_args.args[1]

    def test_matches_the_entity(self):
        data = self.fire("rec1", [{"id": "rec0", "device_id": "other"},
                                  {"id": "rec1", "device_id": "pixel"}])
        self.assertEqual(data["device_id"], "pixel")
        self.assertEqual(data["device_record_id"], "rec1")
        self.assertEqual(data["message"], "hi")

    def test_phone_not_seen_yet_keeps_the_record_id(self):
        data = self.fire("rec9", [])
        self.assertEqual(data["device_id"], "rec9")


if __name__ == "__main__":
    unittest.main()
