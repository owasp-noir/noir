class Options(dict):
    def __contains__(self, name):
        return super().__contains__(name)


class Empty(dict):
    def __init__(self, data):
        super().__init__()


class Custom(dict):
    def __new__(cls, data):
        return {}


class Unrelated:
    def __init__(self, data):
        self.data = data

    def get(self, name):
        return None


def dict(data):
    return {}
