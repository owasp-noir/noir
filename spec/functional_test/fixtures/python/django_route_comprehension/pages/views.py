from django.http import HttpResponse


def _reply(tag):
    def view(request, **kwargs):
        return HttpResponse(tag)

    return view


alpha = _reply("alpha")
beta = _reply("beta")
names = _reply("names")
pct = _reply("pct")
fmt = _reply("fmt")
literal = _reply("literal")
ka = _reply("ka")
kb = _reply("kb")
kc = _reply("kc")
ia = _reply("ia")
ib = _reply("ib")
fa = _reply("fa")
fb = _reply("fb")
ma = _reply("ma")
mz = _reply("mz")
ra = _reply("ra")
rb = _reply("rb")
ga = _reply("ga")
gb = _reply("gb")
ordinary = _reply("ordinary")
na = _reply("na")
nb = _reply("nb")
paged = _reply("paged")


def sa(request, pk):
    return HttpResponse("sa")


def sb(request, pk):
    return HttpResponse("sb")
