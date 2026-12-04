from flask import jsonify, request


def register():
    data = request.get_json()
    is_admin = bool(data.get("admin", False))
    return jsonify({"username": data.get("username"), "admin": is_admin})


def update_email(
    username,
    body,
):
    notify = body.get("notify", True)
    return jsonify({"username": username, "email": body["email"], "notify": notify})


class Audit:
    def search(self):
        return request.args.get("audit_only")


def search():
    page = request.args.get("page", "1")
    return jsonify({"q": request.args.get("q"), "page": page})


def login(body):
    return jsonify({"username": body["username"], "otp": body.get("otp")})
