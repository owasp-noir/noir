from dash import Dash as Dashboard

ROOT = "/reports/"
app = Dashboard(__name__, routes_pathname_prefix=ROOT, use_pages=True, health_endpoint="health")
