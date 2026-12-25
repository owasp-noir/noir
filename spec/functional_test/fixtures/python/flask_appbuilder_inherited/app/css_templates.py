from flask_appbuilder.api import expose

from app.base_api import BaseResourceApi
from app.constants import RouteMethod


class FiltersMixin:
    def get_list(self, **kwargs):
        return super().get_list(**kwargs)


class CssTemplateRestApi(FiltersMixin, BaseResourceApi):
    include_route_methods = RouteMethod.REST_MODEL_VIEW_CRUD_SET | {
        RouteMethod.RELATED,
        "bulk_delete",
    }
    resource_name = "css_template"

    @expose("/", methods=("GET",))
    def get_list(self, **kwargs):
        return super().get_list(**kwargs)
