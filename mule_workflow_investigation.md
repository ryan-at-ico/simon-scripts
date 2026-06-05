Here are the main **invoice error patterns** I’d look for in this Mule app.

## 1. Find invoice run boundaries first

Search logs for these phrases to trace where the invoice died:

```text
Starting invoice route task
Starting invoice query task
Starting invoice retrieval task
Invoice enrich task starting
Invoice validate task starting
Invoice transform task starting
Outbound Invoices
```

The invoice pipeline is split across JMS queues:

```text
.invoice.route
.invoice.query
.invoice.retrieve
.invoice.enrich
.invoice.validate
.invoice.transform
.invoice.submit
```

Those queue names are declared in `common.xml`, so queue depth or stuck messages on these destinations can tell you which stage is failing. 

The high-level flow is:

```text
route -> query/retrieve -> enrich -> validate -> transform -> submit
```

That sequence is visible in `invoice_integration.xml`: query sends to retrieve, retrieve sends to enrich, enrich sends to validate, validate sends to transform, and transform sends to submit unless `noSubmit` is enabled.    

## 2. General Mule exception pattern

Search for:

```text
ERROR
exception.getSummaryMessage
correlationId
messageId
si
```

The invoice general catch logs the `messageId`, `correlationId`, `si`, and `exception.getSummaryMessage()` at `ERROR` level. That is probably your best generic error signature. 

A practical log query would be:

```text
category:<gwp logger category> ERROR invoice
```

or, if your log search supports phrase matching:

```text
"correlationId" "si" "ERROR"
```

## 3. Everest HTTP/API failures

Search for:

```text
ResponseValidatorException
SalesDocument List
SalesDocument Retrieve
/proxy/v1/salesdocument/list
/proxy/v1/salesdocument/retrieve
/proxy/v1/customer/retrieve
/proxy/v1/address/retrieve
```

The app calls Everest in several places:

* invoice list: `POST /proxy/v1/salesdocument/list`
* invoice retrieve: `GET /proxy/v1/salesdocument/retrieve`
* invoice date enrichment: `POST /proxy/v1/salesdocument/list`
* billing address: `GET /proxy/v1/customer/retrieve`
* shipping address: `GET /proxy/v1/address/retrieve`

These calls are in `invoice_retrieve.xml` and `invoice_enrich.xml`.    

Important nuance: `ResponseValidatorException` from Everest is logged at **INFO**, not ERROR, by `invoice-everest-catch-es`. That means real failures may not show up in an `ERROR`-only search. 

Search for:

```text
ResponseValidatorException
"SalesDocument Retrieve"
"SalesDocument List"
"/proxy/v1/salesdocument"
```

## 4. Query returned no invoices

Search for:

```text
Retrieved SalesInvoice Documents: NA
Retrieved SalesInvoice Documents:
```

The query task logs the retrieved SI/CM document numbers before splitting the collection. If the XPath produces no documents, the flow uses an expression filter requiring `payload.getLength() > 0`; that can quietly stop downstream processing rather than produce a transformation/submission failure. 

Also check the query constraints. `InvoiceQuery.groovy` filters by invoice date range and `Account lk SIM-`, with `RowCount(1000)`. If expected invoices are missing, look at date range, account pattern, and row limit.  

Patterns:

```text
"Retrieved SalesInvoice Documents: NA"
"Account" "SIM-"
"RowCount" "1000"
```

## 5. Missing or bad `siNumber`

Search for:

```text
siNumber
sDocumentNo
Starting invoice retrieval task
```

Manual GET requests use the `siNumber` query parameter and route directly to retrieve if present. If `siNumber` is missing, the route falls back to bulk query mode.  

Retrieval sends `sDocumentNo=flowVars.siNumber` to Everest. A blank, wrong, or credit memo mismatch can fail there. 

Patterns:

```text
"Starting invoice retrieval task"
"sDocumentNo"
"si': null"
"si': ''"
```

## 6. Credit memo mismatch

Search for:

```text
option.creditMemo
eDocumentType
DocumentType
CM
SI
```

The code switches Everest document type based on `option.creditMemo`: sales invoices use `9`, credit memos use `12`.  

The transformer also decides invoice number prefix based on `DocumentType`: `9 -> SI`, `12 -> CM`. 

Patterns to watch:

```text
"creditMemo=true"
"eDocumentType=12"
"eDocumentType=9"
"DocumentType"
"CM"
```

Likely failure: a user requests a CM/SI with the wrong `creditMemo` flag, causing Everest retrieve to return nothing or the wrong document shape.

## 7. Invoice date enrichment / date parsing failures

Search for:

```text
invoiceDate
overrideDate
Date.parse
Unparseable date
ParseException
Cannot parse
```

Invoice date is enriched separately. If `option.overrideDate` is present, it uses that directly; otherwise it queries Everest for the date. 

The transformer then parses `INVOICE_DATE` as `yyyy-MM-dd` and formats it as `MM-dd-yyyy HH:mm:ss`.  

So invalid or blank dates can break transformation. Also, `paymentTermsDays` parses the same invoice date and the document `DueDate`. 

Patterns:

