import connexion

app = connexion.App(__name__, specification_dir="./")
# `api.status.health` has no implementation yet: Connexion answers 501 for it.
app.add_api("openapi.yml", resolver_error=501)

if __name__ == "__main__":
    app.run(port=8080)
