import dash

dash.register_page(__name__, path_template="/users/<user_id>")
