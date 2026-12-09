<%@ Language=VBScript %>
<%
itemId = Request.QueryString.Item("item")
sessionId = Request.Cookies.Item("session")
csrf = Request.Form.Item("csrf")
dynamic = Request.Cookies.Item("session_" & userId)
%>
