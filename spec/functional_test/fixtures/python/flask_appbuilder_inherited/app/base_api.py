from flask_appbuilder.api import ModelRestApi, expose
from flask_appbuilder.api import (
    rison as parse_filters,
)
from other import rison


class BaseResourceApi(ModelRestApi):
    @expose("/related/<column_name>", methods=("GET",))
    @parse_filters()
    def related(self, column_name, **kwargs):
        return self.response(200)

    @expose("/distinct/<column_name>", methods=("GET",))
    @rison()
    def distinct(self, column_name):
        return self.response(200)
