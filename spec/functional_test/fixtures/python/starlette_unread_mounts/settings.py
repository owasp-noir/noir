import os

KNOWN = "/known"
PATCHED = "/patched-old"
REBOUND = "/rebound-old"
REBOUND = "/rebound"
EXTENDED = "/extended-old"
EXTENDED += "/more"
ENVIRON = os.environ.get("PREFIX", "/environ-default")
DYNAMIC = f"/dynamic/{ENVIRON}"
GLOBAL = "/global-old"
if os.environ.get("FLAG"):
    BRANCH = "/branch-on"
else:
    BRANCH = "/branch-off"
try:
    from generated import TRIED
except ImportError:
    TRIED = "/tried"


def configure():
    global GLOBAL
    GLOBAL = "/global"


class Settings:
    ATTRIBUTE = "/class-attribute"


settings = Settings()
