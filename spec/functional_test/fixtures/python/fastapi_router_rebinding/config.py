from pydantic_settings import BaseSettings


class Settings(BaseSettings):
    api_prefix: str = "/default"


def get_settings():
    return Settings()
