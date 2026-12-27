CLIENT = "X-Client"


def read_value(data, key):
    return data.get(key)


def read_session(cookies):
    return cookies.get("session")
