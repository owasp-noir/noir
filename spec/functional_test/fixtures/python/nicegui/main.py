from nicegui import ui as view, APIRouter, app

router = APIRouter(prefix="/reports")


def display_name(lang):
    return lang.upper()


@view.page("/users/{uid:int}")
def profile(uid: int, client, lang: str = "en"):
    view.label(display_name(lang))


@router.page("/summary")
def summary(year: int):
    view.label(str(year))


@app.post("/refresh")
def refresh():
    return True


app.include_router(router, prefix="/admin")
view.run()
