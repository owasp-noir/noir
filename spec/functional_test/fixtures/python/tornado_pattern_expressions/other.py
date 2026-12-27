from handlers import Page

# The same constant name as in table.py, with another value.
PREFIX = "/v2"
LIVE = "/other-live"

other_handlers = [(PREFIX + r"/samename", Page)]
