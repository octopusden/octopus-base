
# REST API Guidelines

## Table of Contents
1. [Basic Requirements](#1-basic-requirements)
    1. [API Base Path](#11-api-base-path)
    2. [Documentation Generation with OpenAPI](#12-documentation-generation-with-openapi)
    3. [HTTP Methods for CRUD Operations](#13-http-methods-for-crud-operations)
    4. [Use Plural Nouns for Resource Names](#14-use-plural-nouns-for-resource-names)
    5. [Use Query Parameters for Filtering, Sorting, and Pagination](#15-use-query-parameters-for-filtering-sorting-and-pagination)
    6. [HTTP Status Codes](#16-http-status-codes)
    7. [Handle Errors Gracefully](#17-handle-errors-gracefully)
    8. [Use JSON for Responses](#18-use-json-for-responses)
2. [Specific Cases](#2-specific-cases)
    1. [Complex Search Operations](#21-complex-search-operations)
    2. [Sub-Resources and Actions](#22-sub-resources-and-actions)
3. [REST Operations Attributes](#3-rest-operations-attributes)
    1. [Statelessness](#31-statelessness)
    2. [Idempotency](#32-idempotency)

## 1. Basic Requirements

### 1.1 API Base Path
**Format**: `/rest/api/{api-version}`

The base path should always start with `/rest/api/` followed by the API version number to maintain consistency and clarity across different versions.

**Example**: `/rest/api/3`

### 1.2 Documentation Generation with OpenAPI
Use Swagger to render interactive API documentation.

**Examples**:
- [Swagger UI for DMS Service](https://<domain.corp>/dms-service/swagger-ui/index.html)
- [API Docs for Employee Service](https://<domain.corp>/employee-service/v3/api-docs)

### 1.3 HTTP Methods for CRUD Operations
Each HTTP method corresponds to a specific type of action:

- **GET**: Retrieve data from the server (e.g., fetch a user or a list of components).
- **POST**: Create a new resource on the server (e.g., add a new user).
- **PUT**: Update an existing resource (e.g., update user details).
- **PATCH**: Partially update a resource (e.g., update only a specific field).
- **DELETE**: Remove a resource (e.g., delete a user).
- **QUERY**: Retrieve data selected by criteria sent in the request body (see [2.1](#21-complex-search-operations)).

### 1.4 Use Plural Nouns for Resource Names
Plural nouns are more intuitive for resources that represent collections.

**Good**: `/components`, `/users`  
**Bad**: `/user`, `/product`

**Example**:  
`/rest/api/3/components/{component-name}/versions/{version}`

### 1.5 Use Query Parameters for Filtering, Sorting, and Pagination
- **Filtering**: `/rest/api/1/components?type=external`
- **Sorting**: `/rest/api/1/components?sort=created_at`
- **Pagination**: `/rest/api/1/?page=2&limit=20`

### 1.6 HTTP Status Codes
Use standard HTTP status codes to indicate the result of the request:
- **200 OK**: Successful GET, PUT or QUERY request, or a search sent as POST.
- **201 Created**: Successful POST request, resource created.
- **204 No Content**: Successful DELETE request with no content to return.
- **400 Bad Request**: The request is malformed.
- **401 Unauthorized**: Authentication is required or failed.
- **403 Forbidden**: The client does not have permission.
- **404 Not Found**: Resource not found.
- **405 Method Not Allowed**: The resource does not support the method; the `Allow` header lists those it does.
- **415 Unsupported Media Type**: The request body's media type is missing or not supported.
- **422 Unprocessable Content**: The request body is well-formed but cannot be processed.
- **500 Internal Server Error**: Server error.

### 1.7 Handle Errors Gracefully
Return an error as a JSON body with an application error code and a message, next to the HTTP
status from [1.6](#16-http-status-codes) (and, for searches, [2.1](#21-complex-search-operations)).
A response to `HEAD` has no body.

**New APIs** (a new service, or a new major version `/rest/api/{n}`) use Problem Details
([RFC 9457](https://www.rfc-editor.org/rfc/rfc9457.html)): media type `application/problem+json`,
with the application code in the `errorCode` extension member. In Spring Framework 6 and later,
return a `ProblemDetail` and set `errorCode` with `setProperty`; the `ObjectMapper` Spring Boot
configures writes it as a top-level field, while a Jackson 2 `ObjectMapper` built by hand needs
`ProblemDetailJacksonMixin`. Leave `type` as `about:blank` unless the problem has its own
documentation page: clients branch on `errorCode`, not on `type`. RFC 9457 reads `about:blank` as
"nothing beyond the status code"; carrying the finer meaning in `errorCode` instead is deliberate.

```json
{
  "type": "about:blank",
  "title": "Not Found",
  "status": 404,
  "detail": "Component 'my-component' not found",
  "errorCode": "COMPONENT_NOT_FOUND"
}
```

**Existing API versions** keep the error body their clients already decode, since changing it
breaks them, and switch to Problem Details with their next major version. A new endpoint added to
an existing version uses that version's body, so one version never returns two formats. Most
existing versions use this body:

```json
{
  "errorCode": "COMPONENT_NOT_FOUND",
  "errorMessage": "Component 'my-component' not found"
}
```

An existing version whose body has no `errorCode` may add it as an extra field at any time; until
then its clients keep reading the code where they do today.

In both formats:

- `errorCode` is a stable string that clients may branch on, such as `NOT_FOUND`,
  `ALREADY_EXISTS` or `DMS-40011`. A service documents its codes, for example as an enum in
  its OpenAPI document.
- The set of `errorCode` values is open. Adding a code is a compatible change; clients treat a
  code they do not know as a missing one and fall back to the HTTP status.
- `detail` or `errorMessage` is text for people. Clients must not parse it.
- A service may add fields; clients ignore fields they do not know.
- Not every error carries `errorCode`: framework responses (Spring's own 405, 415 or validation
  errors unless the service overrides them, Spring Boot's `/error`) and proxies (an HTML 502 or
  503) do not. When `errorCode` is missing or the body is not JSON, clients fall back to the HTTP
  status.

### 1.8 Use JSON for Responses
Use camelCase for field names in JSON.

```json
{
  "id": "my-component",
  "componentOwner": "John",
  "releasesInDefaultBranch": true,
  "buildSystem": "MAVEN"
}
```

## 2. Specific Cases

### 2.1 Complex Search Operations
When search criteria are too complex for query parameters, send them in the request body. Prefer
the `QUERY` method ([RFC 10008](https://www.rfc-editor.org/rfc/rfc10008.html)) where the service
supports it: like `GET`, a `QUERY` request is safe and idempotent, so clients and proxies may retry
it, and its response may be cached with the request body as part of the cache key. `POST` carries
the same search for clients and services that cannot use `QUERY`.

**Example**:
```http
QUERY /rest/api/3/artifacts/search
Content-Type: application/json
```

**JSON Body**:
```json
{
    "repositoryType": "DEBIAN",
    "deb": "pool/s/some-app/some-app_0.1.2-3_amd64.deb"
}
```

**Rules**:
- Every search endpoint accepts `POST` on the same path, with the same body and response.
  Services whose framework can serve `QUERY` accept it there as well. Both variants are safe
  ([RFC 9110 §9.2.1](https://www.rfc-editor.org/rfc/rfc9110.html#section-9.2.1)): they ask for no
  change of state. Logging, metrics, or storing the query or its result for a later `GET` are
  allowed.
- The request must carry a `Content-Type`; never guess the type from the body. Reject a missing
  one with **400 Bad Request** or **415 Unsupported Media Type**, one that does not match the body
  with **400**, and an unsupported one with **415**. For a well-formed query the server cannot
  process, prefer **422 Unprocessable Content**; **400** is accepted.
- An endpoint that serves `QUERY` sends the `Accept-Query` header, listing the accepted query
  formats, on its `QUERY`, `POST` and `OPTIONS` responses, including 415
  (e.g. `Accept-Query: application/json`). Clients learn from it that `QUERY` is available.
- A service that does not serve `QUERY` on a path answers it with **405 Method Not Allowed** and an
  `Allow` header. A client that gets 405 or 501 for `QUERY` sends the same search as `POST`.
- A cross-origin `QUERY` needs a CORS preflight: allow `QUERY` in `Access-Control-Allow-Methods`
  and `Content-Type` in `Access-Control-Allow-Headers`.
- Operations that change state never use `QUERY`; choose their method per
  [1.3](#13-http-methods-for-crud-operations).

### 2.2 Sub-Resources and Actions

**Format**: `/components/{component-name}/versions/{version}/{sub-resource}`

For resources that belong to a parent entity (like versions of a component), the URL should reflect this hierarchical relationship. Specific actions, such as downloading artifacts, should be clearly described in the endpoint.

**Example**:  
`/rest/api/3/components/example-component/versions/1.0/artifacts/{artifact-id}/download`

## 3. REST Operations Attributes

### 3.1 Statelessness
REST APIs should be stateless, meaning each request from the client to the server must contain all the necessary information to understand and complete the request. The server should not store client context.

### 3.2 Idempotency
Ensure that certain HTTP methods (like PUT, DELETE, GET, and QUERY) are idempotent: repeating the same request has the same intended effect on server state as sending it once ([RFC 9110 §9.2.2](https://www.rfc-editor.org/rfc/rfc9110.html#section-9.2.2)). Responses may still differ when the underlying data changes.

