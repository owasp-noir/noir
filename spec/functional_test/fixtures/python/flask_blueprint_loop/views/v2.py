from flask import Blueprint

users_v2 = Blueprint("users_v2", __name__)


@users_v2.get("/users/<int:uid>")
def v2_user(uid):
    return "v2"
