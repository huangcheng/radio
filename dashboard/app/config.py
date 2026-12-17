"""Dashboard settings from environment."""

from functools import lru_cache

from pydantic import Field
from pydantic_settings import BaseSettings, SettingsConfigDict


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
    session_secret: str = Field(default="change-me-in-production", alias="RADIO_SESSION_SECRET")
    jwt_ttl_sec: int = Field(default=60 * 60 * 24 * 7, alias="RADIO_JWT_TTL_SEC")
    admin_user: str = Field(default="", alias="RADIO_ADMIN_USER")
    admin_password: str = Field(default="", alias="RADIO_ADMIN_PASSWORD")
    cookie_name: str = Field(default="radio_session", alias="RADIO_COOKIE_NAME")
    cookie_secure: bool = Field(default=False, alias="RADIO_COOKIE_SECURE")
    station_timeout_sec: float = Field(default=3.0, alias="RADIO_STATION_TIMEOUT_SEC")


@lru_cache
def get_settings() -> Settings:
    return Settings()


settings = get_settings()
