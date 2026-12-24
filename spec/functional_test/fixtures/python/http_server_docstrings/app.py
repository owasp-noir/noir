from http.server import BaseHTTPRequestHandler

DOCUMENTATION = r"""한글 설명
class Example(BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path == "/documented-only":
            pass
"""

class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        """inline docs"""; self.headers.get("X-Inline")
        """
        if self.path == "/handler-docstring":
            self.headers.get("X-Example")
        """; self.headers.get("X-Closing")
        title = f"""Tenant: {self.headers.get('X-Template')}"""
        if self.path == "/live":
            self.headers.get("X-Tenant")

class OtherHandler(BaseHTTPRequestHandler):
    def do_GET(self):
        """self.path == '/inline-documentation'"""
        if self.path == "/other":
            pass
