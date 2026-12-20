"""Tests for reading MMS attachments off disk.

Run from the "Home Assistant Plugin" folder:

    python -m unittest discover tests
"""
import asyncio
import tempfile
import unittest
from pathlib import Path
from unittest.mock import MagicMock

import ha_stubs

services = ha_stubs.load("services")


def read(paths):
    hass = MagicMock()
    hass.config.is_allowed_path.return_value = True

    async def run_job(func, *args):
        return func(*args)

    hass.async_add_executor_job = run_job
    return asyncio.run(services._async_attachments(hass, paths))


class TestAttachments(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.file = Path(folder.name) / "snapshot.jpg"

    def test_a_full_message_fits_the_gateways_limit(self):
        """As many files as allowed, each as large as allowed, in one body."""
        self.file.write_bytes(b"x" * services.MAX_ATTACHMENT_BYTES)
        out = read([str(self.file)] * services.MAX_ATTACHMENTS)
        self.assertLess(sum(len(part["data"]) for part in out), 32 * 1024 * 1024)

    def test_too_many_files_are_refused_before_sending(self):
        self.file.write_bytes(b"x")
        with self.assertRaises(ha_stubs.ServiceValidationError) as caught:
            read([str(self.file)] * (services.MAX_ATTACHMENTS + 1))
        self.assertEqual(caught.exception.translation_key, "too_many_attachments")


if __name__ == "__main__":
    unittest.main()
