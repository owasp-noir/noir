<%@ WebHandler Language="C#" Class="Upload" %>
using System.Web;

public class Upload : IHttpHandler
{
    public void ProcessRequest(HttpContext context)
    {
        var name = context.Request.Form["fileName"];
    }

    public bool IsReusable { get { return false; } }
}
