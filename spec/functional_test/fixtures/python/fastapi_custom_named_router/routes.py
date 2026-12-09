from user_api import UserAPI

router = UserAPI(
    prefix="/v1",
)


@router.get("/users/{user_id}")
def get_user(user_id: int):
    return {"user_id": user_id}
