<!-- #include file="panel.inc" -->
<form method="post">
  <input name="remember" />
  <input name="unread" />
</form>
<%
Dim remember : remember = Request.Form("remember")
' unused = Request.Form("unread")
%>
