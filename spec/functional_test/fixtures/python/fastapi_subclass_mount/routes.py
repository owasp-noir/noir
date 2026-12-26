from fastapi import APIRouter

router = APIRouter()


@router.get("/books/{isbn}")
async def find(isbn: str):
    return isbn
