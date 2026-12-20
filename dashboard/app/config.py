"""Dashboard settings from environment."""

from functools import lru_cache

from pydantic import Field
from pydantic_settings import BaseSettings, SettingsConfigDict

# Public placeholder values that must never sign real sessions.
PLACEHOLDER_SECRETS = frozenset(
    {"change-me-in-production", "dev-secret", "replace-with-a-long-random-string"}
)


def validate_secret(secret: str) -> None:
    """Refuse missing, placeholder, or short signing secrets at startup."""
    if not secret or secret in PLACEHOLDER_SECRETS or len(secret) < 32:
        raise RuntimeError(
            "RADIO_SESSION_SECRET must be set to a random string of at least "
            "32 characters (generate one with: openssl rand -hex 32)"
        )


class Settings(BaseSettings):
    model_config = SettingsConfigDict(
        env_file=".env",
        extra="ignore",
        populate_by_name=True,
    )

    station_url: str = Field(default="http://127.0.0.1:8000", alias="RADIO_STATION_URL")
    database_url: str = Field(
        default="postgresql://radio:radio@127.0.0.1:5432/radio",
        alias="DATABASE_URL",
    )
    session_secret: str = Field(alias="RADIO_SESSION_SECRET")
    jwt_ttl_sec: int = Field(default=60 * 60 * 24, alias="RADIO_JWT_TTL_SEC")
    admin_user: str = Field(default="", alias="RADIO_ADMIN_USER")
    admin_password: str = Field(default="", alias="RADIO_ADMIN_PASSWORD")
    cookie_name: str = Field(default="radio_session", alias="RADIO_COOKIE_NAME")
    cookie_secure: bool = Field(default=True, alias="RADIO_COOKIE_SECURE")
    station_timeout_sec: float = Field(default=3.0, alias="RADIO_STATION_TIMEOUT_SEC")
    control_token: str = Field(default="", alias="RADIO_CONTROL_TOKEN")


@lru_cache
def get_settings() -> Settings:
    return Settings()


settings = get_settings()
validate_secret(settings.session_secret)
