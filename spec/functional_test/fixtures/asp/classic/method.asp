<%@ Language=VBScript %>
<%
If Request.ServerVariables.Item("REQUEST_METHOD") = "POST" Then
  Response.Write "posted"
End If
%>
