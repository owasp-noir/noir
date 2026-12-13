from flask import Flask, request

app = Flask(__name__)


@app.get("/weather/<city>")
def forecast(city):
    units = request.args.get("units", "metric")
    return {"city": city, "units": units}


@app.post("/alerts")
def subscribe():
    city = request.form.get("city")
    email = request.form.get("email")
    return {"city": city, "email": email}, 201