```text
"invoiceDate"
"overrideDate"
"DueDate"
"Unparseable date"
"java.text.ParseException"
"Cannot parse"
```

## 8. Address enrichment / XML parse failures

Search for:

```text
Unable to parse address XML
Unable to evaluate xpath
mapBillingAddress
mapShippingAddress
customer/retrieve
address/retrieve
```

Billing address comes from `/proxy/v1/customer/retrieve`, and shipping address comes from `/proxy/v1/address/retrieve`. Both are converted to `EverestAddress` via `InvoiceAddressMapper`.  

`InvoiceAddressMapper` throws:

```text
Unable to parse address XML
Unable to evaluate xpath: <expression>
```

for XML parse or XPath failures.  

Also look for blank address fields that do **not** throw but may create bad outbound invoices:

```text
billToName
billToStreet
shipToName
shipToStreet
PostalCode
Country
```

The mapper returns empty string when XPath is missing, so bad address data may pass through silently. 

## 9. Transformation failures in Groovy

Search for:

```text
EverestToGWPInvoiceTransformer
XmlSlurper
NullPointerException
MissingMethodException
NumberFormatException
GroovyRuntimeException
```

The transformation script depends on these session properties:

```text
invoiceDate
invoiceBillTo
invoiceShipTo
invoiceRemitTo
buyerId
```

It reads them from session properties before transforming the payload. 

Likely problem spots:

```text
Date.parse(...)
address.getName().trim()
cf?.text()?.toFloat().toInteger()
new XmlSlurper().parseText(...)
```

Why these matter:

* malformed invoice XML breaks `XmlSlurper().parseText`
* blank or invalid date breaks `Date.parse`
* null address object can break `address.getName()` / `address.getCompany()`
* non-numeric custom field 3 can break `toFloat().toInteger()`

Relevant code locations:   

Patterns:

```text
"invoice-transform"
"EverestToGWPInvoiceTransformer"
"XmlSlurper"
"Cannot invoke method"
"NullPointerException"
"NumberFormatException"
"ParseException"
```

## 10. Line item filtering problems

Search generated invoice XML or logs for suspicious totals/items:

```text
<Items/>
<Quantity>0</Quantity>
<Shipping>
<Total>
<Tax>
```

The transformer excludes:

* item codes starting with `SH`
* blank item codes
* shipped quantity less than 1

That logic is in `isValidLineItem`. 

Shipping is calculated separately by summing line items whose item code starts with `SH`. 

This can create non-exception problems:

* invoice submits with no items
* freight line is removed from `<Items>` and only appears in `<Shipping>`
* zero shipped items are dropped
* total/subtotal mismatch if Everest totals do not align with the script’s assumptions

Patterns:

```text
"<Items/>"
"ItemCode"
"Shipped"
"SH"
"Shipping"
"Total"
```

## 11. `noSubmit` mode masking issues

Search for:

```text
Option 'noSubmit' is enabled
invoice will not be submitted
```

If `option.noSubmit` is true, the invoice is written to a local file path instead of being submitted to the invoice submit queue. 

This is useful for debugging transform output, but it also means you may see successful transform logs while nothing reaches Greenwing.

## 12. SFTP submission failures

Search for:

```text
gwp-invoice-outbound
Outbound Invoices
SFTP
incoming
si-
```

Final submission is an SFTP outbound endpoint to Greenwing path `incoming`, with output file pattern:

```text
si-<siNumber>-<yyyyMMdd>.xml
```

That is in `gwp-invoice-outbound`. 

Patterns:

```text
"SFTP"
"Outbound Invoices"
"si-"
"Connection"
"Authentication"
"Permission denied"
"No such file"
"timeout"
```

## 13. HTTP endpoint submission failures

Search for:

```text
An issue occurred while submitting the request
Support Reference ID
http.status 500
```

The invoice HTTP endpoints catch request-submission errors and return:

```text
An issue occurred while submitting the request, please try again.
Support Reference ID = <message.id>
```

That gives you the `message.id` to correlate with downstream logs.   

## Recommended search checklist

Use this order when debugging one invoice:

```text
1. Search by SI/CM number:
   "SI12345" OR "12345"

2. Search by Mule IDs:
   "messageId" "correlationId" "si"

3. Check stage markers:
   "Starting invoice retrieval task"
   "Invoice enrich task starting"
   "Invoice validate task starting"
   "Invoice transform task starting"
   "Outbound Invoices"

4. Search API failures:
   "ResponseValidatorException"
   "/proxy/v1/salesdocument"
   "/proxy/v1/customer/retrieve"
   "/proxy/v1/address/retrieve"

5. Search transform failures:
   "EverestToGWPInvoiceTransformer"
   "ParseException"
   "NullPointerException"
   "NumberFormatException"
   "XmlSlurper"

6. Search submit failures:
   "SFTP"
   "Permission denied"
   "timeout"
   "Authentication"
```

The biggest gap I’d call out: `invoice-validate` currently does not validate anything; it only logs “No invoice validations implemented.”  So if you want reliable pre-submit detection, the best candidates for explicit validations are: invoice date present/parseable, due date present/parseable, buyer ID present, bill/ship/remit address fields present, at least one valid line item, and expected document type matches the `creditMemo` flag.
