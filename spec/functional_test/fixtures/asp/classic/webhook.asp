<%@ Language="VBScript" %>
<!--#include file="json2.asp"-->
<%
' A commented-out body read must not surface.
' secret = Request.BinaryRead("legacy")

' JSON body, the shape tosspayments uses: bytes, then a string, then
' JSON.parse (json2.asp). First-level keys are the body; a nested
' `.customer.email` is only `customer`.
Dim lngBytesCount, jsonText
lngBytesCount = Request.TotalBytes
jsonText = BytesToStr(Request.BinaryRead(lngBytesCount))
Set data = JSON.parse(jsonText)

Dim secret, orderId, email
secret = data.secret
orderId = data.orderId
email = data.customer.email
' Dictionary and .get reads name a key; a string that merely mentions
' one does not.
token = data("token")
attempt = data.get("attempt")
Response.Write "ignored data.legacyKey"

' `.set` writes a reply property and `.keys()` enumerates; neither is a
' body key. Parsing an outbound response is not the request body.
data.set "echo", secret
names = data.keys()
Set remote = JSON.parse(req.responseText)
message = remote.message

coupon = Request.Form("coupon")

' The raw read can also sit inside the parse call.
Set inline = JSON.parse(BytesToStr(Request.BinaryRead(Request.TotalBytes)))
paymentKey = inline.paymentKey

' Or the bytes can live in their own variable before the string conversion.
bytes = Request.BinaryRead(Request.TotalBytes)
decoded = BytesToStr(bytes)
Set event = JSON.parse(decoded)
status = event.status

' A read before an assignment, a later overwrite, and a different
' subroutine must not be attributed to the inbound JSON object.
before = payload.beforeParse
Set payload = JSON.parse(decoded)
accepted = payload.accepted
Set aliasPayload = payload
aliased = aliasPayload.aliased
label = "결제" & aliasPayload("display""name")
payload.written = True
payload.set "alsoWritten", True
Set payload = JSON.parse(req.responseText)
after = payload.afterOverwrite
decoded = req.responseText
Set reused = JSON.parse(decoded)
afterRaw = reused.afterRawOverwrite

Set member = JSON.parse(outbound.bytes)
remoteMember = member.remoteMember
Set wrapped = remote(JSON.parse(Request.BinaryRead(Request.TotalBytes)))
remoteWrapper = wrapped.remoteWrapper

Sub ShowExternal(data)
  external = data.externalOnly
End Sub

Sub ReadInbound()
  Dim data
  Set data = JSON.parse(BytesToStr(Request.BinaryRead(Request.TotalBytes)))
  scoped = data.scoped
End Sub
%>
