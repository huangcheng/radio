"""Session secret validation and safe admin bootstrap."""

import os

# Must run before any app import: settings validate the secret at import.
os.environ.setdefault(
    "RADIO_SESSION_SECRET", "test-secret-0123456789abcdef0123456789abcdef"
)