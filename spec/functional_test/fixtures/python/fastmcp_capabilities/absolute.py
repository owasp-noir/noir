from pkg.common.server import mcp


@mcp.prompt()
def absolute_call(message):
    return message


def hide_receiver(mcp):
    @mcp.prompt
    def parameter_shadow(value):
        return value
