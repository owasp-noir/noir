from flask import request
from flask_appbuilder.api import expose

from app.base_api import BaseResourceApi


class DashboardRestApi(BaseResourceApi):
    resource_name = "dashboard"

    @expose("/<pk>/charts", methods=("GET",))
    def get_charts(self, pk):
        return self.response(200)

    @expose("/activity/")
    def activity(self):
        from app.filters import activity_page as render

        values = request.args
        return [render(self, filters=values) for item in items]

    @expose("/columns/")
    def columns(self):
        return [self._columns() for item in items]

    def _columns(self):
        return request.args.get("search")

    @expose("/plain/")
    def plain(self):
        from app.filters.activity import other_page as render

        # Neither the unrelated receiver nor the old mapping is live.
        values = request.args
        values = {}
        other._columns()
        [self._columns() for self in others]
        return render(self, filters=values)


class Other:
    def _columns(self):
        return request.args.get("other")
