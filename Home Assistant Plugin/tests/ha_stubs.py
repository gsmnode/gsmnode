"""Just enough of Home Assistant to import the integration without it.

The config flow and the webhook reconciliation carry real logic, but importing
them pulls in homeassistant, voluptuous and aiohttp, none of which the test job
installs. This puts stand-ins for all three in sys.modules: anything the tests
do not look at is a MagicMock, and only the classes the integration inherits
from, raises or catches are real ones.
"""
import importlib
import importlib.abc
import importlib.machinery
import sys
import types
from pathlib import Path
from unittest.mock import MagicMock

_ROOT = Path(__file__).resolve().parents[1] / "custom_components"
_STUBBED = ("homeassistant", "voluptuous", "aiohttp")


class AbortFlow(Exception):
    """What a flow raises to end itself, carrying the reason."""

    def __init__(self, reason):
        super().__init__(reason)
        self.reason = reason


class HomeAssistantError(Exception):
    """Keeps the translation key, which is what the tests assert on."""

    def __init__(self, *args, translation_key=None, **kwargs):
        super().__init__(translation_key or "")
        self.translation_key = translation_key


class ServiceValidationError(HomeAssistantError):
    pass


class _Flow:
    """The flow surface the integration calls, returning what it was given."""

    def __init_subclass__(cls, domain=None, **kwargs):
        super().__init_subclass__(**kwargs)

    def async_show_form(self, **kwargs):
        return {"type": "form", **kwargs}

    def async_abort(self, reason):
        return {"type": "abort", "reason": reason}

    def add_suggested_values_to_schema(self, schema, suggested):
        return (schema, dict(suggested))


class _Generic:
    def __init__(self, *args, **kwargs):
        pass

    def __class_getitem__(cls, item):
        return cls


_REAL = {
    "homeassistant.data_entry_flow": {"AbortFlow": AbortFlow},
    "homeassistant.config_entries": {
        "ConfigFlow": _Flow,
        "ConfigSubentryFlow": _Flow,
        "OptionsFlow": _Flow,
        "ConfigEntry": _Generic,
    },
    "homeassistant.const": {
        "CONF_EMAIL": "email",
        "CONF_NAME": "name",
        "CONF_PASSWORD": "password",
        "CONF_TYPE": "type",
    },
    "homeassistant.core": {"callback": lambda func: func},
    "homeassistant.exceptions": {
        "ConfigEntryAuthFailed": type("ConfigEntryAuthFailed", (Exception,), {}),
        "HomeAssistantError": HomeAssistantError,
        "ServiceValidationError": ServiceValidationError,
    },
    "homeassistant.helpers.network": {
        "NoURLAvailableError": type("NoURLAvailableError", (Exception,), {}),
    },
    "homeassistant.helpers.update_coordinator": {"DataUpdateCoordinator": _Generic},
    "aiohttp": {"ClientError": type("ClientError", (Exception,), {})},
}


class _StubModule(types.ModuleType):
    __path__ = []  # looks like a package, so its submodules import too

    def __getattr__(self, name):
        if name.startswith("__"):
            raise AttributeError(name)
        value = MagicMock(name=f"{self.__name__}.{name}")
        setattr(self, name, value)
        return value


class _StubFinder(importlib.abc.MetaPathFinder, importlib.abc.Loader):
    def find_spec(self, fullname, path=None, target=None):
        if fullname.split(".")[0] in _STUBBED:
            return importlib.machinery.ModuleSpec(fullname, self, is_package=True)
        return None

    def create_module(self, spec):
        module = _StubModule(spec.name)
        vars(module).update(_REAL.get(spec.name, {}))
        return module

    def exec_module(self, module):
        pass


def load(name):
    """Import one of the integration's modules against the stand-ins."""
    if not any(isinstance(finder, _StubFinder) for finder in sys.meta_path):
        sys.meta_path.insert(0, _StubFinder())
    if str(_ROOT) not in sys.path:
        sys.path.insert(0, str(_ROOT))
    return importlib.import_module(f"gsmnode.{name}")
