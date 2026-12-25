def activity_page(api, filters):
    return parse_filters(filters)


def parse_filters(values):
    def ignored():
        return values.get("unused")

    page = values.get("page")
    term = values["q"]
    values = {}
    return page, term, values.get("internal")


def other_page(api, filters):
    return filters.get("other")
