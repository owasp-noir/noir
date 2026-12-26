<%--
    <%= request.getParameter("legacy") %>
    <form method="post" action="/retired"><input name="never"></form>
--%>
<%
    // request.getHeader("X-Disabled");
    /* request.getParameter("ignored"); */
    String username = request.getParameter("username");
    String password = request.getParameter("password");
%>
