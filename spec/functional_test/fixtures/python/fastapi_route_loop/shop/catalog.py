from shop.views import product_detail, product_delete

CATALOG_ROUTES = [
    ("/catalog/detail", product_detail, ["GET"]),
    ("/catalog/delete", product_delete, ["DELETE"]),
]
