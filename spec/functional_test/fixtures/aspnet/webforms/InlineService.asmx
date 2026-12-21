<%@ WebService Language="C#" Class="InlineService" %>
using System.Web.Services;

public class InlineService : WebService
{
    [WebMethod]
    public string Echo(string text, int count)
    {
        return text;
    }
}
