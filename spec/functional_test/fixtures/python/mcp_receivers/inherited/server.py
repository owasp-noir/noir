from .base import Foundation, Mixin
from . import base


class RegionalServer(Mixin, Foundation):
    pass


class BackupServer(base.Foundation):
    pass


app = RegionalServer(name="inherited")
backup = BackupServer(name="backup")


@app.tool()
def region(code):
    return code


@backup.prompt
def standby(message):
    return message


def register(receiver: "RegionalServer"):
    @receiver.tool
    def ambiguous_project(value):
        return value
