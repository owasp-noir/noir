import cherrypy
class Root:
    @cherrypy.expose
    def index(self):
        return "ok"

DOCUMENTATION = """
cherrypy.quickstart(Root(), "/ghost")
"""; cherrypy.quickstart(Root(), """/live""")
