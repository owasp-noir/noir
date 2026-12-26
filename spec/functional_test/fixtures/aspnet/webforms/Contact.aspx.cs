using System;
using System.Web;

public partial class Contact : System.Web.UI.Page
{
    // public void Ignored([QueryString("unused")] string sample) {}
    public void SelectData([System.Web.ModelBinding.QueryString("category")] int? categoryId) {}

    protected void Page_Load(object sender, EventArgs e)
    {
        string topic = Request.QueryString["topic"];
    }
}
