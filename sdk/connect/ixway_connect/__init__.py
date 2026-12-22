"""Local harness configuration. No inference, account creation, or fallback."""

__version__ = "0.1.0"


class ConnectError(Exception):
    """A diagnostic that may be displayed without revealing credentials."""
