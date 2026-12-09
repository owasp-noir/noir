<form method="POST">
  <input type="text" name="implicitAction">
</form>

<form method="POST" action="">
  <input type="text" name="emptyAction">
</form>

<form method="POST" action="submit">
  <input type="text" name="first">
</form>

<form method="POST" action="./submit?source=form">
  <input type="text" name="second">
</form>

<form method="GET" action="../search?mode=compact">
  <input type="text" name="query">
</form>

<form method="POST" action="/api/absolute?view=compact">
  <input type="text" name="absolute">
</form>

<form method="POST" action="${pageContext.request.contextPath}?source=root">
  <input type="text" name="contextRoot">
</form>

<form method="POST" action='<%= response.encodeURL("j_security_check") %>'>
  <input type="text" name="j_username">
  <input type="password" name="j_password">
</form>

<form method="POST" action="//external.example/submit">
  <input type="text" name="ignored">
</form>
