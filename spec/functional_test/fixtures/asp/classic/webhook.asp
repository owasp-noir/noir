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
%>
