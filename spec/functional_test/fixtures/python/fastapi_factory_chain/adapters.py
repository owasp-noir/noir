from builders import build


def make(section="/all"):
    return forward(name=section)


def forward(name):
    return build(name)


def loop():
    return other()


def other():
    return loop()


def maybe():
    if enabled:
        return build("/experimental")
    return build("/fallback")
